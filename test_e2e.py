#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Phone Bridge 端到端测试（服务端）。

用法：python test_e2e.py
它会自己起一个临时端口的服务、用临时保存目录，跑完自动清理，不碰你的真实文件。

覆盖：
  1) /api/ping        连通性（正确前缀 / 错误前缀）
  2) /api/config      配置与落盘规则
  3) 规则落盘          图片/文档/压缩包/音视频/其他，以及自定义 target、路径穿越
  4) 分块上传          大文件（>512KB） init→chunk→complete，SHA 一致
  5) 同名去重          a.jpg → a (1).jpg
  6) 目录浏览          fs/list 只允许根目录内；include_files=1 列文件
  7) 下载              /api/download 正常/越界
  8) 自定义规则        临时 rules.json 覆盖内置规则
"""

import hashlib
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

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.path.join(HERE, "server", "bridge_server.py")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Client:
    def __init__(self, base, insecure=False):
        self.base = base
        self._ctx = None
        if insecure:
            self._ctx = ssl._create_unverified_context()

    def _open(self, req, timeout):
        if self._ctx is not None:
            return urllib.request.urlopen(req, timeout=timeout, context=self._ctx)
        return urllib.request.urlopen(req, timeout=timeout)

    def get(self, endpoint, **q):
        url = self.base + endpoint
        if q:
            url += "?" + urllib.parse.urlencode(q)
        try:
            with self._open(url, 10) as r:
                return r.status, r.read(), dict(r.headers)
        except urllib.error.HTTPError as e:
            body = e.read()
            try:
                return e.code, body, dict(e.headers)
            except Exception:
                return e.code, body, {}

    def post(self, path, data=b"", headers=None):
        h = {"Content-Type": "application/octet-stream"}
        h.update(headers or {})
        req = urllib.request.Request(self.base + path, data=data, headers=h, method="POST")
        try:
            with self._open(req, 30) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()


def meta_header(name, target=None, total=None):
    m = {"name": name}
    if target is not None:
        m["target"] = target
    if total is not None:
        m["total"] = total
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


def main():
    port = free_port()
    root = tempfile.mkdtemp(prefix="pb_e2e_")
    # 放一份规则文件到保存根目录（覆盖内置规则用，测试开头先不放，用内置默认）
    env = dict(os.environ)
    env["PYTHONIOENCODING"] = "utf-8"
    proc = subprocess.Popen(
        [sys.executable, SERVER, "--port", str(port), "--root", root, "--name", "E2E-PC"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env,
    )
    base = f"https://127.0.0.1:{port}"
    c = Client(base, insecure=True)
    ck = Checker()
    try:
        # 等端口就绪
        for _ in range(60):
            try:
                c.get("/api/ping", proto="phone-bridge")
                break
            except Exception:
                time.sleep(0.3)
        else:
            print("服务没起来")
            return 1

        print("\n== 1) 连通性 /api/ping ==")
        code, body, _ = c.get("/api/ping", proto="phone-bridge")
        j = json.loads(body)
        ck.ok(j.get("isPhoneBridge") is True, "正确前缀 isPhoneBridge=true")
        ck.ok(j.get("name") == "E2E-PC", "返回电脑名 E2E-PC")
        ck.ok(j.get("protocol") == 5, "协议版本 v5", j.get("protocol"))
        ck.ok(isinstance(j.get("allAddresses"), list), "带 allAddresses")
        code, body, _ = c.get("/api/ping", proto="other")
        j2 = json.loads(body)
        ck.ok(j2.get("isPhoneBridge") is False, "错误前缀 isPhoneBridge=false")

        ck.ok(j.get("https") is True, "ping 报告使用 HTTPS")
        fp = j.get("certFingerprint") or ""
        ck.ok(isinstance(fp, str) and len(fp) == 64, "ping 返回 64 位证书指纹", fp[:12])

        print("\n== 2) 配置 /api/config ==")
        code, body, _ = c.get("/api/config")
        cfg = json.loads(body)
        rules = cfg.get("rules") or []
        ck.ok(cfg.get("root") == root, "root 等于临时根目录")
        ck.ok(len(rules) == 5, "规则 5 条", len(rules))
        ck.ok(any(r["name"] == "图片" and r["dir"] == "图片" for r in rules), "图片→图片")
        ck.ok(any(r["name"] == "文档" and r["dir"] == "文件/文档" for r in rules), "文档→文件/文档")

        print("\n== 3) 规则落盘 ==")
        cases = [
            ("图.jpg", "图片"), ("文档.pdf", "文件/文档"), ("包.zip", "文件/压缩包"),
            ("歌.mp3", "文件/音视频"), ("怪.xyz", "文件/其他"),
        ]
        for name, expect_rel in cases:
            code, body = c.post("/api/upload", b"data", meta_header(name))
            ok = json.loads(body)
            saved = ok.get("saved", {})
            path = saved.get("path", "")
            expect_dir = os.path.join(root, expect_rel.replace("/", os.sep))
            ck.ok(os.path.dirname(path) == os.path.normpath(expect_dir) and os.path.exists(path),
                  f"{name} → {expect_rel}", path)
            ck.ok(saved.get("dir") == expect_rel, f"{name} 的 dir 记录为 {expect_rel}", saved.get("dir"))

        # 自定义 target（另存到指定处）
        code, body = c.post("/api/upload", b"x", meta_header("指定.txt", target="归档/2026"))
        p = json.loads(body)["saved"]["path"]
        ck.ok(os.path.normpath(os.path.dirname(p)) == os.path.normpath(os.path.join(root, "归档", "2026")),
              "target=归档/2026 生效", p)

        # 路径穿越被压掉
        code, body = c.post("/api/upload", b"x", meta_header("evil.txt", target="../../../../evil"))
        p = json.loads(body)["saved"]["path"]
        ck.ok(os.path.normpath(p).startswith(os.path.normpath(root)), "路径穿越被限制在根目录内", p)

        print("\n== 4) 分块上传 ==")
        big = os.urandom(700 * 1024)  # 700KB > 512KB
        code, body = c.post("/api/upload/init",
                            data=json.dumps({"name": "大文件.bin", "total": len(big)}).encode(),
                            headers={"Content-Type": "application/json"})
        up = json.loads(body)
        ck.ok(up.get("ok") is True, "init 成功")
        uid = up["uploadId"]
        off = 0
        while off < len(big):
            chunk = big[off:off + 512 * 1024]
            code, body = c.post(f"/api/upload/chunk?uploadId={uid}&offset={off}", chunk)
            off += len(chunk)
        code, body = c.post("/api/upload/complete",
                            data=json.dumps({"uploadId": uid}).encode(),
                            headers={"Content-Type": "application/json"})
        saved = json.loads(body).get("saved", {})
        got = open(saved.get("path", ""), "rb").read() if os.path.exists(saved.get("path", "")) else b""
        ck.ok(saved.get("size") == len(big), "分块大小一致")
        ck.ok(hashlib.sha256(got).hexdigest() == hashlib.sha256(big).hexdigest(), "分块 SHA 一致")

        print("\n== 4b) 断点续传 ==")
        # 第 1 轮：init 后只传第一块就停
        resumable = os.urandom(900 * 1024)   # 900KB，需要 2 块
        code, body = c.post("/api/upload/init",
                            data=json.dumps({"name": "续传.bin", "total": len(resumable)}).encode(),
                            headers={"Content-Type": "application/json"})
        r1 = json.loads(body)
        ruid = r1["uploadId"]
        code, body = c.post(f"/api/upload/chunk?uploadId={ruid}&offset=0", resumable[:512 * 1024])
        # 第 2 轮：用同一个 uploadId 重新 init → 应返回 received = 已传字节数（可续传）
        code, body = c.post("/api/upload/init",
                            data=json.dumps({"name": "续传.bin", "total": len(resumable), "uploadId": ruid}).encode(),
                            headers={"Content-Type": "application/json"})
        r2 = json.loads(body)
        ck.ok(r2.get("resume") is True, "续传：resume=true", r2.get("resume"))
        ck.ok(r2.get("received") == 512 * 1024, "续传：received 等于已传字节数", r2.get("received"))
        # 只传剩余部分
        code, body = c.post(f"/api/upload/chunk?uploadId={ruid}&offset={512 * 1024}", resumable[512 * 1024:])
        code, body = c.post("/api/upload/complete", data=json.dumps({"uploadId": ruid}).encode(),
                            headers={"Content-Type": "application/json"})
        saved = json.loads(body).get("saved", {})
        got = open(saved.get("path", ""), "rb").read() if os.path.exists(saved.get("path", "")) else b""
        ck.ok(saved.get("size") == len(resumable), "续传：最终大小一致")
        ck.ok(hashlib.sha256(got).hexdigest() == hashlib.sha256(resumable).hexdigest(), "续传：SHA 一致")

        print("\n== 4c) 文件夹：清单(表) + 按表整理落盘 ==")
        plan_body = json.dumps({"folder": "我的相册", "files": [
            {"relPath": "2026/春节/a.jpg", "size": 5},
            {"relPath": "2026/春节/b.jpg", "size": 6},
            {"relPath": "说明.txt", "size": 3},
        ]}).encode()
        code, body = c.post("/api/folder/plan", plan_body, {"Content-Type": "application/json"})
        pl = json.loads(body)
        ck.ok(pl.get("ok") is True and pl.get("count") == 3, "文件夹清单被接受（3 个文件）", pl.get("count"))
        ck.ok(pl.get("totalBytes") == 14, "文件夹清单总字节 14", pl.get("totalBytes"))

        def up_folder2(rel, data):
            meta = json.dumps({"name": rel.split("/")[-1], "relPath": rel, "folder": "我的相册"}, ensure_ascii=False)
            code, body = c.post("/api/upload", data, {"X-Pb-Meta": urllib.parse.quote(meta)})
            return json.loads(body)
        j1 = up_folder2("2026/春节/a.jpg", b"AAAAA")
        j2 = up_folder2("2026/春节/b.jpg", b"BBBBBB")
        j3 = up_folder2("说明.txt", b"CCC")
        ck.ok(os.path.exists(os.path.join(root, "我的相册", "2026", "春节", "a.jpg")), "文件夹：a.jpg 落到 我的相册/2026/春节/")
        ck.ok(os.path.exists(os.path.join(root, "我的相册", "说明.txt")), "文件夹：说明.txt 落到 我的相册/")
        ck.ok(j3.get("saved", {}).get("dir", "").startswith("我的相册"), "文件夹：dir 记录含 我的相册", j3.get("saved", {}).get("dir"))

        print("\n== 5) 同名去重 ==")
        c.post("/api/upload", b"1", meta_header("重名.jpg"))
        code, body = c.post("/api/upload", b"2", meta_header("重名.jpg"))
        saved = json.loads(body)["saved"]
        ck.ok(saved["name"] == "重名 (1).jpg", "第二次重名变成 重名 (1).jpg", saved["name"])

        print("\n== 6) 目录浏览 /api/fs/list ==")
        code, body, _ = c.get("/api/fs/list", path=os.path.join(root, "文件"), include_files="1")
        ls = json.loads(body)
        ck.ok(ls.get("ok") is True, "列根目录内目录成功")
        names = [i["name"] for i in ls["items"]]
        ck.ok("文档" in names, "列出 文档 文件夹")
        code, body, _ = c.get("/api/fs/list", path="C:\\Windows")
        ck.ok(json.loads(body).get("ok") is False, "根目录外被拒")

        print("\n== 7) 下载 /api/download ==")
        target_file = os.path.join(root, "图片", "图.jpg")
        code, body, hdrs = c.get("/api/download", path=target_file)
        ck.ok(code == 200 and body == b"data", "下载内容一致")
        ck.ok(hdrs.get("X-Pb-Is-Image") == "1", "图片 X-Pb-Is-Image=1")
        target_txt = os.path.join(root, "归档", "2026", "指定.txt")
        code, body, hdrs = c.get("/api/download", path=target_txt)
        ck.ok(hdrs.get("X-Pb-Is-Image") == "0", "文本 X-Pb-Is-Image=0")
        code, body, _ = c.get("/api/download", path="C:\\Windows\\win.ini")
        ck.ok(json.loads(body).get("ok") is False, "根目录外下载被拒")

        print("\n== 8) 自定义 rules.json 覆盖 ==")
        custom = {"rules": [
            {"name": "只收图", "match": [".jpg"], "dir": "我的图"},
            {"name": "兜底", "match": ["*"], "dir": "收件箱"},
        ]}
        open(os.path.join(root, "rules.json"), "w", encoding="utf-8").write(json.dumps(custom, ensure_ascii=False))
        # 重启服务加载新规则
        proc.terminate()
        proc.wait(timeout=5)
        proc = subprocess.Popen(
            [sys.executable, SERVER, "--port", str(port), "--root", root, "--name", "E2E-PC"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env,
        )
        for _ in range(60):
            try:
                c.get("/api/ping", proto="phone-bridge")
                break
            except Exception:
                time.sleep(0.2)
        code, body = c.post("/api/upload", b"x", meta_header("自测.jpg"))
        p1 = json.loads(body)["saved"]["path"]
        code, body = c.post("/api/upload", b"x", meta_header("自测.pdf"))
        p2 = json.loads(body)["saved"]["path"]
        ck.ok(os.path.normpath(os.path.dirname(p1)) == os.path.join(root, "我的图"), "自定义：jpg→我的图", p1)
        ck.ok(os.path.normpath(os.path.dirname(p2)) == os.path.join(root, "收件箱"), "自定义：pdf→收件箱", p2)

        print("\n== 9) 首页（含网页上传表单） ==")
        code, body, hdrs = c.get("/")
        ck.ok(code == 200 and b"Phone Bridge" in body, "首页可打开")
        ck.ok("落盘规则".encode("utf-8") in body, "首页展示落盘规则")
        ck.ok(b'id="file"' in body and b'id="send"' in body, "首页有上传表单控件")
        ck.ok(b"/api/upload" in body, "首页表单指向 /api/upload")

        # 浏览器同款上传（X-Pb-Meta + application/octet-stream），确认网页上传真的能落盘
        code, body2 = c.post("/api/upload", b"web-upload", meta_header("网页上传.jpg"))
        saved = json.loads(body2).get("saved", {})
        ck.ok(saved.get("name") == "网页上传.jpg" and os.path.exists(saved.get("path", "")),
              "网页上传的字节按规则落盘", saved.get("path"))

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
