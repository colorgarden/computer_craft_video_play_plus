#!/usr/bin/env python3
"""gen_manifest.py —— 生成 installer.lua 使用的文件清单

installer.lua 的安装思路是「先取清单，再逐个拉文件」。清单必须在**不依赖
运行时代码**的前提下就能生成，所以由这个脚本扫描 src/ 目录产出：

    files.json  {
      "name": "...", "version": "...", "base": "<raw 地址>",
      "files": [ { "path": "play.lua", "size": 12345, "sha1": "..." }, ... ],
      "dirs": ["lib"],          # 需要预先创建的目录
      "entry": "play.lua"
    }

安装器拿到 files.json 后：
  1. 创建 dirs 里列出的目录
  2. 逐个 GET base/path，写入 /path
  3. 用 size 校验（CC 的 Lua 做 sha1 太慢，size 足够发现截断）

用法：
    python tools/gen_manifest.py                 # 写入 src/files.json
    python tools/gen_manifest.py --base https://raw.githubusercontent.com/u/r/main/src
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SRC_DIR = os.path.join(ROOT, "src")

DEFAULT_BASE = (
    "https://raw.githubusercontent.com/colorgarden/"
    "computer_craft_video_play_plus/main/src"
)
DEFAULT_VERSION = "2.0.0"

# 所有已知镜像。清单里的 base 只写主源（GitHub），
# 但额外记录 mirrors 字段供调试/文档使用。
# 注意：Gitea 的 raw 路径格式与 GitHub 不同，installer 会优先读清单的 base，
# 读不到时回落到「当前正在用的镜像」地址，所以镜像切换不会因清单写死而失效。
MIRRORS = {
    "github": DEFAULT_BASE,
    "liulikeji": (
        "https://git.liulikeji.cn/color_garden/"
        "computer_craft_video_play_plus/raw/branch/main/src"
    ),
}

# 这些文件由 installer 自己下载，不进清单（避免自举循环）
SKIP = {"installer.lua", "files.json"}

# 运行时才需要的支持库：installer 会把它们也拉下来
SUPPORT = [
    {
        "path": "speakerlib.lua",
        "url": "https://git.liulikeji.cn/xingluo/cc_speakerlib/raw/branch/main/speakerlib.lua",
    },
    {
        "path": "cc_big_http.lua",
        "url": "https://git.liulikeji.cn/xingluo/cc_big_http/raw/branch/main/cc_big_http.lua",
    },
]


def read_normalized(path: str) -> bytes:
    """按 LF 读取文件内容。

    为什么必须归一化：仓库的 .gitattributes 把 *.lua 设为 `text eol=lf`，
    所以**提交后**仓库里的文件一定是 LF；而 Windows 工作区里可能是 CRLF。
    如果直接按磁盘字节算 size/sha1，清单记录的就是 CRLF 版本，
    安装器拿到的却是 LF 版本，size 校验必然失败。
    历史上 logo.lua / play.lua 都踩过这个坑（差值恰好等于行数）。

    这里统一按 LF 计算，让清单描述「仓库里的字节」而不是「磁盘上的字节」。
    """
    with open(path, "rb") as fh:
        data = fh.read()
    return data.replace(b"\r\n", b"\n")


def scan(root: str):
    files, dirs = [], set()
    for name in sorted(os.listdir(root)):
        if name in SKIP:
            continue
        full = os.path.join(root, name)
        if not os.path.isfile(full):
            continue
        data = read_normalized(full)
        files.append({
            "path": name,
            "size": len(data),
            "sha1": hashlib.sha1(data).hexdigest(),
        })
    return files, sorted(dirs)


def main():
    ap = argparse.ArgumentParser(description="生成 installer.lua 的文件清单")
    ap.add_argument("--base", default=DEFAULT_BASE, help="src 目录的 raw 地址前缀")
    ap.add_argument("--version", default=DEFAULT_VERSION)
    ap.add_argument("--out", default=os.path.join(SRC_DIR, "files.json"))
    ap.add_argument("--name", default="computer_craft_video_play_plus")
    args = ap.parse_args()

    if not os.path.isdir(SRC_DIR):
        sys.exit(f"找不到 src 目录: {SRC_DIR}")

    files, dirs = scan(SRC_DIR)
    if not files:
        sys.exit("src 目录里没有文件")

    manifest = {
        "name": args.name,
        "version": args.version,
        "base": args.base.rstrip("/"),
        "entry": "play.lua",
        "files": files,
        "dirs": dirs,
        "support": SUPPORT,
        "total_bytes": sum(f["size"] for f in files),
    }

    with open(args.out, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(manifest, fh, ensure_ascii=False, indent=2)
        fh.write("\n")

    print(f"写入 {args.out}")
    print(f"  {len(files)} 个文件, {manifest['total_bytes']} 字节")
    for f in files:
        print(f"    {f['path']:22s} {f['size']:>8d}  {f['sha1'][:12]}")


if __name__ == "__main__":
    main()
