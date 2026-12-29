#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Phone Bridge - 电脑端中转服务

只负责把手机发来的文件落到本机文件夹，不做云存储、不依赖外网。
能力：
  1) 目标机连通性探测 /api/ping —— 手机先确认「目的主机在不在、是不是它」
  2) 自定义保存路径 —— 手机端可查看/修改电脑上的目标文件夹
  3) 上传落盘（小文件直传、大文件分块）
运行：python bridge_server.py
"""

import argparse

import bridge_core as bc
import hashlib
import json
import mimetypes
import os
import platform
import re
import socket
import ssl
import subprocess
import sys
import threading
import time
import uuid
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote, unquote, urlparse

APP_NAME = "Phone Bridge"
PROTOCOL_VERSION = 5
# 手机端填地址时自动补上的固定前缀，ping 会原样回显，用于「是不是它」的校验
PROTO_PREFIX = "phone-bridge"
# UDP 自动发现用的广播端口（手机端广播一问，电脑端应答）
DISCOVERY_PORT = 8766
DISCOVERY_MAGIC = "PHONE-BRIDGE-DISCOVER-V1"

IMAGE_EXT = {".jpg", ".jpeg", ".png", ".gif", ".webp", ".heic", ".heif", ".bmp", ".tif", ".tiff", ".avif"}
META_HEADER = "X-Pb-Meta"

# 落盘规则（可被 rules.json 覆盖）
DEFAULT_RULES = [
    {"name": "图片", "match": [".jpg", ".jpeg", ".png", ".gif", ".webp", ".heic", ".heif", ".bmp", ".tif", ".tiff", ".avif"], "dir": "图片"},
    {"name": "文档", "match": [".pdf", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx", ".txt", ".md", ".csv"], "dir": "文件/文档"},
    {"name": "压缩包", "match": [".zip", ".rar", ".7z", ".tar", ".gz"], "dir": "文件/压缩包"},
    {"name": "音视频", "match": [".mp3", ".wav", ".flac", ".aac", ".m4a", ".mp4", ".mov", ".mkv", ".avi", ".webm"], "dir": "文件/音视频"},
    {"name": "其他文件", "match": ["*"], "dir": "文件/其他"},
]
_rules = list(DEFAULT_RULES)


def load_rules(root: Path):
    """优先读保存根目录旁的 rules.json；没有就用内置默认规则。"""
    global _rules
    candidates = [root / "rules.json", Path(__file__).resolve().parent / "rules.json"]
    for cand in candidates:
        if not cand.exists():
            continue
        try:
            data = json.loads(cand.read_text(encoding="utf-8"))
            rules = data.get("rules") if isinstance(data, dict) else data
            if isinstance(rules, list) and rules:
                cleaned = bc.clean_rules(rules)
                if cleaned:
                    _rules = cleaned
                    return True
        except Exception as e:
            print(f"[规则] 读取 {cand} 失败：{e}")
    return False


def rule_for(filename: str, ctx: dict = None):
    """按 rules.json 挑一个目标子目录（兼容旧签名；内部走规则引擎）。"""
    return bc.rule_dir(_rules, filename, ctx or {})

_state_lock = threading.Lock()
_recent = []


def cert_fingerprint(cert_path) -> str:
    """返回证书 DER 的 SHA-256 指纹（大写十六进制）。"""
    import hashlib as _h
    try:
        data = Path(cert_path).read_bytes()
    except Exception:
        return ""
    # PEM → DER 简单转换
    try:
        text = data.decode("ascii", "ignore")
        if "-----BEGIN CERTIFICATE-----" in text:
            import base64
            b64 = text.split("-----BEGIN CERTIFICATE-----")[1].split("-----END CERTIFICATE-----")[0]
            der = base64.b64decode("".join(b64.split()))
            return _h.sha256(der).hexdigest().upper()
    except Exception:
        pass
    return _h.sha256(data).hexdigest().upper()


def ensure_self_signed_cert(cert_dir: Path, ips: list, name: str = "Phone Bridge"):
    """确保有一对自签名证书（cert.pem / key.pem）。
    优先用 openssl 生成；没有 openssl 就返回 (None, None)（退回 http）。
    返回 (cert_path, key_path, fingerprint)。"""
    cert_dir = Path(cert_dir)
    cert_dir.mkdir(parents=True, exist_ok=True)
    cert_path = cert_dir / "cert.pem"
    key_path = cert_dir / "key.pem"

    if cert_path.exists() and key_path.exists():
        fp = cert_fingerprint(cert_path)
        if fp:
            # 旧证书（SAN 里带具体 LAN IP）不影响运行；换网络后若报指纹变了，
            # 在手机端「证书指纹」那一行点一下忘记指纹重连即可。
            return cert_path, key_path, fp

    # 用 openssl 生成自签名证书（含 SAN，覆盖本机所有 LAN IP + localhost）
    try:
        # SAN 只放固定名（不放具体 LAN IP）：换网络/IP 变化时证书不用换，
        # 手机端固定的指纹也就不会失效。手机端本来就没校主机名（只校验指纹）。
        san = ["DNS:localhost", "DNS:phone-bridge.local", "IP:127.0.0.1"]
        san_txt = ",".join(san)
        cmd = [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(key_path), "-out", str(cert_path),
            "-days", "3650", "-subj", f"/CN={name}",
            "-addext", f"subjectAltName={san_txt}",
        ]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        if r.returncode != 0:
            # 老版本 openssl 可能不支持 -addext
            cmd = ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                   "-keyout", str(key_path), "-out", str(cert_path), "-days", "3650",
                   "-subj", f"/CN={name}"]
            subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        if cert_path.exists() and key_path.exists():
            return cert_path, key_path, cert_fingerprint(cert_path)
    except Exception as e:
        print(f"[证书] 生成自签名证书失败：{e}（将退回 HTTP 模式）")
    return None, None, ""


def now_str():
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def get_lan_ips():
    """返回本机所有可用于局域网访问的 IPv4 地址。
    手机开热点时电脑的地址属于另一个网段，这里全列出来，手机端自动挑对的那个。"""
    ips = []
    # 1) 本机主机名解析到的所有 IPv4（Windows 上通常已包含全部网卡）
    try:
        for item in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = item[4][0]
            if ip not in ips and not ip.startswith("127."):
                ips.append(ip)
    except Exception:
        pass
    # 2) 再补一条：让系统选出口网卡，覆盖多网卡但解析不出全部的情况
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(0.5)
        s.connect(("192.168.0.1", 80))
        ip = s.getsockname()[0]
        s.close()
        if ip and not ip.startswith("127.") and ip not in ips:
            ips.append(ip)
    except Exception:
        pass
    return ips or ["127.0.0.1"]


# ---------------- UDP 自动发现：电脑端应答 ----------------
def _build_discovery_reply():
    return json.dumps({
        "magic": DISCOVERY_MAGIC,
        "app": APP_NAME,
        "protocol": PROTOCOL_VERSION,
        "name": _discovery_state.get("name", ""),
        "port": _discovery_state.get("port", 0),
        "ips": _discovery_state.get("ips", []),
        "os": platform.system(),
        "https": bool(_discovery_state.get("https", False)),
    }, ensure_ascii=False).encode("utf-8")


_discovery_state = {"name": "", "port": 0, "ips": []}


def start_discovery_listener(stop_event):
    """监听 UDP 发现请求，回给手机端本机当前可用的地址列表。"""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    except Exception:
        pass
    try:
        sock.bind(("0.0.0.0", DISCOVERY_PORT))
    except Exception as e:
        print(f"[发现] 无法监听 UDP {DISCOVERY_PORT}（{e}），自动发现不可用，手输地址仍可用")
        return None
    sock.settimeout(0.5)

    def loop():
        while not stop_event.is_set():
            try:
                data, addr = sock.recvfrom(2048)
            except socket.timeout:
                continue
            except Exception:
                break
            req = data.decode("utf-8", "ignore").strip()
            if req == DISCOVERY_MAGIC:
                try:
                    sock.sendto(_build_discovery_reply(), addr)
                except Exception:
                    pass
        try:
            sock.close()
        except Exception:
            pass

    t = threading.Thread(target=loop, daemon=True)
    t.start()
    return t


def sanitize_filename(name: str) -> str:
    """清洗单个文件名，防止路径穿越和非法字符"""
    name = (name or "").strip()
    name = name.replace("\\", "/")
    name = name.split("/")[-1]
    name = re.sub(r'[<>:"|?*\x00-\x1f]', "_", name)
    name = name.strip(". ")
    if not name:
        name = "未命名"
    if len(name) > 120:
        stem, ext = os.path.splitext(name)
        name = stem[: 120 - len(ext)] + ext
    return name


def sanitize_relpath(rel: str) -> str:
    """清洗相对路径，允许 a/b/c 的多级目录，但禁止 .. 与绝对路径"""
    rel = (rel or "").strip().replace("\\", "/")
    parts = [p for p in rel.split("/") if p and p not in (".", "..")]
    # 去掉驱动器盘符之类
    cleaned = []
    for p in parts:
        p = re.sub(r'[<>:"|?*\x00-\x1f]', "_", p).strip(". ")
        if p:
            cleaned.append(p)
    return "/".join(cleaned)


def ensure_unique(directory: Path, filename: str) -> Path:
    target = directory / filename
    if not target.exists():
        return target
    stem, ext = os.path.splitext(filename)
    i = 1
    while True:
        candidate = directory / f"{stem} ({i}){ext}"
        if not candidate.exists():
            return candidate
        i += 1


def is_under(child: Path, parent: Path) -> bool:
    try:
        child.resolve().relative_to(parent.resolve())
        return True
    except Exception:
        return False


def list_drives():
    """Windows 下枚举可用盘符，供手机端浏览选择目录"""
    if platform.system() != "Windows":
        return []
    drives = []
    for letter in "ABCDEFGHIJKLMNOPQRSTUVWXYZ":
        p = f"{letter}:\\"
        if os.path.exists(p):
            drives.append(p)
    return drives


def rmtree_quiet(path: Path):
    try:
        if path.is_dir():
            for child in path.iterdir():
                rmtree_quiet(child)
            path.rmdir()
        else:
            path.unlink()
    except Exception:
        pass


class BridgeHandler(BaseHTTPRequestHandler):
    server_version = "PhoneBridge/2.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stdout.write(f"[{now_str()}] {self.address_string()} - {fmt % args}\n")
        sys.stdout.flush()

    # ---------- 基础工具 ----------
    def _cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header(
            "Access-Control-Allow-Headers",
            "Content-Type, X-Pb-Meta, X-Pb-File-Name, X-Pb-File-Id, X-Pb-Device, X-Pb-Pin",
        )

    def _send_json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self._cors()
        self.end_headers()
        self.wfile.write(body)

    def _send_text(self, code, text, ctype="text/plain; charset=utf-8"):
        body = text.encode("utf-8") if isinstance(text, str) else text
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self._cors()
        self.end_headers()
        self.wfile.write(body)

    def _read_body(self, length):
        data = b""
        remaining = length
        while remaining > 0:
            chunk = self.rfile.read(min(remaining, 1024 * 1024))
            if not chunk:
                break
            data += chunk
            remaining -= len(chunk)
        return data

    def _meta(self):
        raw = self.headers.get(META_HEADER, "")
        if not raw:
            return {}
        try:
            return json.loads(unquote(raw))
        except Exception:
            return {}

    def _json_body(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        raw = self._read_body(length) if length else b"{}"
        try:
            return json.loads(raw.decode("utf-8") or "{}")
        except Exception:
            return {}

    # ---------- 路由 ----------
    def do_OPTIONS(self):
        self.send_response(204)
        self._cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path
        qs = parse_qs(parsed.query)

        if path == "/" or path == "/index.html":
            self._send_text(200, self._html_page(), "text/html; charset=utf-8")
            return

        if path == "/api/ping":
            self._handle_ping(qs)
            return

        if path == "/api/health":
            self._send_json(200, {
                "ok": True,
                "app": APP_NAME,
                "version": PROTOCOL_VERSION,
                "name": self.server.friendly_name,
                "time": now_str(),
                "root": str(self.server.save_root),
                "images": str(self.server.images_dir),
                "files": str(self.server.files_dir),
            })
            return

        if path == "/api/config":
            self._send_json(200, {
                "ok": True,
                "root": str(self.server.save_root),
                "images": str(self.server.images_dir),
                "files": str(self.server.files_dir),
                "defaultTarget": "",
                "rules": _rules,
                # 手机端本地落盘规则（类型 → 手机端去处），手机端只改归属，不改电脑路径
                "phoneRules": {
                    "images": "相册",
                    "files": "文件",
                },
            })
            return

        if path == "/api/rules":
            self._send_json(200, {"ok": True, "rules": _rules})
            return

        if path == "/api/recent":
            store = getattr(self.server, "store", None)
            items = store.recent(50) if store else list(_recent[-50:])
            self._send_json(200, {"ok": True, "items": items})
            return

        if path == "/api/queue":
            store = getattr(self.server, "store", None)
            self._send_json(200, store.queue_status() if store else {"ok": True, "pending": 0, "items": []})
            return

        if path == "/api/fs/list":
            self._handle_fs_list(qs)
            return

        if path == "/api/download":
            self._handle_download(qs)
            return

        self._send_json(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        parsed = urlparse(self.path)
        path = parsed.path

        # 设备白名单：默认关闭即全放行；开启后按 IP / 设备名 / PIN 校验
        store = getattr(self.server, "store", None)
        if store and (path.startswith("/api/upload") or path.startswith("/api/folder")):
            meta = self._meta()
            ok, reason = store.check_access(
                self.client_address[0],
                self.headers.get("X-Pb-Device", "") or str(meta.get("device", "")),
                self.headers.get("X-Pb-Pin", "") or str(meta.get("pin", "")),
            )
            if not ok:
                self._send_json(403, {"ok": False, "error": f"设备未授权：{reason}"})
                return

        if path == "/api/upload":
            self._handle_upload()
            return
        if path == "/api/upload/init":
            self._handle_init()
            return
        if path == "/api/upload/chunk":
            self._handle_chunk()
            return
        if path == "/api/upload/complete":
            self._handle_complete()
            return

        if path == "/api/folder/plan":
            self._handle_folder_plan()
            return

        self._send_json(404, {"ok": False, "error": "not found"})

    # ---------- 连通性探测：目的主机在不在、是不是它 ----------
    def _handle_ping(self, qs):
        proto = (qs.get("proto") or [""])[0]
        is_ours = proto == PROTO_PREFIX
        name = self.server.friendly_name
        ip = self.client_address[0]
        ok = is_ours and name == self.server.friendly_name

        # 手机端连的是哪个本机地址：用它的本地 socket 地址判断，才是手机真正走通的那个
        local_ip = ""
        try:
            local_ip = str(self.connection.getsockname()[0])
        except Exception:
            pass
        if not local_ip:
            local_ip = str(self.server.address or "")

        self._send_json(200, {
            "ok": ok,
            "isPhoneBridge": is_ours,
            "app": APP_NAME,
            "protocol": PROTOCOL_VERSION,
            "name": name,
            "hostname": socket.gethostname(),
            "os": platform.system(),
            "address": local_ip,
            "allAddresses": list(getattr(self.server, "lan_ips", []) or []),
            "clientIp": ip,
            "serverTime": now_str(),
            "greeting": f"我是 {name}（{local_ip}）",
            "port": self.server.server_address[1] if self.server.server_address else 0,
            "https": bool(getattr(self.server, "https_enabled", False)),
            "certFingerprint": getattr(self.server, "cert_fingerprint", ""),
        })

    # ---------- 自定义保存路径：列出电脑上的目录 ----------
    def _handle_fs_list(self, qs):
        raw = unquote((qs.get("path") or [""])[0]).strip()
        root = self.server.save_root

        # 没传路径：给盘符（Windows）或根目录
        if not raw:
            drives = list_drives()
            items = []
            if drives:
                for d in drives:
                    items.append({"name": d, "path": d, "isDir": True})
            else:
                items.append({"name": "/", "path": "/", "isDir": True})
            self._send_json(200, {
                "ok": True,
                "path": "",
                "root": str(root),
                "items": items,
            })
            return

        # 第一次打开：给当前保存根目录
        if raw == "__root__":
            raw = str(root)

        # 拦截穿越，且只允许放在保存根目录内
        p = Path(raw).expanduser()
        try:
            p.resolve()
        except Exception:
            pass

        if not is_under(p, root) and p.resolve() != root.resolve():
            self._send_json(403, {
                "ok": False,
                "error": f"只能选择保存根目录以内的文件夹",
                "root": str(root),
            })
            return

        if not p.exists() or not p.is_dir():
            self._send_json(400, {"ok": False, "error": "目录不存在", "path": str(p)})
            return

        items = []
        try:
            for child in sorted(p.iterdir(), key=lambda x: (not x.is_dir(), x.name.lower())):
                if child.is_dir():
                    items.append({"name": child.name, "path": str(child), "isDir": True, "size": 0})
                elif child.is_file():
                    # include_files=1 时也列文件（手机端反向传输要选电脑上的文件）
                    if (qs.get("include_files") or [""])[0] == "1":
                        ext = os.path.splitext(child.name)[1].lower()
                        items.append({
                            "name": child.name,
                            "path": str(child),
                            "isDir": False,
                            "size": child.stat().st_size,
                            "isImage": ext in IMAGE_EXT,
                        })
        except PermissionError:
            self._send_json(403, {"ok": False, "error": "没有权限读取该目录"})
            return

        parent = str(p.parent) if is_under(p.parent, root) else None
        self._send_json(200, {
            "ok": True,
            "path": str(p),
            "parent": parent if parent else "",
            "root": str(root),
            "items": items,
        })

    # ---------- 电脑 → 手机：下载文件 ----------
    def _handle_download(self, qs):
        raw = (qs.get("path") or [""])[0].strip()
        if not raw:
            self._send_json(400, {"ok": False, "error": "缺少 path 参数"})
            return

        root = self.server.save_root
        p = Path(raw).expanduser()
        try:
            res = p.resolve()
        except Exception:
            self._send_json(400, {"ok": False, "error": "路径无效"})
            return

        # 只允许下载保存根目录以内的文件
        if not is_under(res, root):
            self._send_json(403, {"ok": False, "error": "只能下载保存根目录以内的文件"})
            return
        if not res.exists() or not res.is_file():
            self._send_json(404, {"ok": False, "error": "文件不存在"})
            return

        try:
            size = res.stat().st_size
        except Exception:
            size = 0
        name = res.name
        ext = os.path.splitext(name)[1].lower()
        is_image = ext in IMAGE_EXT
        ctype = mimetypes.guess_type(name)[0] or "application/octet-stream"

        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(size))
        self.send_header("Content-Disposition", "attachment; filename*=UTF-8''" + quote(name))
        self.send_header("X-Pb-Name", quote(name))
        self.send_header("X-Pb-Is-Image", "1" if is_image else "0")
        self._cors()
        self.end_headers()
        try:
            with open(res, "rb") as f:
                while True:
                    chunk = f.read(1024 * 256)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
        except Exception:
            pass
        print(f"[{now_str()}] 已发送 → {res}  ({size} bytes)")

    # ---------- 解析上传目标目录 ----------
    def _resolve_target_dir(self, meta, ctx=None) -> tuple:
        """按规则落盘，返回 (目录 Path, 相对根目录的显示名)。
        - 默认走 rules.json 的「类型 → 子目录」映射（图片进 图片/、文档进 文件/文档/ …）；
        - meta 带 target 时（高级用法），落到该相对目录；
        - 规则结果永远被限制在保存根目录内。"""
        root = self.server.save_root
        raw = (meta.get("target", "") or "").strip().replace("\\", "/")
        if raw == "__root__":
            return root, "."
        rel = sanitize_relpath(raw)
        if not rel:
            # 类型驱动：按文件名扩展名查规则
            name = sanitize_filename(meta.get("name", ""))
            rel = sanitize_relpath(rule_for(name, ctx or {})) or "文件"
        dest = (root / rel).resolve()
        if not is_under(dest, root):
            return root, "."
        dest.mkdir(parents=True, exist_ok=True)
        return dest, rel

    # ---------- 文件夹：接收「清单(表)+文件列表」，接收方新建文件夹并整理 ----------
    def _handle_folder_plan(self):
        """手机端先把文件夹的「表」发过来：{folder: 名字, files: [{relPath, size}]}
        电脑端只做校验并确认，真正建目录/整理是文件到达时按表做。"""
        payload = self._json_body()
        folder = sanitize_filename(payload.get("folder") or "未命名文件夹")
        files = payload.get("files") or []
        if not isinstance(files, list):
            self._send_json(400, {"ok": False, "error": "files 必须是数组"})
            return
        clean = []
        for f in files:
            if not isinstance(f, dict):
                continue
            rel = sanitize_relpath(str(f.get("relPath") or ""))
            if not rel:
                continue
            clean.append({"relPath": rel, "size": int(f.get("size") or 0)})
        total = sum(x["size"] for x in clean)
        print(f"[{now_str()}] 收到文件夹清单：{folder}（{len(clean)} 个文件，{total} 字节）")
        self._send_json(200, {
            "ok": True,
            "folder": folder,
            "files": clean,
            "count": len(clean),
            "totalBytes": total,
        })

    def _folder_dest(self, folder: str) -> tuple:
        """文件夹落盘根：保存根目录/文件夹名（限制在根内）。"""
        root = self.server.save_root
        name = sanitize_filename(folder or "未命名文件夹")
        dest = (root / name).resolve()
        if not is_under(dest, root) or dest == root.resolve():
            dest = root / "文件夹"
        dest.mkdir(parents=True, exist_ok=True)
        return dest, "." if dest == root else str(dest.relative_to(root)).replace("\\", "/")

    # ---------- 一次性上传 ----------
    def _handle_upload(self):
        meta = self._meta()
        filename = sanitize_filename(meta.get("name") or self.headers.get("X-Pb-File-Name") or "未命名")
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0:
            self._send_json(400, {"ok": False, "error": "empty body"})
            return

        data = self._read_body(length)
        saved = self._store_file(filename, data, meta)
        self._send_json(200, {"ok": True, "saved": saved})

    # ---------- 分块上传：初始化 ----------
    def _handle_init(self):
        meta = self._meta()
        filename = sanitize_filename(meta.get("name", "未命名"))
        total = int(meta.get("total", 0))
        payload = self._json_body()
        if payload:
            filename = sanitize_filename(payload.get("name", filename))
            total = int(payload.get("total", total))
            meta.update({k: payload[k] for k in ("target", "name") if k in payload})

        # 断点续传：优先用客户端带来的 uploadId（上次没传完的那个）
        resume_id = (meta.get("uploadId") or payload.get("uploadId") or "").strip()
        tmp_dir = self.server.tmp_dir
        tmp_dir.mkdir(parents=True, exist_ok=True)

        upload_id = resume_id or f"{int(time.time()*1000)}-{os.getpid()}-{threading.get_ident()}-{uuid.uuid4().hex[:6]}"
        part_path = tmp_dir / f"{upload_id}.part"

        with _state_lock:
            known = self.server.uploads.get(upload_id)
            if known is not None and known.get("name") == filename and known.get("total") == total:
                # 同一个文件、同一个总量 → 续传：沿用已有记录
                part_path = known["path"]
                received = int(known.get("received", 0))
                if part_path.exists():
                    try:
                        received = max(received, part_path.stat().st_size)
                    except Exception:
                        pass
                self.server.uploads[upload_id]["received"] = received
            else:
                # 新上传（或同名但分量不同 → 视为新的一轮，覆盖旧 part）
                received = 0
                try:
                    if part_path.exists():
                        part_path.unlink()
                except Exception:
                    pass
                self.server.uploads[upload_id] = {
                    "name": filename,
                    "total": total,
                    "received": 0,
                    "path": part_path,
                    "meta": meta,
                    "createdAt": now_str(),
                    "retries": 0,
                }
        store = getattr(self.server, "store", None)
        if store:
            store.save_uploads(self.server.uploads, tmp_dir)

        self._send_json(200, {
            "ok": True,
            "uploadId": upload_id,
            "name": filename,
            "received": received,
            "resume": received > 0,
        })

    # ---------- 分块上传：续传一块 ----------
    def _handle_chunk(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0:
            self._send_json(400, {"ok": False, "error": "empty chunk"})
            return

        qs = parse_qs(urlparse(self.path).query)
        upload_id = (qs.get("uploadId") or [""])[0]
        offset = int((qs.get("offset") or ["0"])[0])

        data = self._read_body(length)

        with _state_lock:
            info = self.server.uploads.get(upload_id)
        if not info:
            self._send_json(404, {"ok": False, "error": "unknown uploadId"})
            return

        with open(info["path"], "r+b" if info["path"].exists() else "wb") as f:
            f.seek(offset)
            f.write(data)

        with _state_lock:
            info["received"] = max(info["received"], offset + len(data))
            received = info["received"]
        store = getattr(self.server, "store", None)
        if store:
            store.save_uploads(self.server.uploads, self.server.tmp_dir)

        self._send_json(200, {"ok": True, "uploadId": upload_id, "received": received})

    # ---------- 分块上传：完成 ----------
    def _handle_complete(self):
        payload = self._json_body()
        upload_id = payload.get("uploadId", "")

        with _state_lock:
            info = self.server.uploads.pop(upload_id, None)
        store = getattr(self.server, "store", None)
        if store:
            store.save_uploads(self.server.uploads, self.server.tmp_dir)
        if not info:
            if store:
                store.mark_failed(upload_id, "unknown uploadId")
            self._send_json(404, {"ok": False, "error": "unknown uploadId"})
            return

        part = info["path"]
        if not part.exists():
            if store:
                store.mark_failed(upload_id, "part missing")
            self._send_json(400, {"ok": False, "error": "part missing"})
            return

        data = part.read_bytes()
        try:
            part.unlink()
        except Exception:
            pass

        saved = self._store_file(info["name"], data, info.get("meta", {}))
        self._send_json(200, {"ok": True, "saved": saved})

    # ---------- 落盘 ----------
    def _store_file(self, filename, data, meta=None):
        meta = meta or {}
        filename = sanitize_filename(filename)
        ctx = {
            "name": filename,
            "size": len(data),
            "clientIp": self.client_address[0],
            "time": now_str(),
        }

        folder = (meta.get("folder") or "").strip()
        if folder:
            # 文件夹模式：接收方按「表」新建目录结构：<根>/<folder>/<relPath 的目录>
            base, base_rel = self._folder_dest(folder)
            rel_path = sanitize_relpath(meta.get("relPath") or filename) or filename
            rel_dir = os.path.dirname(rel_path)
            dest_dir = (base / rel_dir).resolve() if rel_dir else base
            if not is_under(dest_dir, base):
                dest_dir = base
            dest_dir.mkdir(parents=True, exist_ok=True)
            rel = f"{base_rel}/{rel_path}".replace("\\", "/") if base_rel != "." else rel_path
            target = ensure_unique(dest_dir, os.path.basename(rel_path))
        else:
            dest_dir, rel = self._resolve_target_dir(meta, ctx)
            dest_dir.mkdir(parents=True, exist_ok=True)
            target = ensure_unique(dest_dir, filename)

        target.write_bytes(data)

        store = getattr(self.server, "store", None)
        digest = bc.sha256_bytes(data)
        ctx["name"] = target.name
        duplicate = store.has_hash(digest) if store else False
        rule = bc.match_rule(_rules, filename, ctx) or {}

        record = {
            "name": target.name,
            "dir": rel,
            "rel": rel,
            "path": str(target),
            "size": len(data),
            "time": now_str(),
            "sha256": digest,
            "duplicate": duplicate,
            "clientIp": self.client_address[0],
        }
        if store:
            store.add_history(record)
        with _state_lock:
            _recent.append(record)
            if len(_recent) > 200:
                del _recent[: len(_recent) - 200]

        # 规则动作（解压 / 复制 / 通知 / 自定义命令），失败不影响上传结果
        if store and rule.get("action"):
            record["actions"] = bc.run_actions(rule, target, store, self.server.save_root, ctx)

        print(f"[{now_str()}] 已保存 -> {target}  ({len(data)} bytes)"
              + ("  [内容重复]" if duplicate else ""))
        return record

    # ---------- 兜底网页（电脑端查看 + 手机浏览器可直接上传） ----------
    def _html_page(self):
        rows = []
        with _state_lock:
            for r in reversed(_recent[-30:]):
                rows.append(
                    f"<tr><td>{r['time']}</td><td>{r['dir']}</td>"
                    f"<td>{r['name']}</td><td>{r['size']} B</td></tr>"
                )
        table = "\n".join(rows) or '<tr><td colspan="4" style="color:#888">还没有收到文件</td></tr>'
        rules_txt = "；".join(r.get('name', '') + ' → ' + (r.get('dir') or '') for r in _rules)
        return f"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{APP_NAME}</title>
<style>
 body{{font-family:-apple-system,Segoe UI,PingFang SC,Microsoft YaHei,sans-serif;background:#f6f7f9;margin:0;padding:24px;color:#1f2328}}
 .card{{max-width:760px;margin:0 auto;background:#fff;border-radius:14px;padding:22px 24px;box-shadow:0 2px 12px rgba(0,0,0,.06)}}
 h1{{font-size:20px;margin:0 0 6px}} .sub{{color:#666;font-size:13px;margin-bottom:18px}}
 table{{width:100%;border-collapse:collapse;font-size:13px}} th,td{{text-align:left;padding:8px 10px;border-bottom:1px solid #eee}}
 th{{color:#888;font-weight:500}} code{{background:#f0f1f3;padding:2px 6px;border-radius:5px;font-size:12px}}
 .hint{{margin-top:16px;font-size:13px;color:#666}}
 .up{{margin:0 0 18px;padding:14px;background:#f0f7ff;border:1px solid #d6e6ff;border-radius:12px}}
 .up label{{display:block;font-size:13px;color:#444;margin-bottom:6px}}
 .up #file{{width:100%;font-size:14px}}
 .up button{{margin-top:10px;padding:10px 18px;font-size:15px;border:0;border-radius:10px;background:#2f6feb;color:#fff;font-weight:600}}
 .up #st{{margin-left:10px;font-size:13px;color:#2f6feb}}
 .up .tip{{font-size:12px;color:#777;margin-top:8px}}
</style></head><body><div class="card">
<h1>{APP_NAME} · 电脑端</h1>
<div class="sub">手机 App 或手机浏览器都能传；文件按规则直接落盘。</div>

<div class="up">
  <label for="file">📤 从这台设备上传文件（不用装 App）</label>
  <input id="file" type="file" multiple>
  <button id="send">上传</button><span id="st"></span>
  <div class="tip">选多个文件一起传。图片进「图片」，其他按规则进对应目录；同名自动加序号。</div>
</div>

<table><thead><tr><th>时间</th><th>目标目录</th><th>文件名</th><th>大小</th></tr></thead>
<tbody id="recent">{table}</tbody></table>
<div class="hint">保存根目录：<code>{self.server.save_root}</code><br>
落盘规则：{rules_txt}<br>
刷新页面看最新到达的文件。</div>
</div>
<script>
const st = document.getElementById('st');
document.getElementById('send').onclick = async () => {{
  const files = document.getElementById('file').files;
  if (!files.length) {{ st.textContent = '先选文件'; return; }}
  let ok = 0, fail = 0;
  for (const f of files) {{
    st.textContent = '正在传 ' + f.name + ' …';
    try {{
      const r = await fetch('/api/upload', {{
        method: 'POST',
        headers: {{
          'Content-Type': 'application/octet-stream',
          'X-Pb-Meta': encodeURIComponent(JSON.stringify({{ name: f.name, total: f.size }}))
        }},
        body: f
      }});
      const j = await r.json();
      if (j.ok) ok++; else fail++;
    }} catch (e) {{ fail++; }}
  }}
  st.textContent = '完成：成功 ' + ok + (fail ? '，失败 ' + fail : '');
  document.getElementById('file').value = '';
}};
</script>
</body></html>"""


