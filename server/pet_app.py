#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Phone Bridge 电脑端 · 白泽桌宠版（PySide6）

一只常驻桌面的 Q 版仙侠风白泽瑞兽桌宠：无边框、透明、置顶、可拖拽；
脚踏祥云、手持灵简，自带仙气灵光粒子、眨眼微笑与仙语气泡交互；
单击展开墨玉仙侠风控制面板，查看状态、手机连接地址（可复制）、传输历史，
并支持启动/停止服务、调整桌宠大小、开机自启与退出。

服务逻辑完全复用 bridge_server（纯 Python），桌宠只管界面与生命周期。

运行：python pet_app.py
打包：pyinstaller PhoneBridge.spec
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

from PySide6.QtCore import Qt, QTimer, QPoint, QPointF, QRectF
from PySide6.QtGui import (QPainter, QColor, QBrush, QPen, QPainterPath, QFont,
                           QAction, QIcon, QPixmap, QGuiApplication,
                           QRadialGradient, QLinearGradient, QConicalGradient)
from PySide6.QtWidgets import (QApplication, QWidget, QMenu, QSystemTrayIcon,
                               QVBoxLayout, QHBoxLayout, QLabel, QPushButton,
                               QTableWidget, QTableWidgetItem, QHeaderView,
                               QFrame, QAbstractItemView, QCheckBox)

import bridge_server as bs

APP_TITLE = "Phone Bridge · 白泽传书"
POLL_MS = 1000


def _asset_path(filename):
    """兼容源码运行与 PyInstaller 打包（_MEIPASS）的资源定位。"""
    candidates = []
    if getattr(sys, "frozen", False):
        if hasattr(sys, "_MEIPASS"):
            candidates.append(Path(sys._MEIPASS) / "assets" / filename)
        candidates.append(Path(sys.executable).resolve().parent / "assets" / filename)
    here = Path(__file__).resolve().parent
    candidates.append(here.parent / "assets" / filename)
    candidates.append(here / "assets" / filename)
    for p in candidates:
        if p.exists():
            return str(p)
    return ""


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


# ---------- 配色（墨玉青金仙侠风，与白泽瑞兽呼应） ----------
C_BG = "#141D26"          # 墨玉深青底色
C_BORDER = "#2D4954"      # 青玉描边
C_CARD = "#1B2834"        # 卡片底色
C_CARD2 = "#233444"       # 次级卡片 / 按钮
C_TEXT = "#EDF4F7"        # 月白主文字
C_MUTED = "#8EA6B4"       # 烟青次文字
C_ACCENT = "#68D8CE"      # 青玉亮色
C_GOLD = "#E8C678"        # 鎏金色
C_GREEN = "#48C78E"       # 翠绿（运行中）
C_RED = "#E86A6A"         # 朱砂红（停止）
C_MENU_BG = "#18232E"

BAIZE_QUOTES_POKE = [
    "主公唤我？灵简已备好~",
    "摸摸头，今日福气满满✨",
    "白泽在此，传书瞬息即达~",
    "祥云护体，万事顺遂~",
    "有文件要传？点我展开面板~",
]

BAIZE_QUOTES_PET = [
    "蹭蹭~ 好暖和的灵气✨",
    "嘿嘿，白泽最喜欢被顺毛啦~",
    "瑞气盈门，平安喜乐~",
    "铃铛叮当，好运将至~",
]

BAIZE_QUOTES_DRAG = [
    "腾云驾雾中~",
    "轻轻拎呀，云朵要飘啦~",
    "去这边巡游吗？",
]


# ============================================================
# Q 版仙侠白泽桌宠（高精透明立绘 + 实时仙气粒子与交互动效）
# ============================================================

class _SpiritMote:
    """漂浮在白泽周身的灵气光点 / 仙光星芒。"""
    __slots__ = ("x", "y", "vx", "vy", "size", "life", "max_life", "is_gold", "star")

    def __init__(self, x, y, vx, vy, size, max_life, is_gold=True, star=False):
        self.x = x
        self.y = y
        self.vx = vx
        self.vy = vy
        self.size = size
        self.life = 0.0
        self.max_life = max_life
        self.is_gold = is_gold
        self.star = star


