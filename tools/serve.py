#!/usr/bin/env python3
"""serve.py —— 只做一件事：把打包目录当静态文件服务器，并且**正确实现 Range**。

CC 端全部逻辑靠 Range 工作，所以这里必须严格符合 RFC 7233：
* 206 + Content-Range + Accept-Ranges
* 416 越界
* If-Range
* HEAD
* 不压缩（Accept-Encoding: identity 时）

不提供任何转码 API —— 转码在 `tools/pack.py` 离线完成。
"""
from __future__ import annotations

import argparse
import os
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

MIME = {
    ".pak": "application/octet-stream",
    ".idx": "application/octet-stream",
    ".dfpwm": "application/octet-stream",
    ".json": "application/json; charset=utf-8",
    ".lua": "text/plain; charset=utf-8",
    ".txt": "text/plain; charset=utf-8",
    ".html": "text/html; charset=utf-8",
    ".png": "image/png",
}

RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")


def parse_range(header, total):
    """返回 (start, end_inclusive) 或 None（表示忽略 Range）或 'invalid'。"""
    if not header:
        return None
    raw = header.strip()
    m = RANGE_RE.match(raw.split(",")[0].strip())
    if not m:
        return "invalid"
    left, right = m.group(1), m.group(2)
    if left == "" and right == "":
        return "invalid"
    if left == "":
        suffix = int(right)
        if suffix <= 0:
            return "invalid"
        start = max(0, total - suffix)
        return start, total - 1
    start = int(left)
    if start >= total:
        return "invalid"
    end = int(right) if right != "" else total - 1
    if end < start:
        return "invalid"
    return start, min(end, total - 1)


class Handler(BaseHTTPRequestHandler):
    server_version = "ccvp-static/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        if self.server.verbose:
            sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def _resolve(self):
        path = unquote(urlparse(self.path).path)
        if path == "/":
            path = "/manifest.json"
        rel = os.path.normpath(path).lstrip("/\\")
        full = os.path.abspath(os.path.join(self.server.root, rel))
        if not full.startswith(self.server.root):
            return None
        return full

    def _common_headers(self, extra=None):
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Expose-Headers", "Content-Range, Accept-Ranges, Content-Length")
        self.send_header("Cache-Control", "no-cache")
        if extra:
            for k, v in extra.items():
                self.send_header(k, v)

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Range, If-Range, Content-Type")
        self._common_headers()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_HEAD(self):
        self._serve(head=True)

    def do_GET(self):
        self._serve(head=False)

    def _serve(self, head=False):
        full = self._resolve()
        if not full or not os.path.isfile(full):
            body = b"not found"
            self.send_response(404)
            self._common_headers()
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if not head:
                self.wfile.write(body)
            return

        total = os.path.getsize(full)
        ctype = MIME.get(os.path.splitext(full)[1].lower(), "application/octet-stream")
        stat = os.stat(full)
        etag = f'"{int(stat.st_mtime)}-{total}"'

        range_header = self.headers.get("Range")
        if_range = self.headers.get("If-Range")
        if range_header and if_range and if_range.strip() != etag:
            range_header = None

        span = parse_range(range_header, total) if range_header else None

        if span == "invalid" or (range_header and span is None):
            self.send_response(416)
            self._common_headers({"Content-Range": f"bytes */{total}", "ETag": etag})
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if span is None:
            start, end = 0, max(0, total - 1)
            status = 200
        else:
            start, end = span
            status = 206

        length = max(0, end - start + 1)
        self.send_response(status)
        extra = {"Content-Type": ctype, "ETag": etag}
        if status == 206:
            extra["Content-Range"] = f"bytes {start}-{end}/{total}"
        self._common_headers(extra)
        self.send_header("Content-Length", str(length))
        self.end_headers()

        if head or length == 0:
            return

        remaining = length
        with open(full, "rb") as fh:
            fh.seek(start)
            while remaining > 0:
                chunk = fh.read(min(256 * 1024, remaining))
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    return
                remaining -= len(chunk)


def main():
    ap = argparse.ArgumentParser(description="CC 视频静态资源服务器（严格 Range）")
    ap.add_argument("root", help="打包产物目录（含 manifest.json / frames.* / audio*.dfpwm）")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    root = os.path.abspath(args.root)
    if not os.path.isdir(root):
        sys.exit(f"目录不存在: {root}")

    httpd = ThreadingHTTPServer((args.host, args.port), Handler)
    httpd.root = root
    httpd.verbose = args.verbose
    print(f"serving {root} at http://{args.host}:{args.port}/", flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("bye", flush=True)


if __name__ == "__main__":
    main()