def main():
    parser = argparse.ArgumentParser(description="Phone Bridge 电脑端服务")
    parser.add_argument("--port", type=int, default=8765, help="监听端口，默认 8765")
    parser.add_argument("--name", default=socket.gethostname(), help="电脑显示名")
    parser.add_argument("--root", default=None, help="保存根目录，默认在当前目录的「手机传过来」")
    parser.add_argument("--no-discovery", action="store_true", help="关闭 UDP 自动发现（默认开启）")
    parser.add_argument("--rules", default=None, help="落盘规则文件（JSON），默认读保存根目录旁的 rules.json")
    parser.add_argument("--http", action="store_true", help="强制用 HTTP（默认 HTTPS + 证书指纹）")
    args = parser.parse_args()

    root = Path(args.root).expanduser().resolve() if args.root else (Path(__file__).resolve().parent / "手机传过来")
    root.mkdir(parents=True, exist_ok=True)
    images_dir = root / "图片"
    files_dir = root / "文件"
    images_dir.mkdir(exist_ok=True)
    files_dir.mkdir(exist_ok=True)
    tmp_dir = root / ".incoming"
    tmp_dir.mkdir(exist_ok=True)

    # 落盘规则：优先 --rules，其次 root/rules.json，再次脚本目录 rules.json
    rules_loaded = False
    if args.rules:
        rp = Path(args.rules).expanduser().resolve()
        if rp.exists():
            try:
                data = json.loads(rp.read_text(encoding="utf-8"))
                rules = data.get("rules") if isinstance(data, dict) else data
                if isinstance(rules, list) and rules:
                    global _rules
                    _rules = rules
                    rules_loaded = True
            except Exception as e:
                print(f"[规则] 读取 {rp} 失败：{e}")
    if not rules_loaded:
        rules_loaded = load_rules(root)

    ips = get_lan_ips()

    # 安全层：生成自签名证书，给 HTTPS 用（手机端会校验指纹）
    cert_path, key_path, fp = ensure_self_signed_cert(root / ".certs", ips, name=args.name)
    https_ok = cert_path is not None and key_path is not None

    server = ThreadingHTTPServer(("0.0.0.0", args.port), BridgeHandler)
    server.friendly_name = args.name
    server.save_root = root
    server.images_dir = images_dir
    server.files_dir = files_dir
    server.tmp_dir = tmp_dir
    store = bc.BridgeStore(root)
    server.store = store
    server.uploads = store.restore_uploads(tmp_dir)
    server.address = ips[0] if ips else ""
    server.lan_ips = ips
    server.https_enabled = False
    server.cert_fingerprint = ""

    if https_ok and not args.http:
        try:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(certfile=str(cert_path), keyfile=str(key_path))
            server.socket = ctx.wrap_socket(server.socket, server_side=True)
            server.https_enabled = True
            server.cert_fingerprint = fp
        except Exception as e:
            print(f"[证书] HTTPS 启动失败，退回 HTTP：{e}")

    # UDP 自动发现：手机开了热点、电脑连热点时，手机不知道电脑的新 IP，靠它自己找到
    stop_event = threading.Event()
    _discovery_state["name"] = args.name
    _discovery_state["port"] = args.port
    _discovery_state["ips"] = ips
    _discovery_state["https"] = bool(getattr(server, "https_enabled", False))
    discovery_ok = False
    if not args.no_discovery:
        discovery_ok = start_discovery_listener(stop_event) is not None

    print("=" * 60)
    print(f"  {APP_NAME} 电脑端已启动（协议 v{PROTOCOL_VERSION}）")
    print(f"  保存根目录: {root}")
    print("  落盘规则（改 rules.json 后重启即可生效）:")
    for r in _rules:
        m = ", ".join(r.get("match") or []) or "(空)"
        print(f"    {r.get('name','')} [{m}] → {root / (r.get('dir') or '文件')}")
    print("-" * 60)
    print("  手机端地址（电脑有几张网卡就有几个，手机走哪个网就用哪个）:")
    scheme = "https" if server.https_enabled else "http"
    for ip in ips:
        print(f"    {scheme}://{ip}:{args.port}")
    print(f"  本机浏览器查看:        {scheme}://127.0.0.1:{args.port}")
    if server.https_enabled:
        print(f"  证书指纹(SHA-256):     {server.cert_fingerprint}")
        print("  （手机端首次连接会校验证书指纹；浏览器会提示自签名证书，点继续即可）")
    print("-" * 60)
    print("  保持本窗口开启；手机与电脑需在同一个 Wi-Fi 或热点下。")
    print("  手机端可先「测试连通性」，再改目标文件夹，再上传。")
    q = store.queue_status()
    print(f"  传输历史: {q['history']} 条（.pb/history.json）  待续传: {q['pending']} 个")
    wl = store.whitelist()
    print(f"  设备白名单: {'开启' if wl.get('enabled') else '关闭'}（.pb/settings.json）")
    if discovery_ok:
        print("  UDP 自动发现已开启：手机开热点、电脑连热点时，手机端可自动找到本机。")
    else:
        print("  UDP 自动发现未开启（端口被占或已关闭），按上面地址手动填也能用。")
    print("  按 Ctrl+C 停止服务。")
    print("=" * 60)
    sys.stdout.flush()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n停止服务...")
    finally:
        stop_event.set()
        server.server_close()


if __name__ == "__main__":
    main()