class PetWindow(QWidget):
    """悬浮 Q 版仙侠白泽：无边框、透明、置顶、可拖拽、单击开面板、右键菜单。"""

    def __init__(self, controller, base_size=210):
        super().__init__()
        self.controller = controller
        self.setWindowFlags(Qt.FramelessWindowHint | Qt.WindowStaysOnTopHint | Qt.Tool)
        self.setAttribute(Qt.WA_TranslucentBackground, True)
        self.setMouseTracking(True)

        self._base_size = base_size
        self.setFixedSize(int(base_size * 1.08), int(base_size * 1.24))

        # 加载白泽高清透明立绘
        self._pix_normal = QPixmap(_asset_path("baize.png"))
        self._pix_happy = QPixmap(_asset_path("baize_happy.png"))
        if self._pix_happy.isNull():
            self._pix_happy = self._pix_normal

        # 拖拽与交互状态
        self._drag = None
        self._press_pos = None
        self._is_dragging = False
        self._drag_tilt = 0.0
        self._last_drag_x = 0
        self._hover = False
        self._hover_glow = 0.0

        # 动画相位
        self._phase = 0.0           # 腾云漂浮与呼吸相位
        self._halo_angle = 0.0      # 背后玄光灵环旋转角度
        self._happy = 0.0           # 开心/微笑强度 [0..1]
        self._receive_glow = 0.0    # 收到文件时的仙光脉冲 [0..1]
        self._hop = 0.0             # 跳跃位移
        self._hop_vel = 0.0         # 跳跃速度

        # 眨眼状态机
        self._blink_timer = random.randint(75, 160)
        self._blink_frames = 0      # >0 时闭眼

        # 仙语气泡
        self._bubble_text = ""
        self._bubble_alpha = 0.0
        self._bubble_hold = 0

        # 灵气粒子池
        self._motes = []
        for _ in range(9):
            self._spawn_ambient_mote(random_life=True)

        self._timer = QTimer(self)
        self._timer.timeout.connect(self._animate)
        self._timer.start(33)       # ~30fps

    # ---------- 尺寸调节 ----------
    def set_pet_scale(self, base_size):
        old_center = self.frameGeometry().center()
        self._base_size = base_size
        self.setFixedSize(int(base_size * 1.08), int(base_size * 1.24))
        new_rect = self.frameGeometry()
        new_rect.moveCenter(old_center)
        self.move(new_rect.topLeft())
        self.update()

    # ---------- 粒子 ----------
    def _spawn_ambient_mote(self, random_life=False):
        w, h = self.width(), self.height()
        cx, cy = w * 0.50, h * 0.62
        angle = random.uniform(0, math.tau)
        rx = random.uniform(w * 0.18, w * 0.42)
        ry = random.uniform(h * 0.12, h * 0.30)
        x = cx + math.cos(angle) * rx
        y = cy + math.sin(angle) * ry
        vx = random.uniform(-0.22, 0.22)
        vy = random.uniform(-0.55, -0.20)
        size = random.uniform(2.2, 4.4)
        max_life = random.uniform(55.0, 110.0)
        m = _SpiritMote(x, y, vx, vy, size, max_life,
                        is_gold=(random.random() < 0.55),
                        star=(random.random() < 0.45))
        if random_life:
            m.life = random.uniform(0.0, max_life)
        self._motes.append(m)

    def _spawn_burst(self, count=14, gold_bias=0.65):
        w, h = self.width(), self.height()
        cx, cy = w * 0.52, h * 0.54
        for _ in range(count):
            ang = random.uniform(0, math.tau)
            spd = random.uniform(1.1, 2.8)
            self._motes.append(_SpiritMote(
                cx + random.uniform(-14, 14),
                cy + random.uniform(-14, 14),
                math.cos(ang) * spd,
                math.sin(ang) * spd - 0.6,
                random.uniform(3.0, 5.5),
                random.uniform(26.0, 46.0),
                is_gold=(random.random() < gold_bias),
                star=True,
            ))

    # ---------- 动画更新 ----------
    def _animate(self):
        self._phase += 0.085
        self._halo_angle = (self._halo_angle + (1.6 if self._receive_glow > 0.1 else 0.45)) % 360.0

        # 悬停柔和光晕过渡
        target_hover = 1.0 if self._hover else 0.0
        self._hover_glow += (target_hover - self._hover_glow) * 0.14

        # 拖拽倾角回弹
        if not self._is_dragging:
            self._drag_tilt *= 0.82

        # 跳跃物理
        if self._hop > 0.0 or self._hop_vel != 0.0:
            self._hop += self._hop_vel
            self._hop_vel -= 0.72
            if self._hop <= 0.0:
                self._hop = 0.0
                self._hop_vel = 0.0

        # 开心与收件灵光衰减
        if self._happy > 0.0:
            self._happy = max(0.0, self._happy - 0.018)
        if self._receive_glow > 0.0:
            self._receive_glow = max(0.0, self._receive_glow - 0.014)

        # 自然眨眼
        if self._blink_frames > 0:
            self._blink_frames -= 1
        else:
            self._blink_timer -= 1
            if self._blink_timer <= 0:
                self._blink_frames = 4  # ~130ms
                self._blink_timer = random.randint(85, 180)

        # 气泡淡入淡出
        if self._bubble_hold > 0:
            self._bubble_hold -= 1
            self._bubble_alpha = min(1.0, self._bubble_alpha + 0.18)
        elif self._bubble_alpha > 0.0:
            self._bubble_alpha = max(0.0, self._bubble_alpha - 0.06)

        # 更新灵气粒子
        alive = []
        for m in self._motes:
            m.life += 1.0
            if m.life < m.max_life:
                m.x += m.vx + math.sin(self._phase + m.y * 0.04) * 0.12
                m.y += m.vy
                alive.append(m)
        self._motes = alive
        while len(self._motes) < 9:
            self._spawn_ambient_mote()

        self.update()

    # ---------- 主动触发反馈 ----------
    def say(self, text, hold_frames=65):
        self._bubble_text = text
        self._bubble_hold = hold_frames
        self._bubble_alpha = max(self._bubble_alpha, 0.25)

    def _poke(self, quote=None):
        self._happy = 1.0
        self._hop_vel = 5.2
        self._spawn_burst(10, gold_bias=0.6)
        if quote:
            self.say(quote, hold_frames=68)

    def pet_happy(self):
        self._happy = 1.0
        self._hop_vel = 6.0
        self._spawn_burst(16, gold_bias=0.7)
        self.say(random.choice(BAIZE_QUOTES_PET), hold_frames=75)

    def on_file_received(self, filename=""):
        self._happy = 1.0
        self._receive_glow = 1.0
        self._hop_vel = 6.8
        self._spawn_burst(20, gold_bias=0.75)
        if filename:
            short = filename if len(filename) <= 14 else filename[:12] + "…"
            self.say(f"灵简送达：{short}", hold_frames=95)
        else:
            self.say("收到新的灵简啦✨", hold_frames=85)

    # ---------- 鼠标交互 ----------
    def mousePressEvent(self, e):
        if e.button() == Qt.LeftButton:
            gp = e.globalPosition().toPoint()
            self._drag = gp - self.frameGeometry().topLeft()
            self._press_pos = gp
            self._last_drag_x = gp.x()
            self._is_dragging = False

    def mouseMoveEvent(self, e):
        if self._drag is not None and (e.buttons() & Qt.LeftButton):
            gp = e.globalPosition().toPoint()
            if not self._is_dragging and self._press_pos is not None:
                if (gp - self._press_pos).manhattanLength() >= 6:
                    self._is_dragging = True
                    if random.random() < 0.45:
                        self.say(random.choice(BAIZE_QUOTES_DRAG), hold_frames=45)
            dx = gp.x() - self._last_drag_x
            self._last_drag_x = gp.x()
            self._drag_tilt = max(-10.0, min(10.0, self._drag_tilt * 0.7 + dx * 0.45))
            self.move(gp - self._drag)

    def mouseReleaseEvent(self, e):
        if e.button() == Qt.LeftButton and self._press_pos is not None:
            delta = e.globalPosition().toPoint() - self._press_pos
            if delta.manhattanLength() < 6:      # 未拖动 → 单击开关控制面板
                self._poke(random.choice(BAIZE_QUOTES_POKE))
                self.controller.toggle_panel()
        self._drag = None
        self._press_pos = None
        self._is_dragging = False

    def mouseDoubleClickEvent(self, e):
        if e.button() == Qt.LeftButton:
            self.pet_happy()

    def contextMenuEvent(self, e):
        self.controller.show_menu(e.globalPos())

    def enterEvent(self, e):
        self._hover = True
        super().enterEvent(e)

    def leaveEvent(self, e):
        self._hover = False
        super().leaveEvent(e)

    # ---------- 绘制 ----------
    def _draw_four_point_star(self, p, cx, cy, r, color):
        p.save()
        p.setPen(Qt.NoPen)
        p.setBrush(color)
        path = QPainterPath()
        inner = r * 0.28
        path.moveTo(cx, cy - r)
        path.quadTo(cx + inner * 0.6, cy - inner * 0.6, cx + r, cy)
        path.quadTo(cx + inner * 0.6, cy + inner * 0.6, cx, cy + r)
        path.quadTo(cx - inner * 0.6, cy + inner * 0.6, cx - r, cy)
        path.quadTo(cx - inner * 0.6, cy - inner * 0.6, cx, cy - r)
        p.drawPath(path)
        p.restore()

    def paintEvent(self, e):
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing, True)
        p.setRenderHint(QPainter.SmoothPixmapTransform, True)

        w, h = float(self.width()), float(self.height())
        # 预留顶部空间给仙语气泡（跳跃时也不遮挡鹿角）
        top_margin = h * 0.20
        sprite_area_h = h - top_margin - 8.0
        sprite_area_w = w - 12.0

        # 腾云漂浮与轻呼吸
        float_y = math.sin(self._phase) * 4.2 - self._hop - self._hover_glow * 2.5
        breath_sx = 1.0 + 0.014 * math.sin(self._phase * 1.15)
        breath_sy = 1.0 - 0.012 * math.sin(self._phase * 1.15)
        if self._hop > 0.5:
            breath_sy += 0.025
            breath_sx -= 0.015

        cx = w * 0.50
        cy = top_margin + sprite_area_h * 0.52 + float_y

        # 1. 底部祥云柔和投影（随漂浮高度动态缩放透明度）
        shadow_scale = max(0.75, 1.0 - (self._hop + max(0.0, -float_y)) * 0.012)
        shadow_w = w * 0.48 * shadow_scale
        shadow_h = 10.0 * shadow_scale
        shadow_grad = QRadialGradient(cx, h - 9.0, shadow_w * 0.55)
        shadow_grad.setColorAt(0.0, QColor(12, 26, 36, int(52 * shadow_scale)))
        shadow_grad.setColorAt(0.6, QColor(32, 76, 86, int(22 * shadow_scale)))
        shadow_grad.setColorAt(1.0, QColor(0, 0, 0, 0))
        p.setPen(Qt.NoPen)
        p.setBrush(shadow_grad)
        p.drawEllipse(QRectF(cx - shadow_w * 0.5, h - 14.0, shadow_w, shadow_h))

        # 2. 背后玄光灵环（平时极淡，悬停/开心/收到灵简时流光璀璨）
        aura_strength = min(1.0, 0.22 + self._hover_glow * 0.35 + self._happy * 0.30 + self._receive_glow * 0.75)
        aura_r = min(sprite_area_w, sprite_area_h) * (0.42 + 0.04 * self._receive_glow)
        aura_grad = QRadialGradient(cx, cy - 4.0, aura_r)
        aura_grad.setColorAt(0.0, QColor(120, 232, 220, int(46 * aura_strength)))
        aura_grad.setColorAt(0.55, QColor(232, 198, 120, int(28 * aura_strength)))
        aura_grad.setColorAt(1.0, QColor(120, 232, 220, 0))
        p.setBrush(aura_grad)
        p.drawEllipse(QPointF(cx, cy - 4.0), aura_r, aura_r)

        if aura_strength > 0.32:
            p.save()
            p.translate(cx, cy - 4.0)
            p.rotate(self._halo_angle)
            ring_r = aura_r * 0.86
            ring_pen = QPen(QColor(232, 198, 120, int(95 * aura_strength)), 1.2, Qt.DashLine)
            p.setPen(ring_pen)
            p.setBrush(Qt.NoBrush)
            p.drawEllipse(QPointF(0, 0), ring_r, ring_r)
            # 灵环上的四个流光小点
            p.setPen(Qt.NoPen)
            p.setBrush(QColor(138, 236, 226, int(170 * aura_strength)))
            for deg in (0, 90, 180, 270):
                rad = math.radians(deg)
                p.drawEllipse(QPointF(math.cos(rad) * ring_r, math.sin(rad) * ring_r), 2.1, 2.1)
            p.restore()

        # 3. 绘制白泽高清透明立绘（根据眨眼/开心状态无缝切换睁眼与眯眼笑）
        pix = self._pix_happy if (self._happy > 0.28 or self._blink_frames > 0) else self._pix_normal
        if not pix.isNull():
            pw, ph = float(pix.width()), float(pix.height())
            fit = min(sprite_area_w / pw, sprite_area_h / ph)
            dw, dh = pw * fit, ph * fit

            p.save()
            p.translate(cx, cy)
            if abs(self._drag_tilt) > 0.05:
                p.rotate(self._drag_tilt)
            p.scale(breath_sx, breath_sy)

            target_rect = QRectF(-dw * 0.5, -dh * 0.5, dw, dh)
            p.drawPixmap(target_rect, pix, QRectF(0, 0, pw, ph))

            # 额间金色灵印柔光（坐标归一化 0.544, 0.262）
            mark_glow = 0.28 + 0.16 * math.sin(self._phase * 1.6) + self._happy * 0.35 + self._receive_glow * 0.6
            mx = -dw * 0.5 + dw * 0.544
            my = -dh * 0.5 + dh * 0.262
            mg = QRadialGradient(mx, my, dw * 0.09)
            mg.setColorAt(0.0, QColor(255, 236, 165, int(155 * min(1.0, mark_glow))))
            mg.setColorAt(1.0, QColor(255, 220, 120, 0))
            p.setPen(Qt.NoPen)
            p.setBrush(mg)
            p.drawEllipse(QPointF(mx, my), dw * 0.09, dw * 0.09)

            # 悬浮灵简金光（收到文件时大放光芒，坐标归一化 0.879, 0.483）
            scroll_glow = 0.20 + 0.12 * math.sin(self._phase * 1.3 + 1.0) + self._receive_glow * 0.9
            sx = -dw * 0.5 + dw * 0.879
            sy = -dh * 0.5 + dh * 0.483
            sg = QRadialGradient(sx, sy, dw * 0.14)
            sg.setColorAt(0.0, QColor(255, 230, 145, int(150 * min(1.0, scroll_glow))))
            sg.setColorAt(0.55, QColor(126, 232, 220, int(70 * min(1.0, scroll_glow))))
            sg.setColorAt(1.0, QColor(255, 220, 120, 0))
            p.setBrush(sg)
            p.drawEllipse(QPointF(sx, sy), dw * 0.14, dw * 0.14)

            p.restore()

        # 4. 前景灵气粒子与星芒
        for m in self._motes:
            t = m.life / m.max_life
            alpha = math.sin(math.pi * t)
            a_int = int(max(0, min(230, alpha * 220)))
            color = QColor(255, 230, 152, a_int) if m.is_gold else QColor(142, 238, 228, a_int)
            if m.star:
                self._draw_four_point_star(p, m.x, m.y, m.size, color)
            else:
                p.setPen(Qt.NoPen)
                p.setBrush(color)
                p.drawEllipse(QPointF(m.x, m.y), m.size * 0.45, m.size * 0.45)

        # 5. 轻盈仙语气泡（墨玉半透明胶囊 + 鎏金细边）
        if self._bubble_alpha > 0.02 and self._bubble_text:
            p.save()
            font = QFont("Microsoft YaHei UI", 9)
            font.setWeight(QFont.Medium)
            p.setFont(font)
            fm = p.fontMetrics()
            text_w = fm.horizontalAdvance(self._bubble_text)
            text_h = fm.height()
            pad_x, pad_y = 11, 5
            bw = min(w - 10.0, text_w + pad_x * 2)
            bh = text_h + pad_y * 2
            bx = max(5.0, min(w - bw - 5.0, cx - bw * 0.5))
            by = max(3.0, top_margin - bh - 2.0 - (1.0 - self._bubble_alpha) * 6.0)

            a = self._bubble_alpha
            p.setBrush(QColor(20, 31, 41, int(222 * a)))
            p.setPen(QPen(QColor(232, 198, 120, int(195 * a)), 1.1))
            p.drawRoundedRect(QRectF(bx, by, bw, bh), bh * 0.48, bh * 0.48)

            p.setPen(QColor(242, 246, 248, int(248 * a)))
            p.drawText(QRectF(bx + pad_x * 0.5, by, bw - pad_x, bh),
                       Qt.AlignCenter, self._bubble_text)
            p.restore()

        p.end()


