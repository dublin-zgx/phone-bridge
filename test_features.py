#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Phone Bridge 新增能力端到端测试（独立临时目录，不碰真实文件）。

覆盖：
  1) 传输历史持久化 + SHA-256 去重标记（含服务重启后仍在）
  2) 设备白名单（IP / PIN 拒绝与放行）
  3) rules.json 规则引擎的 when 条件 + action 动作（解压、通知、复制、命令总开关）
  4) 续传会话队列持久化（断电/重启后按 uploadId + offset 续传）

用法：python test_features.py
"""

import hashlib
import io
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.path.join(HERE, "server", "bridge_server.py")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Client:
    def __init__(self, base):
        self.base = base
        self.ctx = ssl._create_unverified_context()

    def _open(self, req, timeout):
        return urllib.request.urlopen(req, timeout=timeout, context=self.ctx)

    def get(self, endpoint, **q):
        url = self.base + endpoint
        if q:
            url += "?" + urllib.parse.urlencode(q)
        try:
            with self._open(url, 10) as r:
                return r.status, r.read(), dict(r.headers)
        except urllib.error.HTTPError as e:
            return e.code, e.read(), dict(e.headers)

    def post(self, path, data=b"", headers=None):
        h = {"Content-Type": "application/octet-stream"}
        h.update(headers or {})
        req = urllib.request.Request(self.base + path, data=data, headers=h, method="POST")
        try:
            with self._open(req, 30) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()


def meta(name, **extra):
    m = {"name": name}
    m.update(extra)
    return {"X-Pb-Meta": urllib.parse.quote(json.dumps(m, ensure_ascii=False))}


class Checker:
    def __init__(self):
        self.passed = 0
        self.failed = 0

    def ok(self, cond, label, detail=""):
        if cond:
            self.passed += 1
            print(f"  [PASS] {label}")
        else:
            self.failed += 1
            print(f"  [FAIL] {label}  {detail}")


def start(port, root, env):
    return subprocess.Popen(
        [sys.executable, SERVER, "--port", str(port), "--root", root, "--name", "FEAT-PC"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env,
    )


def wait_ready(c, timeout=20):
    end = time.time() + timeout
    while time.time() < end:
        try:
            c.get("/api/ping", proto="phone-bridge")
            return True
        except Exception:
            time.sleep(0.2)
    return False


def restart(proc, port, root, env, c):
    proc.terminate()
    proc.wait(timeout=5)
    proc = start(port, root, env)
    assert wait_ready(c), "重启后服务没起来"
    return proc


def main():
    port = free_port()
    root = tempfile.mkdtemp(prefix="pb_feat_")
    env = dict(os.environ)
    env["PYTHONIOENCODING"] = "utf-8"
    proc = start(port, root, env)
    base = f"https://127.0.0.1:{port}"
    c = Client(base)
    ck = Checker()
    pb = os.path.join(root, ".pb")
    try:
        assert wait_ready(c), "服务没起来"

        print("\n== 1) 传输历史持久化 + 去重 ==")
        code, body = c.post("/api/upload", b"hello-bridge", meta("首.txt"))
        saved = json.loads(body)["saved"]
        ck.ok(saved.get("sha256") == hashlib.sha256(b"hello-bridge").hexdigest(),
              "记录带正确 SHA-256")
        ck.ok(saved.get("duplicate") is False, "首次上传不标记重复")
        code, body = c.post("/api/upload", b"hello-bridge", meta("再.txt"))
        saved2 = json.loads(body)["saved"]
        ck.ok(saved2.get("duplicate") is True, "同内容重复上传标记 duplicate")
        ck.ok(os.path.exists(os.path.join(pb, "history.json")), "history.json 已落盘")
        ck.ok(os.path.exists(os.path.join(pb, "settings.json")), "settings.json 默认生成")
        code, body, _ = c.get("/api/recent")
        n_before = len(json.loads(body)["items"])
        ck.ok(n_before == 2, "recent 返回 2 条", n_before)
        code, body, _ = c.get("/api/queue")
        q = json.loads(body)
        ck.ok(q.get("ok") and q.get("history") == 2, "/api/queue 报告历史条数", q)

        print("\n== 2) 重启后历史仍在 ==")
        proc = restart(proc, port, root, env, c)
        code, body, _ = c.get("/api/recent")
        items = json.loads(body)["items"]
        ck.ok(len(items) == 2 and items[0].get("sha256"), "重启后历史完整保留", len(items))

        print("\n== 3) 设备白名单 ==")
        settings = {
            "whitelist": {"enabled": True, "allowIPs": [], "allowNames": [], "pin": ""},
            "allowCommands": False,
        }
        open(os.path.join(pb, "settings.json"), "w", encoding="utf-8").write(
            json.dumps(settings, ensure_ascii=False))
        proc = restart(proc, port, root, env, c)
        code, body = c.post("/api/upload", b"blocked", meta("拦.txt"))
        ck.ok(code == 403, "白名单开启且列表为空 → 拒绝上传", code)
        settings["whitelist"]["allowIPs"] = ["127.0.0.1"]
        open(os.path.join(pb, "settings.json"), "w", encoding="utf-8").write(
            json.dumps(settings, ensure_ascii=False))
        proc = restart(proc, port, root, env, c)
        code, body = c.post("/api/upload", b"allowed", meta("放.txt"))
        ck.ok(code == 200, "IP 加入白名单 → 放行", code)
        settings["whitelist"]["pin"] = "4321"
        open(os.path.join(pb, "settings.json"), "w", encoding="utf-8").write(
            json.dumps(settings, ensure_ascii=False))
        proc = restart(proc, port, root, env, c)
        code, body = c.post("/api/upload", b"pinless", meta("无PIN.txt"))
        ck.ok(code == 403, "设置 PIN 后无 PIN → 拒绝", code)
        h = meta("有PIN.txt")
        h["X-Pb-Pin"] = "4321"
        code, body = c.post("/api/upload", b"withpin", h)
        ck.ok(code == 200, "带正确 PIN → 放行", code)
        # 关掉白名单，后续测试不受影响
        settings["whitelist"]["enabled"] = False
        open(os.path.join(pb, "settings.json"), "w", encoding="utf-8").write(
            json.dumps(settings, ensure_ascii=False))
        proc = restart(proc, port, root, env, c)

        print("\n== 4) 规则引擎：when 条件 + action 动作 ==")
        rules = {"rules": [
            {"name": "大文本", "match": [".txt"], "dir": "大文件",
             "when": {"minSize": 5}, "action": [{"type": "notify", "message": "收到 {name}"},
                                                {"type": "copy", "dir": "备份"}]},
            {"name": "兜底", "match": ["*"], "dir": "收件箱"},
        ]}
        open(os.path.join(root, "rules.json"), "w", encoding="utf-8").write(
            json.dumps(rules, ensure_ascii=False))
        proc = restart(proc, port, root, env, c)
        code, body = c.post("/api/upload", b"abcdefgh", meta("长.txt"))
        p1 = json.loads(body)["saved"]["path"]
        ck.ok(os.path.normpath(os.path.dirname(p1)) == os.path.join(root, "大文件"),
              "when.minSize 命中 → 落 大文件/", p1)
        ck.ok(os.path.exists(os.path.join(root, "备份", "长.txt")), "action.copy 生成副本")
        ck.ok(os.path.exists(os.path.join(pb, "notifications.json")), "action.notify 写入通知")
        code, body = c.post("/api/upload", b"xy", meta("短.txt"))
        p2 = json.loads(body)["saved"]["path"]
        ck.ok(os.path.normpath(os.path.dirname(p2)) == os.path.join(root, "收件箱"),
              "when 不满足 → 落到兜底规则", p2)

        rules["rules"].insert(0, {
            "name": "压缩包", "match": [".zip"], "dir": "文件/压缩包",
            "action": [{"type": "unzip"}],
        })
        open(os.path.join(root, "rules.json"), "w", encoding="utf-8").write(
            json.dumps(rules, ensure_ascii=False))
        proc = restart(proc, port, root, env, c)
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("内层/a.txt", "inside")
        code, body = c.post("/api/upload", buf.getvalue(), meta("包.zip"))
        p3 = json.loads(body)["saved"]["path"]
        ck.ok(os.path.exists(os.path.splitext(p3)[0] + "/内层/a.txt"),
              "action.unzip 自动解压（且路径安全）", p3)

        print("\n== 5) 续传会话队列持久化 ==")
        # init 一个分块上传，写两块后"断电"（不 complete），重启后用同一 uploadId 续传
        payload = json.dumps({"name": "续传.bin", "total": 12}).encode("utf-8")
        code, body = c.post("/api/upload/init", payload, {"Content-Type": "application/json"})
        info = json.loads(body)
        uid = info["uploadId"]
        c.post(f"/api/upload/chunk?uploadId={uid}&offset=0", b"AAAA")
        c.post(f"/api/upload/chunk?uploadId={uid}&offset=4", b"BBBB")
        ck.ok(os.path.exists(os.path.join(pb, "uploads.json")), "续传会话已落盘 uploads.json")
        code, body, _ = c.get("/api/queue")
        ck.ok(json.loads(body).get("pending", 0) >= 1, "/api/queue 报告待续传会话")

        proc = restart(proc, port, root, env, c)
        code, body, _ = c.get("/api/queue")
        ck.ok(json.loads(body).get("pending", 0) >= 1, "重启后队列仍在")
        code, body = c.post("/api/upload/init",
                            json.dumps({"name": "续传.bin", "total": 12, "uploadId": uid}).encode("utf-8"),
                            {"Content-Type": "application/json"})
        resumed = json.loads(body)
        ck.ok(resumed.get("resume") is True and resumed.get("received") == 8,
              "重启后按 uploadId 续传，received=8", resumed)
        c.post(f"/api/upload/chunk?uploadId={uid}&offset=8", b"CCCC")
        code, body = c.post("/api/upload/complete",
                            json.dumps({"uploadId": uid}).encode("utf-8"),
                            {"Content-Type": "application/json"})
        saved3 = json.loads(body).get("saved", {})
        final_path = saved3.get("path", "")
        ck.ok(os.path.exists(final_path) and open(final_path, "rb").read() == b"AAAABBBBCCCC",
              "续传完成，内容完整", final_path)

    finally:
        try:
            proc.terminate()
            proc.wait(timeout=5)
        except Exception:
            proc.kill()
        shutil.rmtree(root, ignore_errors=True)

    print("\n" + "=" * 50)
    print(f"结果：通过 {ck.passed} 项，失败 {ck.failed} 项")
    print("=" * 50)
    return 0 if ck.failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
