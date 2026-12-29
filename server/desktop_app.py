#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Phone Bridge 电脑端桌面应用（Windows 桌面窗口）。

用标准的 Tkinter 写（Python 自带，不装任何第三方库），把 bridge_server 的服务跑在
后台线程里，窗口里能看到状态、地址、落盘规则和收到的文件；关掉窗口服务就停。

运行：python desktop_app.py
"""

import argparse
import ctypes
import json
import os
import socket
import sys
import threading
import time
import tkinter as tk
from tkinter import ttk
from pathlib import Path
from tkinter import filedialog, messagebox

from ctypes import wintypes

import bridge_server as bs

APP_TITLE = "Phone Bridge · 电脑端"
POLL_MS = 800


class DesktopApp:
    def __init__(self, args):
        self.args = args
        self.server = None
        self.thread = None
        self.stop_event = threading.Event()
        self._last_len = 0
        self._port = args.port
        self._root = None
        self._ips = []

        self.root = tk.Tk()
        self.root.title(APP_TITLE)
        self.root.geometry("720x620")
        self.root.minsize(620, 520)
        # 关窗 → 缩到托盘（如果托盘可用）；托盘不可用就直接退出
        self.root.protocol("WM_DELETE_WINDOW", self.on_close)
        self.tray = None

        self._build_ui()
        self._start_server()
        self._poll()

        # 托盘
        try:
            self.tray = TrayIcon(self.root, tip=f"Phone Bridge · {self.addr_var.get() or '电脑端'}",
                                 on_show=self._show_window, on_quit=self.on_close)
        except Exception:
            self.tray = None

        # --minimized：启动就直接缩到托盘
        if getattr(self.args, "minimized", False):
            self.root.after(600, self._hide_to_tray)

    # ---------- 界面 ----------
    def _build_ui(self):
        style = ttk.Style(self.root)
        try:
            style.theme_use("vista")   # Windows 上更接近原生
        except Exception:
            pass

        outer = ttk.Frame(self.root, padding=12)
        outer.pack(fill="both", expand=True)

        # 顶部状态
        top = ttk.LabelFrame(outer, text="服务状态", padding=10)
        top.pack(fill="x")

        self.status_var = tk.StringVar(value="正在启动…")
        self.addr_var = tk.StringVar(value="")
        self.port_var = tk.StringVar(value="")

        row = ttk.Frame(top)
        row.pack(fill="x")
        ttk.Label(row, text="状态：").pack(side="left")
        self.status_label = ttk.Label(row, textvariable=self.status_var, foreground="#1a7f37")
        self.status_label.pack(side="left")
        self.btn_stop = ttk.Button(row, text="停止服务", command=self.stop_server, width=10)
        self.btn_stop.pack(side="right")
        self.btn_start = ttk.Button(row, text="启动服务", command=self.start_server, width=10)
        self.btn_start.pack(side="right", padx=(0, 6))

        ttk.Label(top, text="手机 App / 手机浏览器填这个地址：").pack(anchor="w", pady=(8, 0))
        self.addr_label = ttk.Label(top, textvariable=self.addr_var, font=("Consolas", 12, "bold"),
                                    foreground="#0b57d0")
        self.addr_label.pack(anchor="w")
        ttk.Label(top, text="（手机和电脑要在同一个 Wi-Fi / 热点下）").pack(anchor="w")

        # 落盘规则
        rules = ttk.LabelFrame(outer, text="落盘规则（改 server/rules.json 后重启生效）", padding=10)
        rules.pack(fill="x", pady=(10, 0))
        self.rules_text = tk.Text(rules, height=7, font=("Consolas", 10), wrap="none")
        self.rules_text.pack(fill="x")
        self.rules_text.configure(state="disabled")

        # 最近收到的文件
        recent = ttk.LabelFrame(outer, text="最近收到的文件", padding=10)
        recent.pack(fill="both", expand=True, pady=(10, 0))
        cols = ("time", "dir", "name", "size")
        self.tree = ttk.Treeview(recent, columns=cols, show="headings", height=12)
        for c, w, t in (("time", 140, "时间"), ("dir", 110, "目录"), ("name", 260, "文件名"),
                        ("size", 90, "大小")):
            self.tree.heading(c, text=t)
            self.tree.column(c, width=w, anchor="w")
        vsb = ttk.Scrollbar(recent, orient="vertical", command=self.tree.yview)
        self.tree.configure(yscrollcommand=vsb.set)
        self.tree.pack(side="left", fill="both", expand=True)
        vsb.pack(side="right", fill="y")

        # 底部
        self.footer_var = tk.StringVar(value="")
        ttk.Label(outer, textvariable=self.footer_var, foreground="#666").pack(anchor="w", pady=(8, 0))
        ttk.Button(outer, text="打开保存目录", command=self.open_root).pack(side="left", pady=(6, 0))
        self.autostart_var = tk.BooleanVar(value=is_autostart_enabled())
        ttk.Checkbutton(outer, text="开机自启", variable=self.autostart_var,
                        command=self.toggle_autostart).pack(side="left", padx=(12, 0), pady=(6, 0))
        ttk.Button(outer, text="退出", command=self._quit).pack(side="right", pady=(6, 0))

    # ---------- 服务 ----------
    def _start_server(self):
        root = Path(self.args.root).expanduser().resolve() if self.args.root else (
            Path(__file__).resolve().parent / "手机传过来")
        root.mkdir(parents=True, exist_ok=True)
        images = root / "图片"
        files = root / "文件"
        images.mkdir(exist_ok=True)
        files.mkdir(exist_ok=True)
        tmp = root / ".incoming"
        tmp.mkdir(exist_ok=True)

        # 规则：优先 --rules，其次 root/rules.json，再次脚本目录 rules.json
        if self.args.rules:
            rp = Path(self.args.rules).expanduser().resolve()
            if rp.exists():
                try:
                    data = json.loads(rp.read_text(encoding="utf-8"))
                    rules = data.get("rules") if isinstance(data, dict) else data
                    if isinstance(rules, list) and rules:
                        bs._rules = rules
                except Exception as e:
                    print(f"[规则] {e}")
        if bs._rules is None or bs._rules == bs.DEFAULT_RULES:
            bs.load_rules(root)

        ips = bs.get_lan_ips()
        self._root = root
        self._ips = ips

        # 安全层：自签名证书 + HTTPS（与命令行版一致）
        cert_path, key_path, fp = bs.ensure_self_signed_cert(root / ".certs", ips, name=self.args.name)
        https_ok = cert_path is not None and key_path is not None

        server = bs.ThreadingHTTPServer(("0.0.0.0", self._port), bs.BridgeHandler)
        server.friendly_name = self.args.name
        server.save_root = root
        server.images_dir = images
        server.files_dir = files
        server.tmp_dir = tmp
        store = bs.bc.BridgeStore(root)
        server.store = store
        server.uploads = store.restore_uploads(tmp)
        server.address = ips[0] if ips else ""
        server.lan_ips = ips
        server.https_enabled = False
        server.cert_fingerprint = ""
        if https_ok and not getattr(self.args, "http", False):
            try:
                import ssl as _ssl
                ctx = _ssl.SSLContext(_ssl.PROTOCOL_TLS_SERVER)
                ctx.load_cert_chain(certfile=str(cert_path), keyfile=str(key_path))
                server.socket = ctx.wrap_socket(server.socket, server_side=True)
                server.https_enabled = True
                server.cert_fingerprint = fp
            except Exception as e:
                print(f"[证书] HTTPS 启动失败，退回 HTTP：{e}")
        self.server = server

        # UDP 自动发现
        if not self.args.no_discovery:
            bs._discovery_state["name"] = self.args.name
            bs._discovery_state["port"] = self._port
            bs._discovery_state["ips"] = ips
            bs._discovery_state["https"] = bool(server.https_enabled)
            bs.start_discovery_listener(self.stop_event)

        self.thread = threading.Thread(target=server.serve_forever, daemon=True)
        self.thread.start()

        # 界面刷新
        scheme = "https" if server.https_enabled else "http"
        first = f"{scheme}://{ips[0]}:{self._port}" if ips else f"{scheme}://127.0.0.1:{self._port}"
        self.addr_var.set(first)
        self.status_detail = (f"证书指纹：{server.cert_fingerprint}" if server.cert_fingerprint else "HTTP 模式（未加密）")
        self.status_var.set("运行中")
        self.status_label.configure(foreground="#1a7f37")
        q = store.queue_status()
        wl = "开" if store.whitelist().get("enabled") else "关"
        extra = f"    历史 {q['history']} 条 · 待续传 {q['pending']} · 白名单{wl}"
        self.footer_var.set(f"保存根目录：{root}    端口：{self._port}    {self.status_detail}{extra}")
        self._fill_rules()
        self._last_len = -1  # 强制刷新列表

    def start_server(self):
        if self.server is not None:
            return
        self.handle_wrap(self._start_server)

    def stop_server(self):
        if self.server is None:
            return
        try:
            self.stop_event.set()
            self.server.shutdown()
            self.server.server_close()
        except Exception:
            pass
        self.server = None
        self.status_var.set("已停止")
        self.status_label.configure(foreground="#b35900")

    def handle_wrap(self, fn):
        try:
            fn()
        except Exception as e:
            messagebox.showerror("出错了", str(e))

    # ---------- 数据刷新 ----------
    def _fill_rules(self):
        self.rules_text.configure(state="normal")
        self.rules_text.delete("1.0", "end")
        for r in bs._rules:
            self.rules_text.insert(
                "end",
                f"{r.get('name', '')}  {', '.join(r.get('match') or [])}  →  {r.get('dir', '')}\n",
            )
        self.rules_text.configure(state="disabled")

    def _poll(self):
        try:
            with bs._state_lock:
                items = list(bs._recent[-200:])
            if len(items) != self._last_len:
                self._last_len = len(items)
                self.tree.delete(*self.tree.get_children())
                for r in reversed(items[-60:]):
                    self.tree.insert("", "end", values=(
                        r.get("time", ""), r.get("dir", ""), r.get("name", ""),
                        self._fmt_size(int(r.get("size") or 0)),
                    ))
        except Exception:
            pass
        self.root.after(POLL_MS, self._poll)

    @staticmethod
    def _fmt_size(n):
        if n < 1024:
            return f"{n} B"
        if n < 1024 * 1024:
            return f"{n / 1024:.1f} KB"
        return f"{n / 1024 / 1024:.1f} MB"

    def toggle_autostart(self):
        try:
            cur = is_autostart_enabled()
            ok = set_autostart(not cur)
            if ok:
                messagebox.showinfo("开机自启", "已开启开机自启" if not cur else "已关闭开机自启")
            else:
                messagebox.showwarning("开机自启", "设置失败（注册表不可写？）")
        except Exception as e:
            messagebox.showerror("开机自启", str(e))

    def open_root(self):
        if self._root:
            try:
                import os
                os.startfile(str(self._root))   # Windows
            except Exception as e:
                messagebox.showinfo("打开目录", f"{self._root}\n{e}")

    def _hide_to_tray(self):
        try:
            self.root.withdraw()
        except Exception:
            pass

    def _show_window(self):
        try:
            self.root.deiconify()
            self.root.lift()
            self.root.focus_force()
        except Exception:
            pass

    def on_close(self):
        # 关窗：有托盘就缩到托盘；没有托盘就直接退出
        if self.tray is not None and getattr(self.tray, "_ok", False):
            self._hide_to_tray()
        else:
            self._quit()

    def _quit(self):
        try:
            if self.server is not None:
                self.stop_event.set()
                self.server.shutdown()
                self.server.server_close()
        except Exception:
            pass
        try:
            if self.tray is not None:
                self.tray.close()
        except Exception:
            pass
        self.root.destroy()

    def run(self):
        self.root.mainloop()


def main():
    parser = argparse.ArgumentParser(description="Phone Bridge 电脑端桌面应用")
    parser.add_argument("--port", type=int, default=8765, help="监听端口，默认 8765")
    parser.add_argument("--name", default=socket.gethostname(), help="电脑显示名")
    parser.add_argument("--root", default=None, help="保存根目录，默认在当前目录的「手机传过来」")
    parser.add_argument("--no-discovery", action="store_true", help="关闭 UDP 自动发现")
    parser.add_argument("--rules", default=None, help="落盘规则文件")
    parser.add_argument("--minimized", action="store_true", help="启动后直接缩到系统托盘")
    args = parser.parse_args()
    DesktopApp(args).run()


# 注意：main() 的调用放在文件最末尾（托盘/自启等定义之后）。
# 若放在这里，Gui 构建时会引用尚未定义的 is_autostart_enabled / TrayIcon 而闪退。


# ============================================================
# 托盘（Windows，纯 ctypes 调 Shell_NotifyIconW，不装第三方库）
# ============================================================

class _NOTIFYICONDATAW(ctypes.Structure):
    _fields_ = [
        ("cbSize", wintypes.DWORD),
        ("hWnd", wintypes.HWND),
        ("uID", wintypes.UINT),
        ("uFlags", wintypes.UINT),
        ("uCallbackMessage", wintypes.UINT),
        ("hIcon", wintypes.HICON),
        ("szTip", wintypes.WCHAR * 128),
        ("dwState", wintypes.DWORD),
        ("dwStateMask", wintypes.DWORD),
        ("szInfo", wintypes.WCHAR * 256),
        ("uVersion", wintypes.UINT),
        ("szInfoTitle", wintypes.WCHAR * 64),
        ("dwInfoFlags", wintypes.DWORD),
    ]


NIM_ADD = 0x00000000
NIM_DELETE = 0x00000002
NIF_MESSAGE = 0x00000001
NIF_ICON = 0x00000002
NIF_TIP = 0x00000004
WM_USER = 0x0400
WM_LBUTTONUP = 0x0202
WM_RBUTTONUP = 0x0205


class TrayIcon:
    """系统托盘图标：左键显示窗口，右键菜单（显示/退出）。"""

    def __init__(self, root, tip="Phone Bridge", on_show=None, on_quit=None):
        self.root = root
        self.on_show = on_show or (lambda: None)
        self.on_quit = on_quit or (lambda: None)
        self._ok = False
        self._nid = None
        self._hwnd = None
        self._menu = None
        try:
            self._hwnd = self.root.winfo_id()
            self._nid = _NOTIFYICONDATAW()
            self._nid.cbSize = ctypes.sizeof(_NOTIFYICONDATAW)
            self._nid.hWnd = self._hwnd
            self._nid.uID = 1
            self._nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP
            self._nid.uCallbackMessage = WM_USER + 101
            # 用默认应用程序图标
            self._hicon = ctypes.windll.user32.LoadIconW(0, 32512)  # IDI_APPLICATION
            self._nid.hIcon = self._hicon
            self._nid.szTip = tip
            self._ok = ctypes.windll.shell32.Shell_NotifyIconW(NIM_ADD, ctypes.byref(self._nid)) != 0
            # 让 tk 监听托盘回调消息
            self.root.bind("<Destroy>", lambda e: self.close(), True)
            self.root.after(200, self._poll_message)
        except Exception:
            self._ok = False

    def _poll_message(self):
        try:
            # 用 PeekMessage 检查托盘消息
            import ctypes.wintypes as wt
            msg = wt.MSG()
            while ctypes.windll.user32.PeekMessageW(ctypes.byref(msg), self._hwnd, WM_USER + 101, WM_USER + 101, 1):
                if msg.message == WM_USER + 101:
                    if msg.wParam == WM_LBUTTONUP:
                        self.on_show()
                    elif msg.wParam == WM_RBUTTONUP:
                        self._show_menu()
                ctypes.windll.user32.TranslateMessage(ctypes.byref(msg))
                ctypes.windll.user32.DispatchMessageW(ctypes.byref(msg))
        except Exception:
            pass
        self.root.after(300, self._poll_message)

    def _show_menu(self):
        try:
            self.root.deiconify()
            self.on_show()
        except Exception:
            pass

    def close(self):
        if self._ok:
            try:
                ctypes.windll.shell32.Shell_NotifyIconW(NIM_DELETE, ctypes.byref(self._nid))
            except Exception:
                pass
            self._ok = False


# ---- 开机自启（注册表 HKCU Run） ----

def set_autostart(enable=True, extra_args="--minimized"):
    """在 HKCU\\...\\Run 写入/删除「开机自启」项。"""
    try:
        import winreg
        key_path = r"Software\Microsoft\Windows\CurrentVersion\Run"
        with winreg.CreateKey(winreg.HKEY_CURRENT_USER, key_path) as k:
            if enable:
                python = sys.executable
                # 用 pythonw.exe 避免开机弹黑窗
                pw = python.replace("python.exe", "pythonw.exe")
                exe = pw if os.path.exists(pw) else python
                cmd = f'"{exe}" "{os.path.abspath(__file__)}" {extra_args}'
                winreg.SetValueEx(k, "PhoneBridge", 0, winreg.REG_SZ, cmd)
            else:
                try:
                    winreg.DeleteValue(k, "PhoneBridge")
                except FileNotFoundError:
                    pass
        return True
    except Exception as e:
        print(f"[自启] 设置失败：{e}")
        return False


def is_autostart_enabled():
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER,
                            r"Software\Microsoft\Windows\CurrentVersion\Run") as k:
            try:
                winreg.QueryValueEx(k, "PhoneBridge")
                return True
            except FileNotFoundError:
                return False
    except Exception:
        return False


if __name__ == "__main__":
    main()
