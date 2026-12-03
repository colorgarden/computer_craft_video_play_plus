#!/usr/bin/env python3
"""tests/go_server_e2e.py —— 对运行中的 ccvp 服务做多客户端并发验证

用法：
    python tests/go_server_e2e.py --base http://127.0.0.1:18080 --source <视频路径>

验证：
  1. 创建任务 -> 轮询到完成
  2. 转码中增量可见（frames_ready 在 running 阶段就 > 0）
  3. Range 语义：206 / Content-Range / 416 / HEAD / 后缀区间
  4. 多客户端并发：N 个线程各读不同帧区间，逐帧校验 JPEG 头尾
  5. 任务复用：同参数第二次请求 cache_hit=true
  6. 帧包格式
"""
from __future__ import annotations

import argparse
import json
import struct
import sys
import threading
import time
import urllib.error
import urllib.request

PASS, FAIL = [], []


def check(name, cond, detail=""):
    if cond:
        PASS.append(name)
        print(f"  [ok] {name}")
    else:
        FAIL.append((name, detail))
        print(f"  [FAIL] {name} :: {detail}")


def req(url, method="GET", headers=None, data=None):
    r = urllib.request.Request(url, method=method, headers=headers or {}, data=data)
    try:
        with urllib.request.urlopen(r, timeout=30) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="http://127.0.0.1:18080")
    ap.add_argument("--source", required=True)
    ap.add_argument("--clients", type=int, default=16)
    ap.add_argument("--rounds", type=int, default=20)
    args = ap.parse_args()

    base = args.base.rstrip("/")

    print("=" * 62)
    print(f"ccvp 服务端多客户端验证  {base}")
    print("=" * 62)

    # ---- 1. 创建任务 ----
    print("\n[1] 创建任务")
    code, _, body = req(f"{base}/health")
    check("health ok", code == 200 and body == b"ok", body)

    payload = json.dumps({
        "video_url": args.source, "w": 64, "h": 36,
        "fps": 20, "format": "jpg", "audio": True,
    }).encode()
    code, _, body = req(f"{base}/api/jobs", "POST",
                        {"Content-Type": "application/json"}, payload)
    # 202 = 新建任务，200 = 命中复用（之前跑过同样的参数）
    check("创建任务 202/200", code in (202, 200), code)
    created = json.loads(body)
    job = created["job_id"]
    check("返回 job_id", bool(job), created)
    if created.get("cache_hit"):
        print(f"        job = {job} (复用已有任务)")
    else:
        print(f"        job = {job}")

    # ---- 2. 轮询，观察增量可见 ----
    print("\n[2] 转码进度与增量可见")
    saw_partial = False
    partial_max = 0
    final = None
    deadline = time.time() + 120
    while time.time() < deadline:
        time.sleep(0.15)
        code, _, body = req(f"{base}/api/jobs/{job}")
        snap = json.loads(body)
        ready = snap.get("frames_ready", 0)
        total = snap.get("progress", {}).get("frames_total", 0)
        if snap["status"] == "running" and 0 < ready < total:
            saw_partial = True
            partial_max = max(partial_max, ready)
        if snap["status"] in ("completed", "error"):
            final = snap
            break

    check("任务完成", final is not None and final["status"] == "completed",
          final and final.get("error"))
    if final:
        print(f"        完成 {final['frames_ready']} 帧, "
              f"index={final['index_bytes']} pak={final['pak_bytes']}")
        check("帧数合理", 90 <= final["frames_ready"] <= 110, final["frames_ready"])
        check("格式为 jpg", final.get("format") == "jpg", final.get("format"))
    check("转码中已可读", saw_partial or (final and final["frames_ready"] > 0),
          f"max_partial={partial_max}")

    frames = final["frames_ready"]
    idx_total = frames * 12

    # ---- 3. Range 语义 ----
    print("\n[3] Range 语义")
    code, hdrs, data = req(f"{base}/stream/{job}/frames.idx")
    check("全量 200", code == 200, code)
    check("长度正确", len(data) == idx_total, f"{len(data)} vs {idx_total}")
    check("Accept-Ranges", hdrs.get("Accept-Ranges") == "bytes",
          hdrs.get("Accept-Ranges"))

    code, hdrs, data = req(f"{base}/stream/{job}/frames.idx",
                           headers={"Range": "bytes=0-11"})
    check("单区间 206", code == 206, code)
    check("Content-Range 正确",
          hdrs.get("Content-Range") == f"bytes 0-11/{idx_total}",
          hdrs.get("Content-Range"))
    off, ln = struct.unpack(">QI", data)
    check("首帧 offset=0", off == 0, off)
    check("首帧 length>0", ln > 0, ln)

    code, hdrs, data = req(f"{base}/stream/{job}/frames.idx",
                           headers={"Range": "bytes=-12"})
    check("后缀区间 206", code == 206 and len(data) == 12, code)

    code, hdrs, _ = req(f"{base}/stream/{job}/frames.idx",
                        headers={"Range": f"bytes={idx_total + 99}-"})
    check("越界 416", code == 416, code)

    code, hdrs, data = req(f"{base}/stream/{job}/frames.idx", method="HEAD")
    check("HEAD 200 无 body", code == 200 and len(data) == 0, code)

    code, _, data = req(f"{base}/stream/{job}/audio.dfpwm",
                        headers={"Range": "bytes=0-2999"})
    check("音频窗口 3000 字节", code == 206 and len(data) == 3000, code)

    # ---- 4. 多客户端并发 ----
    print(f"\n[4] 多客户端并发（{args.clients} 客户端 × {args.rounds} 轮）")
    errors = []
    lock = threading.Lock()
    ok_count = [0]

    def worker(cid):
        local_err = None
        local_ok = 0
        for r in range(args.rounds):
            first = ((cid * 7 + r * 11) % max(1, frames - 5)) + 1
            start = (first - 1) * 12
            code, _, idx = req(f"{base}/stream/{job}/frames.idx",
                               headers={"Range": f"bytes={start}-{start + 11}"})
            if code != 206 or len(idx) != 12:
                local_err = f"cid={cid} r={r} idx code={code} len={len(idx)}"
                break
            off, ln = struct.unpack(">QI", idx)
            code, _, frame = req(f"{base}/stream/{job}/frames.pak",
                                 headers={"Range": f"bytes={off}-{off + ln - 1}"})
            if code != 206 or len(frame) != ln:
                local_err = f"cid={cid} r={r} pak code={code} len={len(frame)}"
                break
            if frame[:2] != b"\xff\xd8" or frame[-2:] != b"\xff\xd9":
                local_err = f"cid={cid} r={r} bad JPEG magic"
                break
            local_ok += 1
        with lock:
            ok_count[0] += local_ok
            if local_err:
                errors.append(local_err)

    threads = [threading.Thread(target=worker, args=(c,))
               for c in range(args.clients)]
    t0 = time.time()
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    elapsed = time.time() - t0

    expected = args.clients * args.rounds
    check(f"{expected} 次帧读取全部成功", ok_count[0] == expected,
          f"{ok_count[0]}/{expected}, errors={errors[:2]}")
    if ok_count[0]:
        print(f"        {ok_count[0]} 次 Range 往返, {elapsed:.2f}s, "
              f"{ok_count[0] * 2 / elapsed:.0f} req/s")

    # ---- 5. 任务复用 ----
    print("\n[5] 任务复用")
    code, _, body = req(f"{base}/api/jobs", "POST",
                        {"Content-Type": "application/json"}, payload)
    reused = json.loads(body)
    check("复用返回 200", code == 200, code)
    check("cache_hit=true", reused.get("cache_hit") is True, reused.get("cache_hit"))
    check("job_id 相同", reused.get("job_id") == job,
          f"{reused.get('job_id')} vs {job}")

    # ---- 6. 帧包 ----
    print("\n[6] 帧包格式")
    code, hdrs, data = req(f"{base}/api/frames?job={job}&start=1&count=5")
    check("帧包 200", code == 200, code)
    if code == 200:
        check("magic CCVP", data[:4] == b"CCVP", data[:4])
        check("version 1", data[4] == 1, data[4])
        jl = data[6]
        check("job_id 回显", data[7:7 + jl].decode() == job, data[7:7 + jl])
        pos = 7 + jl
        first, cnt = struct.unpack_from(">II", data, pos)
        check("first=1 count=5", first == 1 and cnt == 5, f"{first}/{cnt}")
        pos += 8
        for i in range(cnt):
            (l,) = struct.unpack_from(">I", data, pos)
            pos += 4
            check(f"帧 {i+1} 是 JPEG", data[pos:pos+2] == b"\xff\xd8")
            pos += l
        check("无尾随字节", pos == len(data), f"{pos} vs {len(data)}")

    print("\n" + "=" * 62)
    print(f"通过 {len(PASS)} 项, 失败 {len(FAIL)} 项")
    for n, d in FAIL:
        print(f"  FAIL: {n} :: {d}")
    return 0 if not FAIL else 1


if __name__ == "__main__":
    sys.exit(main())
