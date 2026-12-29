#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Phone Bridge 电脑端 · 桌宠版（PySide6）

一只常驻桌面的橘猫桌宠：无边框、透明、置顶、可拖拽；单击展开控制面板，
面板里看状态、手机连接地址（可复制）、传输历史、白名单/规则，并支持
启动/停止服务、开机自启、退出。

服务逻辑完全复用 bridge_server（纯 Python），桌宠只管界面与生命周期。

运行：python pet_app.py
打包：pyinstaller --onefile --noconsole --icon assets/cat.ico pet_app.spec
"""

import argparse
import json
import math
import os
import random
import socket
import sys
import threading
from pathlib import Path

from PySide6.QtCore import Qt, QTimer, QPoint, QPointF, QRectF, QEasingCurve
from PySide6.QtGui import (QPainter, QColor, QBrush, QPen, QPainterPath, QFont,
                           QAction, QIcon, QPixmap, QPolygonF, QGuiApplication)
from PySide6.QtWidgets import (QApplication, QWidget, QMenu, QSystemTrayIcon,
                               QVBoxLayout, QHBoxLayout, QLabel, QPushButton,
                               QTableWidget, QTableWidgetItem, QHeaderView,
                               QFrame, QAbstractItemView, QCheckBox, QSizePolicy)

import bridge_server as bs

APP_TITLE = "Phone Bridge"
POLL_MS = 1000


def _port_in_use(port):
    """探测本机 port 是否已有 TCP 服务在监听（用于提示用户关掉旧版）。"""
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(0.6)
        try:
            s.connect(("127.0.0.1", port))
            return True
        except OSError:
            return False
        finally:
            s.close()
    except Exception:
        return False

# ---------- 配色（深色主题，与橘猫桌宠呼应） ----------
C_BG = "#1E1E2E"
C_CARD = "#282A3A"
C_CARD2 = "#303247"
C_TEXT = "#E8EAF0"
C_MUTED = "#8A8FA8"
C_ACCENT = "#F6A93B"     # 橘猫色
C_GREEN = "#3FB950"
C_RED = "#F85149"
C_YELLOW = "#D29922"


def hexq(s, alpha=255):
    c = QColor(s)
    c.setAlpha(alpha)
    return c


# ============================================================
# 橘猫桌宠（QPainter 手绘，无外部图片）
# ============================================================

class PetWindow(QWidget):
    """悬浮橘猫：无边框、透明、置顶、可拖拽、单击开面板、右键菜单。"""

    def __init__(self, controller):
        super().__init__()
        self.controller = controller
        self.setWindowFlags(Qt.FramelessWindowHint | Qt.WindowStaysOnTopHint | Qt.Tool)
        self.setAttribute(Qt.WA_TranslucentBackground, True)
        self.setFixedSize(150, 150)

        self._drag = None
        self._press_pos = None

        # 动画状态
        self._breath = 0.0          # 呼吸相位
        self._blink_open = 1.0      # 1=睁眼 0=闭眼（过渡用）
        self._blink_target = 1.0
        self._next_blink = random.randint(60, 130)   # 下一次眨眼的 tick 数
        self._tick = 0
        self._happy = 0.0           # 点击后短暂开心（腮红+眯眼）

        self._timer = QTimer(self)
        self._timer.timeout.connect(self._animate)
        self._timer.start(40)       # 25fps

    # ---------- 动画 ----------
    def _animate(self):
        self._tick += 1
        self._breath += 0.12
        # 眨眼
        if self._blink_open != self._blink_target:
            d = 0.35 if self._blink_target == 0 else 0.22
            if abs(self._blink_open - self._blink_target) <= d:
                self._blink_open = self._blink_target
            else:
                self._blink_open += d if self._blink_target < self._blink_open else -d
        elif self._tick >= self._next_blink:
            self._blink_target = 0.0
            self._tick = 0
            self._next_blink = random.randint(60, 130)
        else:
            if self._blink_target == 0 and self._tick > 3:
                self._blink_target = 1.0
                self._tick = 0
        # 开心衰减
        if self._happy > 0:
            self._happy = max(0.0, self._happy - 0.02)
        self.update()

    def _poke(self):
        self._happy = 1.0
        self._blink_target = 0.0   # 点一下眯眼

    # ---------- 交互 ----------
    def mousePressEvent(self, e):
        if e.button() == Qt.LeftButton:
            self._drag = e.globalPosition().toPoint() - self.frameGeometry().topLeft()
            self._press_pos = e.globalPosition().toPoint()

    def mouseMoveEvent(self, e):
        if self._drag is not None and (e.buttons() & Qt.LeftButton):
            self.move(e.globalPosition().toPoint() - self._drag)

    def mouseReleaseEvent(self, e):
        if e.button() == Qt.LeftButton and self._press_pos is not None:
            delta = e.globalPosition().toPoint() - self._press_pos
            if delta.manhattanLength() < 6:      # 没拖动 → 视为单击
                self._poke()
                self.controller.toggle_panel()
        self._drag = None
        self._press_pos = None

    def contextMenuEvent(self, e):
        self.controller.show_menu(e.globalPos())

    def enterEvent(self, e):
        self._happy = max(self._happy, 0.6)
        super().enterEvent(e)

    # ---------- 绘制 ----------
    def paintEvent(self, e):
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing, True)

        breath = 1.0 + 0.025 * math.sin(self._breath)
        cx, cy = 75.0, 82.0
        p.translate(cx, cy)
        p.scale(breath, breath)
        p.translate(-cx, -cy)

        # 阴影
        p.setPen(Qt.NoPen)
        p.setBrush(QColor(0, 0, 0, 28))
        p.drawEllipse(QRectF(40, 128, 70, 12))

        # 耳朵（背面，先画）
        p.setBrush(QColor("#E8922C"))
        left_ear = QPolygonF([QPointF(30, 44), QPointF(24, 12), QPointF(62, 30)])
        right_ear = QPolygonF([QPointF(120, 44), QPointF(126, 12), QPointF(88, 30)])
        p.drawPolygon(left_ear)
        p.drawPolygon(right_ear)
        # 内耳
        p.setBrush(QColor("#F9C6B3"))
        p.drawPolygon(QPolygonF([QPointF(33, 39), QPointF(30, 20), QPointF(54, 31)]))
        p.drawPolygon(QPolygonF([QPointF(117, 39), QPointF(120, 20), QPointF(96, 31)]))

        # 脸（大圆）
        p.setBrush(QColor("#F6A93B"))
        p.setPen(QPen(QColor("#E8922C"), 2))
        p.drawEllipse(QRectF(22, 28, 106, 100))

        # 头顶花纹
        p.setPen(QPen(QColor("#E8922C"), 3))
        p.drawLine(QPointF(75, 28), QPointF(72, 46))
        p.drawLine(QPointF(72, 46), QPointF(65, 48))
        p.drawLine(QPointF(72, 46), QPointF(80, 48))

        # 眼睛
        eye_open = self._blink_open
        p.setPen(Qt.NoPen)
        p.setBrush(QColor("#3B2A20"))
        if eye_open > 0.05:
            h = 13 * eye_open
            if h < 2.5:   # 几乎闭合 → 画弧线
                p.setPen(QPen(QColor("#3B2A20"), 2.5))
                p.setBrush(Qt.NoBrush)
                p.drawArc(QRectF(46, 70, 18, 10), 200 * 16, 140 * 16)
                p.drawArc(QRectF(86, 70, 18, 10), 200 * 16, 140 * 16)
            else:
                p.setPen(Qt.NoPen)
                p.setBrush(QColor("#3B2A20"))
                p.drawEllipse(QRectF(48, 71 - (13 - h) / 2, 10, h))
                p.drawEllipse(QRectF(92, 71 - (13 - h) / 2, 10, h))
                # 高光
                p.setBrush(QColor(255, 255, 255, 220))
                p.drawEllipse(QRectF(51, 71 - (13 - h) / 2, 3.4, 4.2))
                p.drawEllipse(QRectF(95, 71 - (13 - h) / 2, 3.4, 4.2))

        # 鼻子
        p.setPen(Qt.NoPen)
        p.setBrush(QColor("#E86A7A"))
        nose = QPolygonF([QPointF(75, 86), QPointF(70, 93), QPointF(80, 93)])
        p.drawPolygon(nose)

        # 嘴（w 形）
        p.setPen(QPen(QColor("#7A4A1F"), 2))
        p.setBrush(Qt.NoBrush)
        mouth = QPainterPath()
        mouth.moveTo(75, 93)
        mouth.quadTo(69, 100, 62, 94)
        mouth.moveTo(75, 93)
        mouth.quadTo(81, 100, 88, 94)
        p.drawPath(mouth)

        # 胡须
        p.setPen(QPen(QColor(255, 255, 255, 170), 1.6))
        for (sx, sy, ex, ey) in [(38, 82, 16, 78), (38, 90, 15, 91), (38, 98, 18, 103),
                                 (112, 82, 134, 78), (112, 90, 135, 91), (112, 98, 132, 103)]:
            p.drawLine(QPointF(sx, sy), QPointF(ex, ey))

        # 腮红（开心时更明显）
        blush_a = 90 + int(90 * self._happy)
        p.setPen(Qt.NoPen)
        p.setBrush(QColor(245, 150, 150, blush_a))
        p.drawEllipse(QRectF(36, 96, 16, 9))
        p.drawEllipse(QRectF(98, 96, 16, 9))

        p.end()


# ============================================================
# 控制面板（深色圆角卡片）
# ============================================================

class PanelWindow(QWidget):
    def __init__(self, controller):
        super().__init__()
        self.controller = controller
        self.setWindowFlags(Qt.FramelessWindowHint | Qt.Tool)
        self.setAttribute(Qt.WA_TranslucentBackground, True)
        self.setFixedSize(400, 560)

        self._build_ui()
        self._poll = QTimer(self)
        self._poll.timeout.connect(self.refresh)
        self._poll.start(POLL_MS)

    # ---------- UI ----------
    def _build_ui(self):
        outer = QVBoxLayout(self)
        outer.setContentsMargins(14, 14, 14, 14)

        card = QFrame(self)
        card.setObjectName("card")
        card.setStyleSheet(f"""
            #card {{ background-color: {C_BG}; border-radius: 16px; }}
        """)
        outer.addWidget(card)

        v = QVBoxLayout(card)
        v.setContentsMargins(18, 16, 18, 16)
        v.setSpacing(12)

        # 标题栏
        head = QHBoxLayout()
        dot = QLabel("●")
        dot.setStyleSheet(f"color:{C_GREEN}; font-size:14px;")
        self._dot = dot
        title = QLabel(APP_TITLE)
        title.setStyleSheet(f"color:{C_TEXT}; font-size:15px; font-weight:600;")
        self._status = QLabel("启动中…")
        self._status.setStyleSheet(f"color:{C_MUTED}; font-size:12px;")
        head.addWidget(dot)
        head.addWidget(title)
        head.addStretch(1)
        head.addWidget(self._status)
        v.addLayout(head)

        # 服务控制
        btn_row = QHBoxLayout()
        self._btn_stop = self._btn("停止服务", C_RED, self.controller.stop_service)
        self._btn_start = self._btn("启动服务", C_GREEN, self.controller.start_service)
        btn_row.addWidget(self._btn_start)
        btn_row.addWidget(self._btn_stop)
        v.addLayout(btn_row)

        # 地址（可复制）
        addr_card = self._section("手机连接地址（点击复制）")
        self._addr = QLabel("—")
        self._addr.setStyleSheet(f"color:{C_ACCENT}; font-size:13px; font-weight:600;")
        self._addr.setCursor(Qt.PointingHandCursor)
        self._addr.mousePressEvent = self._copy_addr
        addr_card.addWidget(self._addr)
        tip = QLabel("手机和电脑要在同一个 Wi-Fi / 热点下")
        tip.setStyleSheet(f"color:{C_MUTED}; font-size:11px;")
        addr_card.addWidget(tip)
        v.addLayout(addr_card)

        # 统计
        self._stats = QLabel("")
        self._stats.setStyleSheet(f"color:{C_MUTED}; font-size:11px;")
        v.addWidget(self._stats)

        # 历史列表
        hist = self._section("最近收到的文件")
        self._table = QTableWidget(0, 4)
        self._table.setHorizontalHeaderLabels(["时间", "目录", "文件名", "大小"])
        self._table.verticalHeader().setVisible(False)
        self._table.setEditTriggers(QAbstractItemView.NoEditTriggers)
        self._table.setSelectionMode(QAbstractItemView.NoSelection)
        self._table.setShowGrid(False)
        self._table.setFocusPolicy(Qt.NoFocus)
        self._table.horizontalHeader().setSectionResizeMode(2, QHeaderView.Stretch)
        self._table.horizontalHeader().setSectionResizeMode(0, QHeaderView.ResizeToContents)
        self._table.horizontalHeader().setSectionResizeMode(1, QHeaderView.ResizeToContents)
        self._table.horizontalHeader().setSectionResizeMode(3, QHeaderView.ResizeToContents)
        self._table.setStyleSheet(f"""
            QTableWidget {{ background: {C_CARD}; color: {C_TEXT}; border-radius: 8px;
                            gridline-color: {C_CARD2}; }}
            QHeaderView::section {{ background: {C_CARD2}; color: {C_MUTED}; border: none;
                                   padding: 6px; font-size: 11px; }}
            QTableWidget::item {{ padding: 5px; font-size: 12px; border-bottom: 1px solid {C_CARD2}; }}
        """)
        hist.addWidget(self._table)
        v.addLayout(hist, 1)

        # 底部
        foot = QHBoxLayout()
        btn_open = self._btn("打开目录", C_CARD2, self.controller.open_root)
        self._auto = QCheckBox("开机自启")
        self._auto.setStyleSheet(f"QCheckBox {{ color:{C_MUTED}; font-size:12px; }}")
        self._auto.setChecked(self.controller.is_autostart())
        self._auto.toggled.connect(self.controller.toggle_autostart)
        btn_quit = self._btn("退出", C_CARD2, self.controller.quit)
        foot.addWidget(btn_open)
        foot.addWidget(self._auto)
        foot.addStretch(1)
        foot.addWidget(btn_quit)
        v.addLayout(foot)

    def _section(self, title):
        box = QVBoxLayout()
        box.setSpacing(6)
        lbl = QLabel(title)
        lbl.setStyleSheet(f"color:{C_MUTED}; font-size:11px;")
        box.addWidget(lbl)
        return box

    def _btn(self, text, color, handler):
        b = QPushButton(text)
        b.setCursor(Qt.PointingHandCursor)
        b.setStyleSheet(f"""
            QPushButton {{ background:{color}; color:white; border:none; border-radius:8px;
                           padding:8px 14px; font-size:12px; font-weight:600; }}
            QPushButton:hover {{ opacity:0.9; }}
            QPushButton:pressed {{ background:{C_CARD2}; }}
        """)
        b.clicked.connect(handler)
        return b

    # ---------- 动作 ----------
    def _copy_addr(self, e):
        txt = self._addr.text()
        if txt and txt != "—":
            QGuiApplication.clipboard().setText(txt)
            self._addr.setText(f"{txt}  ✓ 已复制")
            QTimer.singleShot(1200, self.refresh)

    def set_status(self, running, addr, detail):
        self._dot.setStyleSheet(f"color:{C_GREEN if running else C_RED}; font-size:14px;")
        self._status.setText("运行中" if running else "已停止")
        self._status.setStyleSheet(f"color:{C_GREEN if running else C_RED}; font-size:12px;")
        self._addr.setText(addr or "—")
        self._btn_start.setEnabled(not running)
        self._btn_stop.setEnabled(running)

    def refresh(self):
        c = self.controller
        c.refresh_panel(self)


# ============================================================
# 服务控制器（复用 bridge_server）
# ============================================================

class BridgeController:
    def __init__(self, args):
        self.args = args
        self.server = None
        self.thread = None
        self.stop_event = threading.Event()
        self.root_dir = None
        self.ips = []
        self.addr = ""
        self.status_detail = ""
        self.store = None
        self._last_len = -1

        self.app = QApplication.instance() or QApplication(sys.argv)
        self.pet = PetWindow(self)
        self.panel = PanelWindow(self)

    # ---------- 服务 ----------
    def start_service(self):
        if self.server is not None:
            return
        args = self.args
        # 默认保存目录：打包后取 exe 所在目录（_MEIPASS 是临时目录，退出即清空，不能用）
        if args.root:
            root = Path(args.root).expanduser().resolve()
        else:
            if getattr(sys, "frozen", False):
                base = Path(sys.executable).resolve().parent
            else:
                base = Path(__file__).resolve().parent
            root = base / "手机传过来"
        root.mkdir(parents=True, exist_ok=True)
        images = root / "图片"
        files = root / "文件"
        images.mkdir(exist_ok=True)
        files.mkdir(exist_ok=True)
        tmp = root / ".incoming"
        tmp.mkdir(exist_ok=True)

        # 规则
        if args.rules:
            rp = Path(args.rules).expanduser().resolve()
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
        self.root_dir = root
        self.ips = ips

        # 端口占用检测：Windows 下 REUSEADDR 会让重复绑定静默成功，
        # 所以先用连接探测判断本机该端口是否已有服务在监听（如旧版还在跑）。
        if _port_in_use(args.port):
            self.status_detail = f"端口 {args.port} 被占用，请先关闭旧版 Phone Bridge"
            print(f"[启动] 端口 {args.port} 已被占用")
            self.addr = ""
            self.refresh_panel(self.panel)
            self.update_tray()
            return

        cert_path, key_path, fp = bs.ensure_self_signed_cert(root / ".certs", ips, name=args.name)
        https_ok = cert_path is not None and key_path is not None

        server = bs.ThreadingHTTPServer(("0.0.0.0", args.port), bs.BridgeHandler)
        server.friendly_name = args.name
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
        if https_ok and not getattr(args, "http", False):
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
        self.store = store

        if not args.no_discovery:
            bs._discovery_state["name"] = args.name
            bs._discovery_state["port"] = args.port
            bs._discovery_state["ips"] = ips
            bs._discovery_state["https"] = bool(server.https_enabled)
            bs.start_discovery_listener(self.stop_event)

        self.thread = threading.Thread(target=server.serve_forever, daemon=True)
        self.thread.start()

        scheme = "https" if server.https_enabled else "http"
        first = f"{scheme}://{ips[0]}:{args.port}" if ips else f"{scheme}://127.0.0.1:{args.port}"
        self.addr = first
        self.status_detail = (f"证书指纹：{server.cert_fingerprint}" if server.cert_fingerprint
                              else "HTTP 模式（未加密）")
        self._last_len = -1
        self.refresh_panel(self.panel)
        self.update_tray()

    def stop_service(self):
        if self.server is None:
            return
        try:
            self.stop_event.set()
            self.server.shutdown()
            self.server.server_close()
        except Exception:
            pass
        self.server = None
        self.refresh_panel(self.panel)
        self.update_tray()

    # ---------- 面板/托盘刷新 ----------
    def refresh_panel(self, panel):
        running = self.server is not None
        panel.set_status(running, self.addr if running else "", self.status_detail)
        q = self.store.queue_status() if self.store else {"history": 0, "pending": 0, "items": []}
        wl = "开" if (self.store and self.store.whitelist().get("enabled")) else "关"
        panel._stats.setText(
            f"保存目录：{self.root_dir or '—'}\n历史 {q['history']} 条 · 待续传 {q['pending']} · 白名单 {wl} · 端口 {self.args.port}")
        # 历史列表
        try:
            with bs._state_lock:
                items = list(bs._recent[-60:])
        except Exception:
            items = []
        if len(items) != self._last_len:
            if self._last_len != -1 and len(items) > self._last_len:
                self.pet._poke()   # 收到新文件，桌宠开心一下
            self._last_len = len(items)
            panel._table.setRowCount(0)
            for r in reversed(items):
                row = panel._table.rowCount()
                panel._table.insertRow(row)
                vals = (r.get("time", ""), r.get("dir", ""), r.get("name", ""),
                        self._fmt_size(int(r.get("size") or 0)))
                for col, val in enumerate(vals):
                    it = QTableWidgetItem(str(val))
                    it.setForeground(QColor(C_TEXT) if col in (2, 3) else QColor(C_MUTED))
                    panel._table.setItem(row, col, it)

    @staticmethod
    def _fmt_size(n):
        if n < 1024:
            return f"{n} B"
        if n < 1024 * 1024:
            return f"{n / 1024:.1f} KB"
        return f"{n / 1024 / 1024:.1f} MB"

    # ---------- 面板显隐 ----------
    def toggle_panel(self):
        if self.panel.isVisible():
            self.panel.hide()
        else:
            self._place_panel()
            self.panel.show()
            self.panel.raise_()

    def _place_panel(self):
        # 面板显示在桌宠右侧，越界则放左侧
        pet_pos = self.pet.frameGeometry()
        screen = QGuiApplication.primaryScreen().availableGeometry()
        x = pet_pos.right() + 12
        if x + self.panel.width() > screen.right():
            x = pet_pos.left() - self.panel.width() - 12
        y = pet_pos.top() - 20
        y = max(screen.top() + 4, min(y, screen.bottom() - self.panel.height() - 4))
        self.panel.move(x, y)

    # ---------- 托盘 ----------
    def _ensure_tray(self):
        if not hasattr(self, "_tray") or self._tray is None:
            icon = QIcon()
            pm = QPixmap(64, 64)
            pm.fill(Qt.transparent)
            p = QPainter(pm)
            p.setRenderHint(QPainter.Antialiasing)
            p.setBrush(QColor("#F6A93B"))
            p.setPen(Qt.NoPen)
            p.drawEllipse(4, 4, 56, 56)
            p.setBrush(QColor("#E8922C"))
            p.drawPolygon(QPolygonF([QPointF(12, 30), QPointF(6, 6), QPointF(36, 18)]))
            p.drawPolygon(QPolygonF([QPointF(52, 30), QPointF(58, 6), QPointF(28, 18)]))
            p.setBrush(QColor("#3B2A20"))
            p.drawEllipse(20, 28, 8, 10)
            p.drawEllipse(36, 28, 8, 10)
            p.end()
            icon.addPixmap(pm)
            self._tray = QSystemTrayIcon(icon)
            self._tray.setToolTip(APP_TITLE)
            menu = QMenu()
            a_show = QAction("显示面板", menu)
            a_show.triggered.connect(self.show_panel)
            a_root = QAction("打开保存目录", menu)
            a_root.triggered.connect(self.open_root)
            a_quit = QAction("退出", menu)
            a_quit.triggered.connect(self.quit)
            menu.addAction(a_show)
            menu.addAction(a_root)
            menu.addSeparator()
            menu.addAction(a_quit)
            self._tray.setContextMenu(menu)
            self._tray.activated.connect(self._on_tray_click)
            self._tray.show()
        return self._tray

    def _on_tray_click(self, reason):
        if reason == QSystemTrayIcon.Trigger:
            self.toggle_panel()

    def update_tray(self):
        try:
            self._ensure_tray().setToolTip(
                f"{APP_TITLE} · {self.addr}" if self.addr else APP_TITLE)
        except Exception:
            pass

    def show_panel(self):
        self._place_panel()
        self.panel.show()
        self.panel.raise_()

    def show_menu(self, global_pos):
        menu = QMenu()
        a_show = QAction("显示面板", menu)
        a_show.triggered.connect(self.show_panel)
        a_root = QAction("打开保存目录", menu)
        a_root.triggered.connect(self.open_root)
        a_quit = QAction("退出", menu)
        a_quit.triggered.connect(self.quit)
        menu.addAction(a_show)
        menu.addAction(a_root)
        menu.addSeparator()
        menu.addAction(a_quit)
        menu.exec(global_pos)

    # ---------- 其他 ----------
    def open_root(self):
        if self.root_dir:
            try:
                os.startfile(str(self.root_dir))
            except Exception:
                pass

    def toggle_autostart(self, enabled):
        set_autostart(enabled)

    def is_autostart(self):
        return is_autostart_enabled()

    def quit(self):
        self.stop_service()
        try:
            if hasattr(self, "_tray") and self._tray:
                self._tray.hide()
        except Exception:
            pass
        self.app.quit()

    def run(self):
        self.pet.show()
        self._ensure_tray()
        self.start_service()
        if not getattr(self.args, "minimized", False):
            # 首次启动默认打开一次面板，让用户看到地址
            QTimer.singleShot(400, self.show_panel)
        self.update_tray()
        self.app.exec()


# ---------- 开机自启（注册表 HKCU Run，指向打包后 exe） ----------

def _exe_command(extra_args):
    if getattr(sys, "frozen", False):
        return f'"{sys.executable}" {extra_args}'
    python = sys.executable
    pw = python.replace("python.exe", "pythonw.exe")
    exe = pw if os.path.exists(pw) else python
    return f'"{exe}" "{os.path.abspath(__file__)}" {extra_args}'


def set_autostart(enable=True, extra_args="--minimized"):
    try:
        import winreg
        key_path = r"Software\Microsoft\Windows\CurrentVersion\Run"
        with winreg.CreateKey(winreg.HKEY_CURRENT_USER, key_path) as k:
            if enable:
                winreg.SetValueEx(k, "PhoneBridge", 0, winreg.REG_SZ,
                                  _exe_command(extra_args))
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


def main():
    parser = argparse.ArgumentParser(description="Phone Bridge 电脑端 · 桌宠")
    parser.add_argument("--port", type=int, default=8765, help="监听端口，默认 8765")
    parser.add_argument("--name", default=socket.gethostname(), help="电脑显示名")
    parser.add_argument("--root", default=None, help="保存根目录")
    parser.add_argument("--no-discovery", action="store_true", help="关闭 UDP 自动发现")
    parser.add_argument("--rules", default=None, help="落盘规则文件")
    parser.add_argument("--minimized", action="store_true", help="启动后不自动弹面板")
    args = parser.parse_args()

    # 高 DPI 下避免模糊（Qt6 默认已启用，这里显式兜底）
    QGuiApplication.setHighDpiScaleFactorRoundingPolicy(
        Qt.HighDpiScaleFactorRoundingPolicy.PassThrough)

    controller = BridgeController(args)
    controller.run()


if __name__ == "__main__":
    main()
