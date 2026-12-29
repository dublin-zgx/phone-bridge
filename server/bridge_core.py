#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Phone Bridge 电脑端核心扩展（零第三方依赖，标准库）。

统一管理四件以前散在内存里的事：
  1) 传输历史持久化      .pb/history.json   —— 服务重启后仍在，带 SHA-256 去重
  2) 设备白名单/安全配置  .pb/settings.json  —— 默认关闭，开启后按 IP / 设备名 / PIN 放行
  3) 规则引擎            rules.json 的 when 条件 + action 动作
  4) 传输队列/续传会话    .pb/uploads.json   —— 断电/重启后仍可按 uploadId + offset 续传

设计原则：任何一步失败都只记日志、不影响上传主流程；旧版规则格式完全兼容。
"""

import fnmatch
import hashlib
import json
import os
import shutil
import subprocess
import threading
import time
import zipfile
from pathlib import Path

PB_DIR = ".pb"
MAX_HISTORY = 500
MAX_NOTIFICATIONS = 100

DEFAULT_SETTINGS = {
    "whitelist": {
        "enabled": False,
        "allowIPs": [],      # 精确 IP 或 "192.168.1.*" 前缀通配
        "allowNames": [],    # 设备名（手机端可用 X-Pb-Device 传）
        "pin": "",           # 非空则上传需带 X-Pb-Pin 或 meta.pin
    },
    "allowCommands": False,  # action 里 command 类型的安全总开关
    "queue": {"maxAgeHours": 72},
}


def _read_json(path: Path, default):
    try:
        if path.exists():
            data = json.loads(path.read_text(encoding="utf-8"))
            return data
    except Exception as e:
        print(f"[核心] 读取 {path.name} 失败：{e}")
    return default


def _write_json(path: Path, data):
    """原子写：先写临时文件再替换，避免断电写坏 JSON。"""
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(path.suffix + ".tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(str(tmp), str(path))
        return True
    except Exception as e:
        print(f"[核心] 写入 {path.name} 失败：{e}")
        return False


def now_str():
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime())


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class BridgeStore:
    """所有持久化状态的唯一入口（线程安全）。"""

    def __init__(self, root: Path):
        self.root = Path(root)
        self.dir = self.root / PB_DIR
        self.dir.mkdir(parents=True, exist_ok=True)
        self.history_path = self.dir / "history.json"
        self.settings_path = self.dir / "settings.json"
        self.uploads_path = self.dir / "uploads.json"
        self.notify_path = self.dir / "notifications.json"
        self.lock = threading.RLock()

        hist = _read_json(self.history_path, [])
        self.history = hist if isinstance(hist, list) else []
        st = _read_json(self.settings_path, {})
        self.settings = _deep_merge(DEFAULT_SETTINGS, st if isinstance(st, dict) else {})
        up = _read_json(self.uploads_path, {})
        self.uploads = up if isinstance(up, dict) else {}
        nt = _read_json(self.notify_path, [])
        self.notifications = nt if isinstance(nt, list) else []
        self.failed_tasks = []
        if not self.settings_path.exists():
            _write_json(self.settings_path, self.settings)

    # ---------- 历史 ----------
    def add_history(self, record: dict):
        with self.lock:
            self.history.append(record)
            if len(self.history) > MAX_HISTORY:
                del self.history[: len(self.history) - MAX_HISTORY]
            _write_json(self.history_path, self.history)

    def recent(self, limit=50):
        with self.lock:
            return list(self.history[-limit:])

    def has_hash(self, digest: str) -> bool:
        if not digest:
            return False
        with self.lock:
            return any(h.get("sha256") == digest for h in self.history)

    def hash_record(self, digest: str):
        with self.lock:
            for h in reversed(self.history):
                if h.get("sha256") == digest:
                    return dict(h)
        return None

    # ---------- 白名单 ----------
    def whitelist(self) -> dict:
        with self.lock:
            return json.loads(json.dumps(self.settings.get("whitelist", {})))

    def _ip_allowed(self, ip: str, patterns) -> bool:
        if not patterns:
            return True
        return any(fnmatch.fnmatch(ip, str(p)) for p in patterns)

    def check_access(self, client_ip: str, device: str = "", pin: str = "") -> tuple:
        """返回 (是否放行, 拒绝原因)。默认关闭时永远放行。

        开启后：配了的每一项条件都必须命中；没配的项不约束。
        若一项允许条件都没配，安全默认拒绝所有（避免"开了白名单等于没开"）。
        """
        wl = self.whitelist()
        if not wl.get("enabled", False):
            return True, ""
        ips = wl.get("allowIPs") or []
        names = [str(x) for x in (wl.get("allowNames") or [])]
        required_pin = str(wl.get("pin") or "").strip()
        if not ips and not names and not required_pin:
            return False, "白名单已开启但未配置任何允许项"

        ok_ip = self._ip_allowed(client_ip, ips) if ips else True
        ok_name = (device in names) if names else True
        ok_pin = (pin == required_pin) if required_pin else True
        if ok_ip and ok_name and ok_pin:
            return True, ""
        reasons = []
        if not ok_ip:
            reasons.append(f"IP {client_ip} 不在白名单")
        if not ok_name:
            reasons.append("设备名不在白名单")
        if not ok_pin:
            reasons.append("PIN 不正确")
        return False, "；".join(reasons)

    # ---------- 续传会话队列 ----------
    def save_uploads(self, uploads: dict, tmp_dir: Path):
        """把内存里的续传会话序列化落盘（path 转成字符串）。"""
        out = {}
        try:
            for uid, info in (uploads or {}).items():
                out[str(uid)] = {
                    "name": info.get("name", ""),
                    "total": int(info.get("total", 0)),
                    "received": int(info.get("received", 0)),
                    "path": str(info.get("path", "")),
                    "meta": info.get("meta", {}),
                    "createdAt": info.get("createdAt", now_str()),
                    "retries": int(info.get("retries", 0)),
                }
        except Exception as e:
            print(f"[队列] 序列化续传会话失败：{e}")
            return
        with self.lock:
            self.uploads = out
            _write_json(self.uploads_path, out)

    def restore_uploads(self, tmp_dir: Path) -> dict:
        """重启后恢复续传会话：只保留 .part 还在的，用文件实际大小修正 received。"""
        restored = {}
        max_age = float(self.settings.get("queue", {}).get("maxAgeHours", 72))
        now = time.time()
        with self.lock:
            for uid, info in list(self.uploads.items()):
                try:
                    p = Path(info.get("path", ""))
                    if not p.exists() or not p.is_file():
                        continue
                    if now - p.stat().st_mtime > max_age * 3600:
                        try:
                            p.unlink()
                        except Exception:
                            pass
                        continue
                    d = dict(info)
                    d["path"] = p
                    d["received"] = max(int(d.get("received", 0)), p.stat().st_size)
                    restored[uid] = d
                except Exception:
                    continue
            self.uploads = {
                k: {"name": v.get("name", ""), "total": v.get("total", 0),
                    "received": v.get("received", 0), "path": str(v.get("path", "")),
                    "meta": v.get("meta", {}), "createdAt": v.get("createdAt", now_str()),
                    "retries": v.get("retries", 0)}
                for k, v in restored.items()
            }
        return restored

    def mark_failed(self, upload_id: str, reason: str):
        with self.lock:
            self.failed_tasks.append({"uploadId": upload_id, "reason": reason, "time": now_str()})
            if len(self.failed_tasks) > 100:
                del self.failed_tasks[:-100]

    def queue_status(self) -> dict:
        with self.lock:
            return {
                "ok": True,
                "pending": len(self.uploads),
                "items": [
                    {"uploadId": k, "name": v.get("name", ""),
                     "received": v.get("received", 0), "total": v.get("total", 0),
                     "createdAt": v.get("createdAt", "")}
                    for k, v in self.uploads.items()
                ],
                "failed": list(self.failed_tasks[-20:]),
                "history": len(self.history),
                "whitelist": self.settings.get("whitelist", {}).get("enabled", False),
            }

    # ---------- 通知 ----------
    def notify(self, message: str):
        with self.lock:
            self.notifications.append({"time": now_str(), "message": message})
            if len(self.notifications) > MAX_NOTIFICATIONS:
                del self.notifications[:-MAX_NOTIFICATIONS]
            _write_json(self.notify_path, self.notifications)
        print(f"[通知] {message}")

    def notifications_recent(self, limit=20):
        with self.lock:
            return list(self.notifications[-limit:])


def _deep_merge(base: dict, override: dict) -> dict:
    out = dict(base)
    for k, v in (override or {}).items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _deep_merge(out[k], v)
        else:
            out[k] = v
    return out


# ================= 规则引擎 =================

def clean_rules(rules) -> list:
    """清洗规则，保留 when / action 扩展字段；旧格式完全兼容。"""
    cleaned = []
    for r in (rules or []):
        if not isinstance(r, dict):
            continue
        name = str(r.get("name", "")).strip()
        d = str(r.get("dir", "")).strip()
        match = r.get("match") or []
        if not isinstance(match, list):
            match = []
        match = [str(x).strip().lower() for x in match if str(x).strip()]
        if not (name and d):
            continue
        item = {"name": name, "match": match, "dir": d}
        if isinstance(r.get("when"), dict):
            item["when"] = r["when"]
        if isinstance(r.get("action"), list):
            item["action"] = r["action"]
        cleaned.append(item)
    return cleaned


def _when_ok(when: dict, ctx: dict) -> bool:
    """条件判断：大小 / 文件名模式 / 来源 IP / 时间窗口。"""
    if not when:
        return True
    size = int(ctx.get("size", 0))
    if "minSize" in when and size < int(when["minSize"]):
        return False
    if "maxSize" in when and size > int(when["maxSize"]):
        return False
    name = str(ctx.get("name", ""))
    pat = str(when.get("namePattern", "")).strip()
    if pat and not fnmatch.fnmatch(name, pat):
        return False
    ip = str(ctx.get("clientIp", ""))
    ips = when.get("fromIPs") or []
    if ips and not any(fnmatch.fnmatch(ip, str(x)) for x in ips):
        return False
    hours = when.get("hours")
    if isinstance(hours, (list, tuple)) and len(hours) == 2:
        h = time.localtime().tm_hour
        if not (int(hours[0]) <= h < int(hours[1])):
            return False
    return True


def match_rule(rules: list, filename: str, ctx: dict = None):
    """返回命中的完整规则 dict（含 when/action）；都不匹配返回 None。"""
    ctx = ctx or {}
    ext = os.path.splitext(filename)[1].lower()
    star_rule = None
    for r in rules or []:
        match = r.get("match") or []
        if "*" in match and star_rule is None:
            star_rule = r
        if ext and ext in match and _when_ok(r.get("when", {}), ctx):
            return r
    if star_rule is not None and _when_ok(star_rule.get("when", {}), ctx):
        return star_rule
    return None


def rule_dir(rules: list, filename: str, ctx: dict = None) -> str:
    r = match_rule(rules, filename, ctx)
    return (r.get("dir") if r else None) or "文件"


def run_actions(rule: dict, path: Path, store: BridgeStore, root: Path, ctx: dict = None) -> list:
    """文件落盘后执行规则动作；任何异常只记日志，不影响上传结果。"""
    ctx = ctx or {}
    done = []
    store_ref = store
    for act in (rule or {}).get("action", []) or []:
        if not isinstance(act, dict):
            continue
        kind = str(act.get("type", "")).strip().lower()
        try:
            if kind == "notify":
                msg = str(act.get("message", "收到文件 {name}")).replace("{name}", path.name)
                store_ref.notify(msg)
                done.append("notify")
            elif kind == "unzip":
                if path.suffix.lower() == ".zip":
                    dest = path.with_suffix("")
                    dest.mkdir(parents=True, exist_ok=True)
                    with zipfile.ZipFile(path) as z:
                        for member in z.infolist():
                            target = (dest / member.filename).resolve()
                            if not str(target).startswith(str(dest.resolve())):
                                continue
                            if member.is_dir():
                                target.mkdir(parents=True, exist_ok=True)
                                continue
                            target.parent.mkdir(parents=True, exist_ok=True)
                            with z.open(member) as src, open(target, "wb") as out:
                                shutil.copyfileobj(src, out)
                    done.append("unzip")
            elif kind == "copy":
                rel = str(act.get("dir", "")).strip().replace("\\", "/")
                if rel and not rel.startswith("/") and ".." not in rel:
                    dest = (root / rel).resolve()
                    if str(dest).startswith(str(Path(root).resolve())):
                        dest.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(path, dest / path.name)
                        done.append("copy")
            elif kind == "command":
                if not store_ref.settings.get("allowCommands", False):
                    done.append("command:skipped(disabled)")
                    continue
                cmd = act.get("cmd") or []
                if isinstance(cmd, str):
                    import shlex
                    cmd = shlex.split(cmd)
                args = [str(x).replace("{file}", str(path)).replace("{name}", path.name)
                        for x in cmd]
                if args:
                    subprocess.run(args, timeout=30, check=False,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    done.append("command")
            else:
                done.append(f"unknown:{kind}")
        except Exception as e:
            print(f"[动作] {kind} 失败：{e}")
            done.append(f"{kind}:error")
    return done
