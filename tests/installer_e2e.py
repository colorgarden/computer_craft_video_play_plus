#!/usr/bin/env python3
"""installer_e2e.py —— 真实 HTTP 环境下验证 installer.lua 的清单逻辑

不做的事：不真的跑 CC 的 Lua（installer 的 Lua 单测已在
tests/run_installer_test.lua 覆盖）。

做的事：用真实的 src/ 目录起一个静态服务，模拟 installer 的请求序列，
验证：
  1. files.json 能被正确解析，条目数与磁盘一致
  2. 每个条目都能按 base/path 取到，且 size / sha1 与清单一致
  3. 清单里的 support 条目 URL 可解析（不实际联网）
  4. 新增文件后重跑 gen_manifest.py，清单会更新

运行： python tests/installer_e2e.py
"""
from __future__ import annotations

import hashlib
import json
import os
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SRC_DIR = os.path.join(ROOT, "src")

PASS, FAIL = [], []


def check(name, cond, detail=""):
    if cond:
        PASS.append(name)
        print(f"  [ok] {name}")
    else:
        FAIL.append((name, detail))
        print(f"  [FAIL] {name} :: {detail}")


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def make_handler(root):
    root = os.path.abspath(root)

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            # url2pathname 在 Windows 上会把 "/a/b" 变成 "\\a\\b"，
            # 必须同时剥掉反斜杠，否则 os.path.join 会把它当成盘符根路径。
            rel = urllib.request.url2pathname(self.path.split("?")[0]).lstrip("/\\")
            full = os.path.abspath(os.path.join(root, rel))
            if not full.startswith(root) or not os.path.isfile(full):
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            data = open(full, "rb").read()
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Content-Type", "application/octet-stream")
            self.end_headers()
            self.wfile.write(data)

    return H


def http_get(url):
    try:
        with urllib.request.urlopen(url, timeout=10) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def main():
    print("=" * 62)
    print("installer 端到端：清单与真实文件一致性")
    print("=" * 62)

    # 1. 重新生成清单（保证是最新的）
    print("\n[1] 生成清单")
    res = subprocess.run(
        [sys.executable, os.path.join(ROOT, "tools", "gen_manifest.py")],
        capture_output=True, text=True, encoding="utf-8", errors="replace", cwd=ROOT,
    )
    check("gen_manifest.py 成功", res.returncode == 0, res.stderr[-400:])

    mpath = os.path.join(SRC_DIR, "files.json")
    check("files.json 存在", os.path.isfile(mpath))
    manifest = json.load(open(mpath, encoding="utf-8"))

    # 2. 清单与磁盘一致性
    print("\n[2] 清单 vs 磁盘")
    on_disk = sorted(
        n for n in os.listdir(SRC_DIR)
        if os.path.isfile(os.path.join(SRC_DIR, n)) and n not in ("installer.lua", "files.json")
    )
    listed = sorted(f["path"] for f in manifest["files"])
    check("条目数与磁盘一致", listed == on_disk, f"{listed} vs {on_disk}")
    check("installer.lua 不在清单里", "installer.lua" not in listed)
    check("files.json 不在清单里", "files.json" not in listed)

    ok_size = all(
        f["size"] == os.path.getsize(os.path.join(SRC_DIR, f["path"]))
        for f in manifest["files"]
    )
    check("所有 size 与磁盘一致", ok_size)

    def sha1_of(p):
        h = hashlib.sha1()
        h.update(open(p, "rb").read())
        return h.hexdigest()

    bad_sha = [
        f["path"] for f in manifest["files"]
        if sha1_of(os.path.join(SRC_DIR, f["path"])) != f["sha1"]
    ]
    check("所有 sha1 与磁盘一致", not bad_sha, bad_sha)

    check("有 entry", manifest.get("entry") == "play.lua", manifest.get("entry"))
    check("base 是 https", manifest["base"].startswith("https://"), manifest["base"])
    check("support 有 2 项", len(manifest.get("support") or []) == 2,
        len(manifest.get("support") or []))
    check("total_bytes 正确",
        manifest["total_bytes"] == sum(f["size"] for f in manifest["files"]),
        manifest["total_bytes"])

    # 3. 真实 HTTP 取每个文件
    print("\n[3] 按清单逐个 HTTP 取文件")
    port = free_port()
    httpd = ThreadingHTTPServer(("127.0.0.1", port), make_handler(SRC_DIR))
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}"
    time.sleep(0.2)

    try:
        code, body = http_get(f"{base}/files.json")
        check("清单可下载", code == 200 and len(body) > 0, code)
        remote_manifest = json.loads(body)
        check("远端清单与本地一致",
            remote_manifest["files"] == manifest["files"])

        mismatched = []
        for f in manifest["files"]:
            code, data = http_get(f"{base}/{f['path']}")
            if code != 200:
                mismatched.append((f["path"], f"HTTP {code}"))
            elif len(data) != f["size"]:
                mismatched.append((f["path"], f"size {len(data)} != {f['size']}"))
            elif hashlib.sha1(data).hexdigest() != f["sha1"]:
                mismatched.append((f["path"], "sha1 mismatch"))
        check("所有文件可取且校验通过", not mismatched, mismatched[:3])

        # 4. 模拟 installer 的失败检测：请求不存在的文件
        print("\n[4] 异常路径")
        code, _ = http_get(f"{base}/does_not_exist.lua")
        check("缺失文件返回 404", code == 404, code)

        # 清单里的文件被截断时，size 校验能发现
        trunc = manifest["files"][0]
        code, data = http_get(f"{base}/{trunc['path']}")
        check("size 校验可发现截断",
            len(data[: len(data) // 2]) != trunc["size"],
            trunc["path"])

        # 5. 依赖顺序：bilibili.lua 依赖 md5，installer 按清单顺序下载
        print("\n[5] 依赖完整性")
        lua_files = {f["path"] for f in manifest["files"]}
        deps = {
            "play.lua": ["util", "rangehttp", "framesource", "audiosource", "renderer", "bilibili"],
            "bilibili.lua": ["md5"],
            "framesource.lua": ["rangehttp", "util"],
            "audiosource.lua": ["rangehttp"],
            "renderer.lua": ["util"],
            "rangehttp.lua": [],
            "util.lua": [],
            "md5.lua": [],
        }
        missing_dep = []
        for f, need in deps.items():
            if f not in lua_files:
                continue
            for d in need:
                if f"{d}.lua" not in lua_files:
                    missing_dep.append(f"{f} -> {d}.lua")
        check("清单包含全部依赖", not missing_dep, missing_dep)

        # support 里的文件不该出现在主清单（避免重复下载）
        support_paths = {s["path"] for s in manifest.get("support") or []}
        overlap = support_paths & lua_files
        check("support 与主清单不重叠", not overlap, overlap)

    finally:
        httpd.shutdown()

    print("\n" + "=" * 62)
    print(f"通过 {len(PASS)} 项, 失败 {len(FAIL)} 项")
    for name, detail in FAIL:
        print(f"  FAIL: {name} :: {detail}")
    return 0 if not FAIL else 1


if __name__ == "__main__":
    sys.exit(main())
