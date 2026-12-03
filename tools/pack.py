#!/usr/bin/env python3
"""pack.py —— 把视频离线打包成 CC 端可 Range 直取的静态资源。

产物（全部是纯静态文件，放任何支持 Range 的 HTTP 服务器即可）
---------------------------------------------------------------
    frames.idx    每帧 12 字节，大端：offset u64 + length u32
    frames.pak    所有 PNG 首尾相接
    audio.dfpwm   混音轨（DFPWM1a，48000Hz 单声道 = 6000 B/s）
    audio_left.dfpwm / audio_right.dfpwm
    manifest.json 元信息

为什么离线转码
--------------
CC 的 Lua 没有 H.264/VP9 解码器，也没有 ffmpeg。所以「转码」只能在打包阶段
完成；运行时 CC 只做三件它真能做的事：HTTP Range 取字节、PNG 交给 tm_gpu
解码、DFPWM 交给 speaker 播放。这样运行时不需要任何后端 API，一个静态
文件服务器就够。

下载部分参考 yt-dlp 的 HttpFD：先探测、支持断点续传、校验 Content-Range、
分块写入、失败重试。
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request

PNG_SIG = b"\x89PNG\r\n\x1a\n"
RECORD = struct.Struct(">QI")
AUDIO_BYTES_PER_SECOND = 6000  # 48000 Hz * 1 bit / 8

UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
)


def log(msg):
    print(f"[pack] {msg}", flush=True)


def die(msg, code=1):
    print(f"[pack][error] {msg}", file=sys.stderr, flush=True)
    raise SystemExit(code)


# ----------------------------------------------------------------------
# 下载（yt-dlp HttpFD 思路：续传 + Range 校验 + 重试）
# ----------------------------------------------------------------------
class Downloader:
    def __init__(self, cache_dir, retries=4, timeout=30.0, chunk=256 * 1024):
        self.cache_dir = cache_dir
        self.retries = retries
        self.timeout = timeout
        self.chunk = chunk
        os.makedirs(cache_dir, exist_ok=True)

    def _key(self, url):
        return hashlib.sha256(url.encode()).hexdigest()[:24]

    def fetch(self, url, headers=None):
        """下载并返回 (本地路径, 字节数)。headers 用于 B 站这类需要 Referer 的 CDN。"""
        if url.startswith("file://"):
            path = urllib.request.url2pathname(url[7:])
            if not os.path.isfile(path):
                die(f"本地文件不存在: {path}")
            return path, os.path.getsize(path)
        if os.path.isfile(url):
            return url, os.path.getsize(url)
        if not url.lower().startswith(("http://", "https://")):
            die(f"不支持的地址: {url}")

        key = self._key(url)
        for name in os.listdir(self.cache_dir):
            if name.startswith(key + ".") and not name.endswith((".part", ".meta")):
                full = os.path.join(self.cache_dir, name)
                if os.path.getsize(full) > 0:
                    log(f"命中下载缓存 {name}")
                    return full, os.path.getsize(full)

        part = os.path.join(self.cache_dir, key + ".part")
        ext = os.path.splitext(url.split("?")[0])[1].lower() or ".bin"
        final = os.path.join(self.cache_dir, key + ext)

        last_err = None
        for attempt in range(1, self.retries + 1):
            try:
                self._download_once(url, part, headers)
                os.replace(part, final)
                size = os.path.getsize(final)
                log(f"下载完成 {size / 1048576:.2f} MiB -> {os.path.basename(final)}")
                return final, size
            except Exception as exc:  # noqa: BLE001
                last_err = exc
                log(f"下载失败(第 {attempt} 次): {exc}")
                if attempt < self.retries:
                    time.sleep(min(2 ** attempt, 8))
        die(f"下载失败: {url}: {last_err}")

    def _download_once(self, url, part, extra_headers=None):
        have = os.path.getsize(part) if os.path.isfile(part) else 0
        headers = {"User-Agent": UA, "Accept-Encoding": "identity"}
        if extra_headers:
            headers.update(extra_headers)
        if have:
            headers["Range"] = f"bytes={have}-"
            log(f"续传自 {have} 字节")

        req = urllib.request.Request(url, headers=headers)
        try:
            resp = urllib.request.urlopen(req, timeout=self.timeout)
        except urllib.error.HTTPError as exc:
            if exc.code == 416:
                raise RuntimeError("服务器返回 416，已下载长度可能已完整") from exc
            raise

        status = getattr(resp, "status", 200)
        if have and status != 206:
            log("服务器未按 Range 响应，从头下载")
            have = 0

        if have and status == 206:
            cr = resp.headers.get("Content-Range", "")
            m = re.match(r"bytes\s+(\d+)-(\d+)/(\d+)", cr)
            if not m or int(m.group(1)) != have:
                log("Content-Range 与本地偏移不符，重新下载")
                have = 0

        total = None
        cr = resp.headers.get("Content-Range")
        if cr:
            m = re.search(r"/(\d+)$", cr)
            if m:
                total = int(m.group(1))
        if total is None:
            cl = resp.headers.get("Content-Length")
            if cl:
                total = int(cl) + have

        mode = "ab" if have else "wb"
        written = have
        t0 = time.time()
        last = t0
        with open(part, mode) as fh:
            while True:
                chunk = resp.read(self.chunk)
                if not chunk:
                    break
                fh.write(chunk)
                written += len(chunk)
                now = time.time()
                if now - last > 1.0:
                    last = now
                    speed = (written - have) / max(now - t0, 1e-6) / 1048576
                    pct = f" {written * 100 // total}%" if total else ""
                    log(f"  {written / 1048576:.1f} MiB{pct}  {speed:.1f} MiB/s")
        resp.close()

        if total is not None and written < total:
            raise RuntimeError(f"内容不完整 {written}/{total}")


# ----------------------------------------------------------------------
# ffprobe / ffmpeg
# ----------------------------------------------------------------------
def find_bin(name):
    exe = name + (".exe" if os.name == "nt" else "")
    local = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib", "ffmpeg", "bin", exe)
    if os.path.isfile(local):
        return local
    from shutil import which
    found = which(exe)
    if found:
        return found
    die(f"找不到 {exe}，请安装 ffmpeg 或用 --ffmpeg 指定")


def probe(ffprobe, path):
    cmd = [ffprobe, "-v", "error", "-print_format", "json",
           "-show_format", "-show_streams", path]
    out = subprocess.run(cmd, capture_output=True, text=True)
    if out.returncode != 0:
        die(f"ffprobe 失败: {out.stderr[-400:]}")
    info = json.loads(out.stdout or "{}")
    video = next((s for s in info.get("streams", []) if s.get("codec_type") == "video"), None)
    audio = next((s for s in info.get("streams", []) if s.get("codec_type") == "audio"), None)
    if video is None:
        die("输入没有视频流")
    dur = float((info.get("format") or {}).get("duration") or 0)
    return {"video": video, "audio": audio, "duration": dur}


class PngSplitter:
    """增量切分 image2pipe 里的连续 PNG。"""

    def __init__(self):
        self.buf = bytearray()

    def feed(self, chunk):
        self.buf.extend(chunk)
        out = []
        buf = self.buf
        while True:
            start = buf.find(PNG_SIG)
            if start < 0:
                if len(buf) > 8:
                    del buf[: len(buf) - 8]
                break
            if start:
                del buf[:start]
            end = self._scan_end(buf)
            if end is None:
                break
            out.append(bytes(buf[:end]))
            del buf[:end]
        return out

    @staticmethod
    def _scan_end(buf):
        pos = len(PNG_SIG)
        total = len(buf)
        while True:
            if total < pos + 8:
                return None
            (length,) = struct.unpack_from(">I", buf, pos)
            ctype = bytes(buf[pos + 4: pos + 8])
            nxt = pos + 12 + length
            if total < nxt:
                return None
            if ctype == b"IEND":
                return nxt
            pos = nxt


def build_vf(w, h, fps, mode):
    if mode == "stretch":
        return f"scale={w}:{h},fps={fps}"
    if mode == "fit":
        return f"scale='min({w},iw*min(1,{h}/ih))':'min({h},ih*min(1,{w}/iw))',fps={fps}"
    return (
        f"scale={w}:{h}:force_original_aspect_ratio=decrease,"
        f"pad={w}:{h}:(ow-iw)/2:(oh-ih)/2:color=black,fps={fps}"
    )


# ----------------------------------------------------------------------
# 帧切分：PNG 与 JPEG 两套
# ----------------------------------------------------------------------
class JpegSplitter:
    """增量切分 image2pipe 里的连续 JPEG。

    JPEG 用 marker 分段：FFD8 开头，FFD9 结尾。
    难点是 FFD9 可能出现在熵编码数据里（0xFF 后面跟着 0x00 是转义，
    真正的 marker 才有效），所以必须扫描 marker 而不是简单 find(b'\\xff\\xd9')。
    """

    SOI = b"\xff\xd8"
    EOI = b"\xff\xd9"

    def __init__(self):
        self.buf = bytearray()

    def feed(self, chunk):
        self.buf.extend(chunk)
        out = []
        buf = self.buf
        while True:
            start = buf.find(self.SOI)
            if start < 0:
                if len(buf) > 2:
                    del buf[: len(buf) - 2]
                break
            if start > 0:
                del buf[:start]
            end = self._scan_end(buf)
            if end is None:
                break
            out.append(bytes(buf[:end]))
            del buf[:end]
        return out

    @classmethod
    def _scan_end(cls, buf):
        """从 buf[0]==FFD8 开始，找到对应的 FFD9，返回整帧字节数。"""
        pos = 2
        total = len(buf)
        while pos + 1 < total:
            if buf[pos] != 0xFF:
                pos += 1
                continue
            marker = buf[pos + 1]
            # 填充字节 0xFF
            if marker == 0xFF:
                pos += 1
                continue
            # 无长度的 marker
            if marker in (0x01,) or 0xD0 <= marker <= 0xD7:
                pos += 2
                continue
            if marker == 0xD9:  # EOI
                return pos + 2
            if marker == 0xD8:  # 意外的 SOI，放弃
                return None
            if pos + 4 > total:
                return None
            (seglen,) = struct.unpack_from(">H", buf, pos + 2)
            if seglen < 2:
                return None
            nxt = pos + 2 + seglen
            if nxt > total:
                return None
            if marker == 0xDA:  # SOS：之后是熵编码数据，需扫描到下一个真 marker
                pos = nxt
                while pos + 1 < total:
                    if buf[pos] == 0xFF:
                        nxt_marker = buf[pos + 1]
                        if nxt_marker == 0x00:      # 转义
                            pos += 2
                            continue
                        if 0xD0 <= nxt_marker <= 0xD7:  # RSTn
                            pos += 2
                            continue
                        if nxt_marker == 0xFF:      # 填充
                            pos += 1
                            continue
                        break  # 真正的 marker
                    pos += 1
                continue
            pos = nxt
        return None


def make_splitter(fmt):
    return JpegSplitter() if fmt == "jpg" else PngSplitter()


# ----------------------------------------------------------------------
# 主流程
# ----------------------------------------------------------------------
def pack(args):
    ffmpeg = args.ffmpeg or find_bin("ffmpeg")
    ffprobe = args.ffprobe or find_bin("ffprobe")

    outdir = args.out
    os.makedirs(outdir, exist_ok=True)
    idx_path = os.path.join(outdir, "frames.idx")
    pak_path = os.path.join(outdir, "frames.pak")

    dl = Downloader(args.cache or os.path.join(outdir, "_cache"))

    # ---------------- B 站地址先解析成直链 ----------------
    bili_headers = None
    bili_audio_path = None
    src_input = args.input
    try:
        import bilibili as bili_mod
    except ImportError:
        bili_mod = None

    if bili_mod is not None:
        parsed = bili_mod.parse_url(src_input)
        if parsed:
            log(f"识别为 B 站地址: {src_input}")
            try:
                stream = bili_mod.resolve(
                    src_input,
                    page=args.page,
                    prefer_height=args.prefer_height,
                    timeout=30,
                )
            except bili_mod.BilibiliError as exc:
                die(f"B 站解析失败: {exc}")

            log(f"标题: {stream.get('title')}")
            log(f"清晰度: {stream.get('quality_name') or stream.get('quality')} "
                f"{stream.get('width')}x{stream.get('height')} ({stream.get('kind')})")

            bili_headers = stream.get("headers")
            src_input = stream["video_url"]

            if stream.get("audio_url"):
                audio_path, audio_size = dl.fetch(stream["audio_url"], bili_headers)
                bili_audio_path = audio_path
                log(f"音频流: {audio_size / 1048576:.2f} MiB")

    src, src_size = dl.fetch(src_input, bili_headers)
    log(f"源: {src} ({src_size / 1048576:.2f} MiB)")

    meta = probe(ffprobe, src)
    duration = meta["duration"]
    if duration <= 0:
        die("无法获取视频时长")
    src_v = meta["video"]
    log(f"源: {src_v.get('width')}x{src_v.get('height')} "
        f"{src_v.get('codec_name')} 时长 {duration:.2f}s 音频={'有' if meta['audio'] else '无'}")

    w, h = args.width, args.height
    fps = args.fps
    vf = build_vf(w, h, fps, args.fit)

    # 帧格式：jpg 给 DirectGPU（Java 侧原生解码，Lua 零拷贝）
    #           png 给 tm_gpu（需 Lua 展开成数字表，开销大）
    fmt = args.format
    if fmt == "jpg":
        cmd = [
            ffmpeg, "-hide_banner", "-nostdin", "-y",
            "-i", src,
            "-an", "-sn", "-dn",
            "-vf", vf,
            "-q:v", str(args.jpeg_quality),
            "-f", "image2pipe", "-vcodec", "mjpeg", "-",
        ]
    else:
        cmd = [
            ffmpeg, "-hide_banner", "-nostdin", "-y",
            "-i", src,
            "-an", "-sn", "-dn",
            "-vf", vf,
            "-pix_fmt", args.pix_fmt,
            "-compression_level", "6", "-pred", "mixed",
            "-f", "image2pipe", "-vcodec", "png", "-",
        ]
    log(f"拆帧: {w}x{h} @{fps}fps format={fmt} mode={args.fit}")

    splitter = make_splitter(fmt)
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
    stderr_tail = []

    def pump():
        for raw in iter(proc.stderr.readline, b""):
            line = raw.decode("utf-8", "replace").strip()
            if line:
                stderr_tail.append(line)
                del stderr_tail[:-30]

    import threading
    t = threading.Thread(target=pump, daemon=True)
    t.start()

    count = 0
    offset = 0
    t0 = time.time()
    expected = max(1, int(round(duration * fps)))

    with open(pak_path, "wb") as pak, open(idx_path, "wb") as idx:
        while True:
            chunk = proc.stdout.read(1 << 16)
            if not chunk:
                break
            for png in splitter.feed(chunk):
                pak.write(png)
                idx.write(RECORD.pack(offset, len(png)))
                offset += len(png)
                count += 1
            if count and count % 200 == 0:
                el = time.time() - t0
                log(f"  帧 {count}/{expected}  {count / el:.0f} fps  {offset / 1048576:.2f} MiB")
        proc.stdout.close()
        rc = proc.wait()
        t.join(timeout=5)

    if rc != 0 or count == 0:
        die("ffmpeg 拆帧失败: " + " | ".join(stderr_tail[-6:]))

    if count < expected * 0.9:
        log(f"警告: 实际帧数 {count} 少于预期 {expected}")
    log(f"帧完成: {count} 帧, {offset / 1048576:.2f} MiB, 索引 {count * RECORD.size} 字节")

    # ---------------- 音频 ----------------
    # B 站 dash 是音视频分离的，音频单独下载到了 bili_audio_path；
    # 普通文件则音视频同源，直接用 src。
    audio_src = bili_audio_path or src
    audio_meta = None
    if meta["audio"] and args.audio != "none":
        channels = int(meta["audio"].get("channels") or 1)
        tracks = {"mix": "audio.dfpwm"}
        tracks["left"] = "audio_left.dfpwm"
        tracks["right"] = "audio_right.dfpwm"

        for name, fname in tracks.items():
            out_path = os.path.join(outdir, fname)
            acmd = [ffmpeg, "-hide_banner", "-nostdin", "-y", "-i", audio_src, "-vn", "-sn", "-dn"]
            if name == "left":
                acmd += ["-af", "pan=mono|c0=c0"]
            elif name == "right":
                acmd += ["-af", "pan=mono|c0=" + ("c1" if channels >= 2 else "c0")]
            acmd += ["-ar", "48000", "-ac", "1", "-f", "dfpwm", out_path]
            res = subprocess.run(acmd, capture_output=True)
            if res.returncode != 0:
                log(f"音频轨 {name} 失败: {res.stderr.decode('utf-8', 'replace')[-300:]}")
                continue
            size = os.path.getsize(out_path)
            log(f"音频 {name}: {size / 1024:.1f} KiB ({size / AUDIO_BYTES_PER_SECOND:.2f}s)")
        audio_meta = {
            "sample_rate": 48000,
            "bytes_per_second": AUDIO_BYTES_PER_SECOND,
            "channels_source": channels,
            "tracks": tracks,
        }
    else:
        log("跳过音频")

    # ---------------- manifest ----------------
    manifest = {
        "version": 1,
        "name": args.name or os.path.splitext(os.path.basename(src))[0],
        "fps": fps,
        "width": w,
        "height": h,
        "format": fmt,
        "pix_fmt": args.pix_fmt if fmt == "png" else None,
        "fit": args.fit,
        "duration": round(count / fps, 4),
        "source_duration": round(duration, 4),
        "frames": count,
        "index_bytes": count * RECORD.size,
        "pak_bytes": offset,
        "frames_file": "frames",
        "audio": audio_meta,
        "source": os.path.basename(src),
        "packed_at": int(time.time()),
    }
    mpath = os.path.join(outdir, "manifest.json")
    with open(mpath, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(manifest, fh, ensure_ascii=False, indent=2)
        fh.write("\n")

    log(f"清单: {mpath}")
    log(f"总耗时 {time.time() - t0:.1f}s")
    return manifest


def main():
    ap = argparse.ArgumentParser(description="把视频打包成 CC 端 Range 直取的静态资源")
    ap.add_argument("input", help="本地文件路径 / http(s) URL / B 站地址")
    ap.add_argument("-o", "--out", required=True, help="输出目录")
    ap.add_argument("--fps", type=int, default=20, help="抽帧帧率（默认 20）")
    ap.add_argument("--width", type=int, default=64, help="目标宽（默认 64）")
    ap.add_argument("--height", type=int, default=36, help="目标高（默认 36）")
    ap.add_argument("--format", default="jpg", choices=["jpg", "png"],
                    help="帧格式：jpg 给 DirectGPU（Java 解码，推荐）/ png 给 tm_gpu")
    ap.add_argument("--jpeg-quality", type=int, default=5,
                    help="JPEG 质量 2(最好)-31(最差)，默认 5")
    ap.add_argument("--pix-fmt", default="pal8", choices=["pal8", "rgb24"],
                    help="PNG 像素格式（仅 --format png 有效）")
    ap.add_argument("--fit", default="pad", choices=["pad", "fit", "stretch"], help="缩放策略")
    ap.add_argument("--audio", default="stereo", choices=["none", "mono", "stereo"], help="音频轨")
    ap.add_argument("--name", default=None, help="清单里的名字")
    ap.add_argument("--cache", default=None, help="下载缓存目录")
    ap.add_argument("--page", type=int, default=1, help="B 站分 P 序号")
    ap.add_argument("--prefer-height", type=int, default=360, help="B 站优先清晰度高度")
    ap.add_argument("--ffmpeg", default=None)
    ap.add_argument("--ffprobe", default=None)
    args = ap.parse_args()
    pack(args)


if __name__ == "__main__":
    main()