# ============================================================
# 墨玉仙侠风控制面板
# ============================================================

class PanelWindow(QWidget):
    def __init__(self, controller):
        super().__init__()
        self.controller = controller
        self.setWindowFlags(Qt.FramelessWindowHint | Qt.Tool)
        self.setAttribute(Qt.WA_TranslucentBackground, True)
        self.setFixedSize(412, 575)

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
            #card {{
                background-color: {C_BG};
                border: 1px solid {C_BORDER};
                border-radius: 16px;
            }}
        """)
        outer.addWidget(card)

        v = QVBoxLayout(card)
        v.setContentsMargins(18, 16, 18, 16)
        v.setSpacing(12)

        # 标题栏（白泽小头像 + 名称 + 状态指示）
        head = QHBoxLayout()
        head.setSpacing(8)
        avatar = QLabel()
        av_pix = QPixmap(_asset_path("baize_icon.png"))
        if not av_pix.isNull():
            avatar.setPixmap(av_pix.scaled(28, 28, Qt.KeepAspectRatio, Qt.SmoothTransformation))
        avatar.setFixedSize(28, 28)

        dot = QLabel("●")
        dot.setStyleSheet(f"color:{C_GREEN}; font-size:12px;")
        self._dot = dot
        title = QLabel(APP_TITLE)
        title.setStyleSheet(f"color:{C_TEXT}; font-size:14px; font-weight:600;")
        self._status = QLabel("启动中…")
        self._status.setStyleSheet(f"color:{C_MUTED}; font-size:12px;")
        head.addWidget(avatar)
        head.addWidget(title)
        head.addStretch(1)
        head.addWidget(dot)
        head.addWidget(self._status)
        v.addLayout(head)

        # 服务控制
        btn_row = QHBoxLayout()
        self._btn_start = self._btn("启动服务", "#2A7F6E", self.controller.start_service)
        self._btn_stop = self._btn("停止服务", "#A84A4A", self.controller.stop_service)
        btn_row.addWidget(self._btn_start)
        btn_row.addWidget(self._btn_stop)
        v.addLayout(btn_row)

        # 地址卡片（可复制）
        addr_frame = QFrame()
        addr_frame.setStyleSheet(f"""
            QFrame {{
                background: {C_CARD};
                border: 1px solid #263B48;
                border-radius: 10px;
            }}
        """)
        af = QVBoxLayout(addr_frame)
        af.setContentsMargins(12, 10, 12, 10)
        af.setSpacing(4)
        lbl_addr = QLabel("手机连接地址（点击复制）")
        lbl_addr.setStyleSheet(f"color:{C_MUTED}; font-size:11px; border:none; background:transparent;")
        af.addWidget(lbl_addr)
        self._addr = QLabel("—")
        self._addr.setStyleSheet(
            f"color:{C_GOLD}; font-size:13px; font-weight:600; border:none; background:transparent;")
        self._addr.setCursor(Qt.PointingHandCursor)
        self._addr.mousePressEvent = self._copy_addr
        af.addWidget(self._addr)
        tip = QLabel("手机和电脑要在同一个 Wi-Fi / 热点下")
        tip.setStyleSheet(f"color:{C_MUTED}; font-size:11px; border:none; background:transparent;")
        af.addWidget(tip)
        v.addWidget(addr_frame)

        # 统计
        self._stats = QLabel("")
        self._stats.setStyleSheet(f"color:{C_MUTED}; font-size:11px;")
        self._stats.setWordWrap(True)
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
            QTableWidget {{
                background: {C_CARD};
                color: {C_TEXT};
                border: 1px solid #263B48;
                border-radius: 10px;
                gridline-color: {C_CARD2};
            }}
            QHeaderView::section {{
                background: {C_CARD2};
                color: {C_ACCENT};
                border: none;
                padding: 6px;
                font-size: 11px;
                font-weight: 600;
            }}
            QTableWidget::item {{
                padding: 5px;
                font-size: 12px;
                border-bottom: 1px solid {C_CARD2};
            }}
        """)
        hist.addWidget(self._table)
        v.addLayout(hist, 1)

        # 底部
        foot = QHBoxLayout()
        btn_open = self._btn("打开目录", C_CARD2, self.controller.open_root)
        self._auto = QCheckBox("开机自启")
        self._auto.setStyleSheet(f"""
            QCheckBox {{ color:{C_MUTED}; font-size:12px; spacing:6px; }}
            QCheckBox::indicator {{ width:14px; height:14px; border-radius:4px;
                                    border:1px solid {C_BORDER}; background:{C_CARD}; }}
            QCheckBox::indicator:checked {{ background:{C_ACCENT}; border-color:{C_ACCENT}; }}
        """)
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
            QPushButton {{
                background: {color};
                color: {C_TEXT};
                border: 1px solid rgba(255,255,255,0.08);
                border-radius: 8px;
                padding: 8px 14px;
                font-size: 12px;
                font-weight: 600;
            }}
            QPushButton:hover {{ border: 1px solid {C_ACCENT}; }}
            QPushButton:pressed {{ background: {C_CARD}; }}
            QPushButton:disabled {{ background: {C_CARD}; color: #546572; border: none; }}
        """)
        b.clicked.connect(handler)
        return b

    # ---------- 动作 ----------
    def _copy_addr(self, e):
        txt = self._addr.text()
        if txt and txt != "—":
            QGuiApplication.clipboard().setText(txt)
            self._addr.setText(f"{txt}  ✓ 已复制")
            self.controller.pet.say("地址已复制，快去手机连吧~", hold_frames=65)
            QTimer.singleShot(1200, self.refresh)

    def set_status(self, running, addr, detail):
        self._dot.setStyleSheet(f"color:{C_GREEN if running else C_RED}; font-size:12px;")
        self._status.setText("运行中" if running else "已停止")
        self._status.setStyleSheet(f"color:{C_GREEN if running else C_RED}; font-size:12px;")
        self._addr.setText(addr or "—")
        self._btn_start.setEnabled(not running)
        self._btn_stop.setEnabled(running)

    def refresh(self):
        self.controller.refresh_panel(self)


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

        # 默认把白泽放在桌面右下角偏上一点的位置，不挡任务栏
        screen = QGuiApplication.primaryScreen().availableGeometry()
        self.pet.move(screen.right() - self.pet.width() - 36,
                      screen.bottom() - self.pet.height() - 36)

    # ---------- 服务 ----------
    def start_service(self):
        if self.server is not None:
            return
        args = self.args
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
        try:
            with bs._state_lock:
                items = list(bs._recent[-60:])
        except Exception:
            items = []
        if len(items) != self._last_len:
            if self._last_len != -1 and len(items) > self._last_len:
                newest = items[-1].get("name", "") if items else ""
                self.pet.on_file_received(newest)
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
        pet_pos = self.pet.frameGeometry()
        screen = QGuiApplication.primaryScreen().availableGeometry()
        x = pet_pos.right() + 12
        if x + self.panel.width() > screen.right():
            x = pet_pos.left() - self.panel.width() - 12
        y = pet_pos.top() - 20
        y = max(screen.top() + 4, min(y, screen.bottom() - self.panel.height() - 4))
        self.panel.move(x, y)

    # ---------- 托盘 ----------
    def _styled_menu(self):
        menu = QMenu()
        menu.setStyleSheet(f"""
            QMenu {{
                background: {C_MENU_BG};
                color: {C_TEXT};
                border: 1px solid {C_BORDER};
                border-radius: 8px;
                padding: 4px;
            }}
            QMenu::item {{
                padding: 6px 18px;
                border-radius: 5px;
                font-size: 12px;
            }}
            QMenu::item:selected {{
                background: {C_CARD2};
                color: {C_GOLD};
            }}
            QMenu::separator {{
                height: 1px;
                background: {C_BORDER};
                margin: 4px 8px;
            }}
        """)
        return menu

    def _make_tray_icon(self):
        icon_path = _asset_path("baize_icon.png") or _asset_path("baize.png")
        if icon_path:
            pm = QPixmap(icon_path)
            if not pm.isNull():
                return QIcon(pm.scaled(64, 64, Qt.KeepAspectRatio, Qt.SmoothTransformation))
        # 兜底矢量图标
        pm = QPixmap(64, 64)
        pm.fill(Qt.transparent)
        p = QPainter(pm)
        p.setRenderHint(QPainter.Antialiasing)
        p.setBrush(QColor("#F4F8FA"))
        p.setPen(QPen(QColor(C_ACCENT), 2))
        p.drawEllipse(6, 6, 52, 52)
        p.setBrush(QColor("#2F5A96"))
        p.setPen(Qt.NoPen)
        p.drawEllipse(18, 26, 9, 11)
        p.drawEllipse(37, 26, 9, 11)
        p.end()
        return QIcon(pm)

    def _ensure_tray(self):
        if not hasattr(self, "_tray") or self._tray is None:
            icon = self._make_tray_icon()
            self._tray = QSystemTrayIcon(icon)
            self._tray.setToolTip(APP_TITLE)
            menu = self._styled_menu()
            a_show = QAction("显示/隐藏面板", menu)
            a_show.triggered.connect(self.toggle_panel)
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
        menu = self._styled_menu()
        a_pet = QAction("✨ 摸摸白泽", menu)
        a_pet.triggered.connect(self.pet.pet_happy)
        a_show = QAction("📜 显示/隐藏面板", menu)
        a_show.triggered.connect(self.toggle_panel)
        a_root = QAction("📂 打开保存目录", menu)
        a_root.triggered.connect(self.open_root)

        size_menu = self._styled_menu()
        size_menu.setTitle("📏 桌宠大小")
        for label, sz in (("小巧", 165), ("标准", 210), ("大气", 260)):
            act = QAction(f"{'✓ ' if self.pet._base_size == sz else '   '}{label}", size_menu)
            act.triggered.connect(lambda checked=False, s=sz: self.pet.set_pet_scale(s))
            size_menu.addAction(act)

        a_quit = QAction("退出", menu)
        a_quit.triggered.connect(self.quit)

        menu.addAction(a_pet)
        menu.addAction(a_show)
        menu.addAction(a_root)
        menu.addMenu(size_menu)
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
        QTimer.singleShot(250, lambda: self.pet.say("白泽前来护驾~", hold_frames=65))
        if not getattr(self.args, "minimized", False):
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
    parser = argparse.ArgumentParser(description="Phone Bridge 电脑端 · 白泽桌宠")
    parser.add_argument("--port", type=int, default=8765, help="监听端口，默认 8765")
    parser.add_argument("--name", default=socket.gethostname(), help="电脑显示名")
    parser.add_argument("--root", default=None, help="保存根目录")
    parser.add_argument("--no-discovery", action="store_true", help="关闭 UDP 自动发现")
    parser.add_argument("--rules", default=None, help="落盘规则文件")
    parser.add_argument("--minimized", action="store_true", help="启动后不自动弹面板")
    args = parser.parse_args()

    QGuiApplication.setHighDpiScaleFactorRoundingPolicy(
        Qt.HighDpiScaleFactorRoundingPolicy.PassThrough)

    controller = BridgeController(args)
    controller.run()


if __name__ == "__main__":
    main()
