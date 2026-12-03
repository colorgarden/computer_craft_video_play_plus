#!/usr/bin/env python3
"""e2e.py —— 端到端验证：pack.py 产物 + serve.py 的 Range 行为。

检查项
------
1. pack.py 产出的容器格式正确（索引 12 字节/帧、offset 连续、PNG 完整）
2. serve.py 的 Range 语义符合 RFC 7233（206 / 416 / If-Range / HEAD / 后缀区间）
3. 模拟 CC 客户端的取数模式：
     - 索引切片请求
     - 按索引拼帧
     - 音频字节窗口
   验证取到的每一帧都是完整可解码 PNG（用 Pillow 校验）
4. 批量取帧的请求数远小于帧数（验证「2 次请求取 N 帧」的设计目标）

运行： python tests/e2e.py
"""
from __future__ import annotations

import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, "tools"))

WORK = os.path.join(ROOT, "_t", "e2e")
OUT = os.path.join(WORK, "pack")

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


def http(url, method="GET", headers=None):
    req = urllib.request.Request(url, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, dict(exc.headers), exc.read()


# ======================================================================
def make_source():
    path = os.path.join(WORK, "src.mp4")
    if os.path.isfile(path):
        return path
    os.makedirs(WORK, exist_ok=True)
    cmd = [
        "ffmpeg", "-y", "-v", "error",
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=6",
        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6",
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "30",
        "-c:a", "aac", "-ac", "2", "-shortest", path,
    ]
    subprocess.run(cmd, check=True, capture_output=True)
    return path


def run_pack(src):
    shutil.rmtree(OUT, ignore_errors=True)
    os.makedirs(OUT, exist_ok=True)
    cmd = [
        sys.executable, os.path.join(ROOT, "tools", "pack.py"), src,
        "-o", OUT, "--fps", "20", "--width", "64", "--height", "36",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8",
                         errors="replace", cwd=ROOT)
    if res.returncode != 0:
        print(res.stdout)
        print(res.stderr)
        raise SystemExit("pack.py 失败")
    return json.load(open(os.path.join(OUT, "manifest.json"), encoding="utf-8"))


def start_server(root, port):
    proc = subprocess.Popen(
        [sys.executable, os.path.join(ROOT, "tools", "serve.py"), root,
         "--host", "127.0.0.1", "--port", str(port)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    base = f"http://127.0.0.1:{port}"
    for _ in range(100):
        try:
            code, _, _ = http(base + "/manifest.json")
            if code == 200:
                return proc, base
        except Exception:  # noqa: BLE001
            pass
        time.sleep(0.1)
    proc.kill()
    raise SystemExit("serve.py 启动失败")


# ======================================================================
def test_container(manifest):
    print("\n[1] 容器格式")
    idx_path = os.path.join(OUT, "frames.idx")
    pak_path = os.path.join(OUT, "frames.pak")

    idx_size = os.path.getsize(idx_path)
    pak_size = os.path.getsize(pak_path)
    n = manifest["frames"]

    check("索引大小 = 帧数 * 12", idx_size == n * 12, f"{idx_size} vs {n * 12}")
    check("pak 大小与清单一致", pak_size == manifest["pak_bytes"], pak_size)
    check("帧数 > 0", n > 0, n)

    idx = open(idx_path, "rb").read()
    pak = open(pak_path, "rb").read()

    offsets = []
    for i in range(n):
        off, ln = struct.unpack_from(">QI", idx, i * 12)
        offsets.append((off, ln))

    check("首帧 offset = 0", offsets[0][0] == 0, offsets[0][0])
    ok_chain = all(offsets[i][0] + offsets[i][1] == offsets[i + 1][0] for i in range(n - 1))
    check("offset 首尾相接", ok_chain)
    check("末帧末尾 = pak 大小", offsets[-1][0] + offsets[-1][1] == pak_size)

    fmt = manifest.get("format", "png")
    if fmt == "jpg":
        ok_magic = all(pak[off:off + 2] == b"\xff\xd8" for off, _ in offsets[:20])
        check("前 20 帧都是 JPEG SOI", ok_magic)
        ok_eoi = all(pak[off + ln - 2:off + ln] == b"\xff\xd9"
                     for off, ln in offsets[:20])
        check("前 20 帧以 EOI 结尾", ok_eoi)
    else:
        ok_magic = all(pak[off:off + 4] == b"\x89PNG" for off, _ in offsets[:20])
        check("前 20 帧都是 PNG", ok_magic)
        ok_eoi = all(pak[off + ln - 12:off + ln] == b"\x00\x00\x00\x00IEND\xaeB`\x82"
                     for off, ln in offsets[:20])
        check("前 20 帧以 IEND 结尾", ok_eoi)

    return offsets


def test_http_range(base, manifest, offsets):
    print("\n[2] serve.py 的 Range 语义")
    n = manifest["frames"]
    idx_total = n * 12

    code, hdrs, body = http(base + "/frames.idx")
    check("无 Range -> 200", code == 200, code)
    check("Accept-Ranges: bytes", hdrs.get("Accept-Ranges") == "bytes", hdrs.get("Accept-Ranges"))
    check("Content-Length 正确", int(hdrs.get("Content-Length", 0)) == idx_total)

    code, hdrs, body = http(base + "/frames.idx", headers={"Range": "bytes=0-11"})
    check("单区间 -> 206", code == 206, code)
    check("Content-Range 正确",
          hdrs.get("Content-Range") == f"bytes 0-11/{idx_total}", hdrs.get("Content-Range"))
    check("返回 12 字节", len(body) == 12, len(body))
    off, ln = struct.unpack(">QI", body)
    check("首条索引与本地一致", (off, ln) == offsets[0], (off, ln))

    code, hdrs, body = http(base + "/frames.idx", headers={"Range": "bytes=12-"})
    check("开放区间 -> 206", code == 206, code)
    check("开放区间长度", len(body) == idx_total - 12, len(body))

    code, hdrs, body = http(base + "/frames.idx", headers={"Range": "bytes=-12"})
    check("后缀区间 -> 206", code == 206, code)
    check("后缀区间长度", len(body) == 12, len(body))

    code, hdrs, body = http(base + "/frames.idx", headers={"Range": f"bytes={idx_total + 5}-"})
    check("越界 -> 416", code == 416, code)
    check("416 带 Content-Range",
          hdrs.get("Content-Range") == f"bytes */{idx_total}", hdrs.get("Content-Range"))

    code, hdrs, body = http(base + "/frames.idx", method="HEAD")
    check("HEAD -> 200", code == 200, code)
    check("HEAD 无 body", len(body) == 0, len(body))

    etag = http(base + "/frames.idx")[1].get("ETag")
    code, _, _ = http(base + "/frames.idx",
                      headers={"Range": "bytes=0-11", "If-Range": '"stale"'})
    check("If-Range 失配回退 200", code == 200, code)
    code, _, _ = http(base + "/frames.idx",
                      headers={"Range": "bytes=0-11", "If-Range": etag})
    check("If-Range 匹配 -> 206", code == 206, code)

    code, _, _ = http(base + "/../../etc/passwd")
    check("路径穿越被拒", code in (400, 403, 404), code)


def test_cc_client_pattern(base, manifest, offsets):
    """模拟 CC 客户端的真实取数方式。"""
    print("\n[3] 模拟 CC 客户端取数")
    n = manifest["frames"]
    pak_total = manifest["pak_bytes"]

    # 3.1 索引切片
    first, count = 20, 10
    start = (first - 1) * 12
    code, hdrs, blob = http(base + "/frames.idx",
                            headers={"Range": f"bytes={start}-{start + count * 12 - 1}"})
    check("索引切片 206", code == 206, code)
    check("索引切片长度", len(blob) == count * 12, len(blob))

    entries = [struct.unpack_from(">QI", blob, i * 12) for i in range(count)]
    check("切片与本地索引一致", entries == offsets[first - 1:first - 1 + count])

    # 3.2 按索引一次 Range 取 10 帧
    span_start = entries[0][0]
    span_end = entries[-1][0] + entries[-1][1]
    code, hdrs, pak = http(base + "/frames.pak",
                           headers={"Range": f"bytes={span_start}-{span_end - 1}"})
    check("帧区间 206", code == 206, code)
    check("帧区间长度正确", len(pak) == span_end - span_start, len(pak))

    frames = []
    for off, ln in entries:
        rel = off - span_start
        frames.append(pak[rel:rel + ln])
    check("拼出 10 帧", len(frames) == 10, len(frames))
    fmt = manifest.get("format", "png")
    if fmt == "jpg":
        check("每帧都是 JPEG", all(f[:2] == b"\xff\xd8" and f[-2:] == b"\xff\xd9" for f in frames))
    else:
        check("每帧都是 PNG", all(f[:4] == b"\x89PNG" for f in frames))

    # 3.3 用 Pillow 校验真实可解码 + 尺寸正确
    try:
        from PIL import Image
        import io
        sizes = set()
        for f in frames:
            img = Image.open(io.BytesIO(f))
            img.load()
            sizes.add(img.size)
        check("10 帧全部可解码", True)
        check("尺寸都是 64x36", sizes == {(64, 36)}, sizes)
    except ImportError:
        print("  [skip] 未安装 Pillow，跳过解码校验")

    # 3.4 音频窗口
    audio_total = os.path.getsize(os.path.join(OUT, "audio.dfpwm"))
    bps = 6000
    t0, dur = 1.0, 0.5
    a_start = int(t0 * bps)
    a_len = int(dur * bps)
    code, hdrs, adata = http(base + "/audio.dfpwm",
                             headers={"Range": f"bytes={a_start}-{a_start + a_len - 1}"})
    check("音频窗口 206", code == 206, code)
    check("音频窗口长度 = 0.5s * 6000", len(adata) == 3000, len(adata))
    check("音频总长与清单一致",
          audio_total == int(manifest["duration"] * bps) or abs(audio_total - manifest["duration"] * bps) < 200,
          f"{audio_total} vs {manifest['duration'] * bps}")

    # 3.5 请求数对比：批量取 10 帧只用 2 个请求
    requests = 0
    def counting(url, headers):
        nonlocal requests
        requests += 1
        return http(url, headers=headers)

    for batch_start in range(1, n + 1, 10):
        bcount = min(10, n - batch_start + 1)
        s = (batch_start - 1) * 12
        _, _, ib = counting(base + "/frames.idx",
                            {"Range": f"bytes={s}-{s + bcount * 12 - 1}"})
        ents = [struct.unpack_from(">QI", ib, i * 12) for i in range(bcount)]
        _, _, pb = counting(base + "/frames.pak",
                            {"Range": f"bytes={ents[0][0]}-{ents[-1][0] + ents[-1][1] - 1}"})
        got = [pb[e[0] - ents[0][0]:e[0] - ents[0][0] + e[1]] for e in ents]
        if fmt == "jpg":
            assert all(g[:2] == b"\xff\xd8" for g in got)
        else:
            assert all(g[:4] == b"\x89PNG" for g in got)

    expected_requests = 2 * ((n + 9) // 10)
    check("请求数 = 2 * 批次数", requests == expected_requests,
          f"{requests} vs {expected_requests}")
    print(f"        {n} 帧用 {requests} 次 Range 请求（逐帧则需要 {n} 次）")

    # 3.6 完整性：全量拼帧并与本地 pak 比对
    code, _, full_pak = http(base + "/frames.pak")
    check("全量 pak 长度", len(full_pak) == pak_total, len(full_pak))
    local_pak = open(os.path.join(OUT, "frames.pak"), "rb").read()
    check("HTTP 与本地字节一致", full_pak == local_pak)


def test_static_assets(base, manifest):
    print("\n[4] 静态资源与清单")
    code, hdrs, body = http(base + "/manifest.json")
    check("manifest 200", code == 200, code)
    check("manifest 是 JSON", hdrs.get("Content-Type", "").startswith("application/json"),
          hdrs.get("Content-Type"))
    remote = json.loads(body)
    check("远端清单与本地一致", remote["frames"] == manifest["frames"])
    check("清单含音轨信息", remote.get("audio") is not None)

    for name in ("audio.dfpwm", "audio_left.dfpwm", "audio_right.dfpwm"):
        path = os.path.join(OUT, name)
        if not os.path.isfile(path):
            continue
        code, hdrs, body = http(base + "/" + name, headers={"Range": "bytes=0-99"})
        check(f"{name} 支持 Range", code == 206, code)
        check(f"{name} 长度 100", len(body) == 100, len(body))


# ======================================================================
def main():
    print("=" * 62)
    print("端到端验证：pack.py + serve.py + CC 取数模式")
    print("=" * 62)

    src = make_source()
    print(f"\n源: {src}")
    manifest = run_pack(src)
    print(f"打包: {manifest['frames']} 帧, {manifest['pak_bytes']} 字节, "
          f"{manifest['duration']}s")

    offsets = test_container(manifest)

    port = free_port()
    proc, base = start_server(OUT, port)
    print(f"服务器: {base}")
    try:
        test_http_range(base, manifest, offsets)
        test_cc_client_pattern(base, manifest, offsets)
        test_static_assets(base, manifest)
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()

    print("\n" + "=" * 62)
    print(f"通过 {len(PASS)} 项, 失败 {len(FAIL)} 项")
    for name, detail in FAIL:
        print(f"  FAIL: {name} :: {detail}")
    return 0 if not FAIL else 1


if __name__ == "__main__":
    sys.exit(main())
