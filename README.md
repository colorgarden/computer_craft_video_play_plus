# computer_craft_video_play_plus

在 Minecraft 的 **CC:Tweaked** 电脑上播放视频。画面通过 **HTTP Range 逐帧拉取**，
音频按字节窗口流式播放，后端用 ffmpeg 转码并支持多客户端共享同一份产物。

两半分开维护：

| 部分 | 位置 | 说明 |
| --- | --- | --- |
| **客户端**（Lua） | 本分支 `src/` | CC 上运行，取帧 / 解码 / 渲染 / 播放音频 |
| **后端**（Go） | [`server` 分支](https://github.com/colorgarden/computer_craft_video_play_plus/tree/server) | ffmpeg 转码 + Range 服务，多客户端复用 |

```
视频/URL ──ccvp 后端（ffmpeg）──> frames.idx + frames.pak + audio*.dfpwm
                                          │
                                   HTTP Range（206）
                                          │
        CC ── 取字节 ──> DirectGPU/tm_gpu 解 JPEG/PNG ──> 屏幕
             └──────> cc.audio.dfpwm / speakerlib ──> 扬声器
```

**CC 上不跑 ffmpeg，也不解 H.264。** 视频解码在后端完成，CC 只取已经解好的独立帧。

两种用法：

| 方式 | 适合 | 需要常驻进程 |
| --- | --- | --- |
| **ccvp 服务**（推荐） | 多客户端、边转边播、B 站 | 是（Go 单文件） |
| **离线打包** | 一次性、纯静态托管 | 否（`pack.py` 或 `ccvp pack`） |

---

## 架构

| 环节 | 谁做 | 说明 |
| --- | --- | --- |
| 解 I/P/B 帧、抽帧、转 DFPWM | **后端**（Go + ffmpeg） | ffmpeg 完整解码后输出独立帧 |
| 存帧和索引 | **后端** | 定长索引 + 连续流 |
| 按需取字节 | **CC** | `http` + RFC 7233 Range |
| 解帧 | **CC** | DirectGPU（Java 侧 STBImage）/ tm_gpu |
| 播音频 | **CC** | `cc.audio.dfpwm` / `speakerlib` |

### 和上游的关系

本项目的思路来自这两个上游仓库，但**不依赖它们运行**：

* 前端 <https://git.liulikeji.cn/xingluo/computer_craft_video_play>
* 后端 <https://git.liulikeji.cn/xingluo/GMapiServer>

上游是「CC → Python 服务 → yt-dlp 下载 → ffmpeg 拆帧 → 轮询任务 → 打包下发」。
本版把后端换成 Go（`server` 分支），数据通道从「任务 + 打包下发」换成
「静态资源 + 标准 HTTP Range」，客户端语义保持与上游一致。

### 为什么必须逐帧

CC 的 Lua 没有 H.264/VP9 解码器，也没有 ffmpeg。能做的只有：

| CC 能解的 | CC 不能解的 |
| --- | --- |
| JPEG / PNG（图形外设内置 STBImage） | H.264 / H.265 / AV1 / VP9 |
| DFPWM（`cc.audio.dfpwm`） | AAC / MP3 / Opus |

**关键点**：JPEG/PNG 每帧自包含，没有跨帧参考。所以索引表里的 `(offset, length)`
可以任意跳读，seek 到第 5000 帧和读第 1 帧成本一样。如果保留码流，B 帧的双向预测
会让随机访问退化成「必须从头解码到这个 GOP」，CC 的算力做不到。

实测 B 站 AVC 360P 的 GOP 结构：**IDR 间隔 125 帧**，每 GOP 内 1 个 I 帧 + 124 个
P/B 帧，帧间强依赖——这就是为什么不能在 CC 端解。

所以「转码」只能在**后端**完成，运行时 CC 是「按需取已经转好的帧」。

---

## 图形后端

自动探测，DirectGPU 优先：

| 后端 | 帧格式 | 解码在哪 | 每帧开销 |
| --- | --- | --- | --- |
| **DirectGPU** | JPEG | Java（STBImage） | Lua 只传二进制串，零像素搬运 |
| tm_gpu | PNG | Java（STBImage） | Lua 要把字节展开成数字表，装箱成本高 |

DirectGPU（[tiktop101/CC-DirectGPU-Mod](https://github.com/tiktop101/CC-DirectGPU-Mod)）
是视频场景的首选：`loadJPEGRegion(displayId, data, x, y, w, h)` 直接吃二进制，
Lua 完全不碰像素。tm_gpu 需要 `decodeImage(table.unpack(bytes))`，每帧都要
在 Lua 里过一遍所有字节。

打包时用 `--format jpg` 对齐 DirectGPU，`--format png` 对齐 tm_gpu。两者不匹配
`play.lua` 会告警（DirectGPU 能吃 PNG，但代价高得多）。

---

## 数据格式

| 文件 | 内容 |
| --- | --- |
| `manifest.json` | fps / 宽高 / 帧数 / 时长 / 帧格式 / 音轨信息 |
| `frames.idx` | 每帧 12 字节，大端 `offset u64` + `length u32` |
| `frames.pak` | 所有帧首尾相接的裸字节流（JPEG 或 PNG） |
| `audio.dfpwm` | 混音轨，6000 字节/秒 |
| `audio_left.dfpwm` | 左声道 |
| `audio_right.dfpwm` | 右声道 |

**为什么要索引**：JPEG 和 PNG 都是变长压缩，帧号无法直接算字节偏移。索引把它变成
定长查表，于是「一批 N 帧」只需 2 次 Range 请求（1 次索引 + 1 次连续数据），
而不是 N 次。

---

## 快速开始

### 方式 A：ccvp 服务（推荐，支持多客户端）

#### 1. 编译并启动

```bash
cd server
go build -o ccvp ./cmd/ccvp
./ccvp serve -addr :8080 -data ./data
```

单文件二进制，无运行时依赖。交叉编译：

```bash
GOOS=linux GOARCH=amd64 go build -o ccvp-linux ./cmd/ccvp
```

#### 2. CC 端直接播放

语义与上游一致：**第一个参数永远是视频源或 task_id**，后端地址只来自 `-server`。

```bash
play <视频URL>                 # 交给后端转码后播放
play <task_id>                 # 播放已有任务（上游行为）
play <静态包目录>               # 无后端时的退路，读该目录的 manifest.json
```

```bash
# 播放任意视频地址
play http://example.com/video.mp4 -server http://colorgarden.top:8437

# 播放服务端本地已有的源
play http://colorgarden.top:8437/sources/demo.mp4

# 播放已有任务（不重新转码）
play a87dc1002 -server http://colorgarden.top:8437

# B 站（CC 端解析直链，后端转码）
play "https://www.bilibili.com/video/BV1xx411c7mD" -server http://colorgarden.top:8437
```

`-server` 省略时用内置默认值 `http://colorgarden.top:8437`。

**输入判定是确定的，不靠猜测**：

| 输入形态 | 判定为 |
| --- | --- |
| 6–16 位十六进制 | `task_id` |
| B 站地址（BV/av/ep/ss/md） | 视频源（先解析直链） |
| 其它 URL 且 `<url>/manifest.json` 可解析 | 静态包目录 |
| 其它 URL | 视频源 |
| 本地路径 | 静态包目录 |

把后端地址本身当视频源会明确报错，而不是让后端去下载自己：

```
That URL is the backend itself: http://colorgarden.top:8437
Pass a video URL instead, e.g.:
  play http://example.com/video.mp4 -server http://colorgarden.top:8437
```

**多个 CC 同时请求同一个视频时，后端只跑一次 ffmpeg**，所有客户端读同一份产物。

#### 服务参数

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `-addr` | `:8080` | 监听地址 |
| `-data` | `./data` | 产物根目录 |
| `-ttl` | `2h` | 任务保留时长 |
| `-max-jobs` | 64 | 任务上限 |
| `-max-range` | 8 MiB | 单次 Range 上限 |
| `-ffmpeg` / `-ffprobe` | PATH | 可执行文件路径 |
| `-verbose` | 关 | 打印每个请求 |

详见 [`server` 分支的 README](https://github.com/colorgarden/computer_craft_video_play_plus/blob/server/README.md)。

---

### 方式 B：离线打包 + 静态托管

#### 1. 打包

```bash
./ccvp pack video.mp4 -o out            # Go 版
python tools/pack.py video.mp4 -o out   # Python 版（等价）
```

| 参数（Go / Python） | 默认 | 说明 |
| --- | --- | --- |
| `-format` / `--format` | `jpg` | `jpg` 给 DirectGPU（推荐）/ `png` 给 tm_gpu |
| `-q` / `--jpeg-quality` | 5 | JPEG 质量 2(最好)–31(最差) |
| `-fps` / `--fps` | 20 | 抽帧帧率 |
| `-w` `-h` / `--width` `--height` | 64 / 36 | 目标分辨率（应对齐显示像素尺寸） |
| `-pix-fmt` / `--pix-fmt` | `pal8` | 仅 png：`pal8` 省带宽 / `rgb24` 高彩 |
| `-fit` / `--fit` | `pad` | `pad` 补边 / `fit` 等比 / `stretch` 拉伸 |
| `-no-audio` / `--audio none` | 转音频 | 不转音频 |

#### 2. 起静态服务

```bash
python tools/serve.py out --port 8080
```

`serve.py` 是**严格实现 RFC 7233** 的静态服务器：206 / `Content-Range` / `Accept-Ranges` /
416 / `If-Range` / HEAD 全部正确。用 nginx、Caddy、GitHub Pages 等任何支持 Range 的
服务器也一样，只要不压缩 `.pak` / `.idx` / `.dfpwm`。

---

## CC 端安装

用 `wget run` 直接执行安装器（不需要先下载再运行）：

```bash
wget run https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/main/src/installer.lua
```

装到指定目录时，后面的参数会传给脚本：

```bash
wget run https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/main/src/installer.lua apps/ccvp
```

安装器会：按镜像顺序取 `files.json` → 逐个下载文件 → 按 `size` 校验 → 打印入口命令。

```
installer                        安装到当前目录
installer <目标目录>              安装到指定目录
installer -mirror <n>            指定镜像（1=github, 2=liulikeji，或名字）
installer -base <url>            自定义清单目录
installer -verify                sha1 强校验（较慢）
installer -force                 覆盖已存在文件
installer -list                  只打印清单
installer -no-support            不装 speakerlib / cc_big_http
```

#### 镜像源

安装器内置两个镜像，**自动按顺序尝试，第一个成功的就用**：

| 序号 | 名字 | 地址 |
| --- | --- | --- |
| 1 | `github` | `raw.githubusercontent.com/colorgarden/computer_craft_video_play_plus/main/src` |
| 2 | `liulikeji` | `git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/main/src` |

```bash
installer -mirror 2        # 强制走国内镜像
installer -mirror liulikeji
```

**为什么不能硬编码 base**：GitHub 的 raw 路径是 `.../main/src`，Gitea 是
`.../raw/branch/main/src`，两者格式不同。安装器读取清单里的 `base` 字段，
但**只在该字段与当前镜像同源时才采用**；跨主机时改用当前镜像地址，
否则走 Gitea 装却从 GitHub 拉文件，镜像就白搭了。

从本地/局域网安装：

```bash
installer -base http://192.168.1.10:8080/src
```

---

## 播放

语义与上游一致，第一个参数是视频源 / task_id / 静态包目录：

```bash
play http://example.com/video.mp4 -server http://srv:8437   # 后端转码任意视频
play a87dc1002 -server http://srv:8437                      # 播放已有任务
play http://srv/demo/                                        # 静态包目录
play http://srv/demo/ -audio range -t 30                     # 从 30 秒起
```

首次运行会自动下载支持库：

* `speakerlib.lua` ← `https://git.liulikeji.cn/xingluo/cc_speakerlib/raw/branch/main/speakerlib.lua`
* `cc_big_http.lua` ← `https://git.liulikeji.cn/xingluo/cc_big_http/raw/branch/main/cc_big_http.lua`

---

## 参数

与上游保持一致，另加 `-backend` / `-t` / `-audio` / `-loop`：

| 参数 | 说明 |
| --- | --- |
| `-server <url>` | ccvp 后端地址，默认 `http://colorgarden.top:8437` |
| `-debug` | 帧进度 / FPS / 渲染耗时 / 分辨率 / ID |
| `-backend <kind>` | `directgpu`（默认）/ `tmgpu` |
| `-res <N>` | DirectGPU 分辨率倍率（0=自动） |
| `-auto` | 按 640×360 目标自动选 GPU Size（tm_gpu） |
| `-h` / `-high` | `rgb24` 高彩（tm_gpu，默认 `pal8`） |
| `-size <N>` | GPU Size，16–64（tm_gpu） |
| `-gpu <id>` | 指定外设 |
| `-t <sec>` | 从第 N 秒开始 |
| `-fps <N>` | 请求后端打包的帧率，默认 20 |
| `-batch <N>` | 单次 Range 取帧数，默认 10 |
| `-audio <mode>` | `speakerlib`（默认）/ `range` / `off` |
| `-page <N>` | B 站分 P 序号 |
| `-height <N>` | B 站优先清晰度高度 |
| `-loop` | 循环播放 |

---

## B 站直链解析

`src/bilibili.lua` 移植自 yt-dlp 的 `extractor/bilibili.py`，在 CC 端完成：

| 步骤 | 对应 yt-dlp |
| --- | --- |
| URL 解析（BV / av / ep / ss / md / festival） | `_VALID_URL` |
| 页面直取 `__INITIAL_STATE__` / `__playinfo__` | `_search_json` |
| 分 P 列表 | `x/player/pagelist` |
| wbi 签名 | `_get_wbi_key` + `_sign_wbi` |
| 播放信息 | `x/player/wbi/playurl?fnval=4048` |
| 取流 | `extract_formats` |
| 番剧 | `BiliBiliBangumiIE._real_extract` |

**wbi 签名需要 md5，而 CC 没有内置**，所以 `src/md5.lua` 自带一份纯 Lua 实现
（已通过 RFC 1321 全部测试向量）。

几个 CC 特有的约束：

* 取流必须带 `Referer: https://www.bilibili.com/`，否则 CDN 403
* `os.time()` 在 CC 里是世界时间，签名用 `os.epoch("utc")/1000`
* `__INITIAL_STATE__` 是 JS 对象字面量（裸 key、`undefined`、尾逗号），需要容错解析
* 不做登录，未登录清晰度上限通常 480P

### `play <bilibili-url>` 的行为

CC 端解析出 dash 直链后，**交给 ccvp 后端转码**，然后正常播放：

```bash
play "https://www.bilibili.com/video/BV1xx411c7mD" -server http://colorgarden.top:8437
```

```
Detected Bilibili URL: https://www.bilibili.com/video/BV1xx411c7mD
Resolving direct stream URLs (wbi signed)...
  标题  480P  852x480
Requesting job: 64x36 @20fps jpg
Job 68eee8001
Ready: 47/100 frames
Stream base: http://colorgarden.top:8437/stream/68eee8001
```

没有 `-server` 时用内置默认后端；若默认后端不可达会明确报错，不会静默失败。

**为什么必须经过后端**：B 站 dash 是 H.264（`avc1`）或 HEVC（`hev1`）+ AAC，
CC 没有任何视频解码器。实测 GOP 结构是 IDR 间隔 125 帧，帧间强依赖，
不可能在 CC 的 Lua 里实时解码。

离线路径同样可用：

```bash
python tools/pack.py "https://www.bilibili.com/video/BV1xx411c7mD" -o out --format jpg
python tools/serve.py out --port 8080
# CC 里：
play http://192.168.1.10:8080/demo/
```

| 参数 | 说明 |
| --- | --- |
| `--page` | 分 P 序号（默认 1） |
| `--prefer-height` | 优先清晰度高度（默认 360，未登录通常最高 480） |

---

## 音频三种模式

| 模式 | 主时钟 | 特点 |
| --- | --- | --- |
| `speakerlib`（默认） | 本地时钟 | 复用上游播放库：独立 tab、扬声器分组、音量、UI、seek |
| `range` | 音频 | 内置流式播放器，音频按字节窗口拉取并充当主时钟，真正音画同步，内存恒定 |
| `off` | 本地时钟 | 静音 |

`range` 模式的关键在于 **DFPWM 是定长编码**：第 t 秒 = 第 `t*6000` 字节。
所以 seek 就是换 offset，内存只占一个窗口（默认 2 秒 = 12KB），长视频不会撑爆 CC 内存。

---

## 与上游的行为对照

保留：

* logo 动画
* 预缓存前 20 秒、每批 10 帧
* 边播边缓冲（保持当前帧后 20 秒窗口）
* 追帧：偏差 > 3 帧直接跳
* debug 指标格式
* `speaker_groups.cfg` 扬声器分组
* 结尾打印可重播命令

改变：

| 项 | 上游 | 本版 |
| --- | --- | --- |
| 后端 | Python Flask | Go（`server` 分支） |
| 数据通道 | 任务轮询 + `POST /api/framepack` | 静态资源 + 标准 HTTP Range |
| 取帧 | 10 帧一包（后端打包） | 2 次 Range（索引 + 连续数据） |
| 预缓存 | 40 批并发下载 | **串行** + 每秒进度 + 3 MiB 字节预算 |
| 音频 | 整条下载 | 窗口流式（`range` 模式）或 speakerlib |
| 起播条件 | 等整段转码 | 等首批帧就绪（边转边播） |
| 多客户端 | 每个客户端独立任务 | 签名去重，共用一份产物 |
| 图形后端 | 仅 tm_gpu | DirectGPU（JPEG）/ tm_gpu（PNG） |

### 为什么预缓存必须串行

CC 的 `http.get` 内部是：

```lua
while true do
    local ev, url, h = os.pullEvent()
    if ev == "http_success" and url == _url then return h end
    -- 其它事件全部丢弃
end
```

两个协程同时调用时，A 会吃掉 B 的 `http_success`，B 永久阻塞。
所以 `rangehttp.lua` 用全局锁把每个请求串行化（`_G` 存锁，
防止 `dofile`/`require` 产生多份实例）。

串行不等于慢：每批只有 2 个请求，服务端实测 46–72 ms/请求。

---

## 目录

```
src/
  installer.lua    在线安装器（读 files.json 清单逐个下载）
  files.json       文件清单（gen_manifest.py 生成，含 size / sha1）
  play.lua         主程序（参数、输入判定、协程编排、HUD）
  bilibili.lua     B 站直链解析（wbi 签名 / playurl / dash 选流）
  md5.lua          纯 Lua MD5（wbi 签名需要，CC 无内置）
  rangehttp.lua    HTTP Range 客户端（全局锁串行化 + 16MiB 回退 cc_big_http）
  framesource.lua  索引解析 + 批量取帧 + 缓存淘汰
  audiosource.lua  DFPWM 字节窗口 + 流式播放器（音频主时钟）
  renderer.lua     渲染后端抽象（DirectGPU / tm_gpu）
  util.lua         字节序、格式化等
  logo.lua         上游 logo 动画
tools/
  pack.py          离线打包（下载 + 抽帧 + 音频 + 索引，支持 B 站）
  bilibili.py      B 站解析的 Python 侧实现（打包时用）
  serve.py         严格 Range 静态服务器
  gen_manifest.py  扫描 src/ 生成 files.json
server/            后端源码快照（实际开发在 server 分支）
tests/
  run_lua_tests.lua      模块单测（85 项）
  run_play_test.lua      play.lua 全流程（56 项）
  run_bili_test.lua      B 站解析（56 项）
  run_installer_test.lua 安装器 + 镜像源（63 项）
  mock_cc.lua            模拟 http/fs/peripheral/dfpwm/定时器
  e2e.py                 端到端（打包 + 服务 + 模拟 CC 取数，51 项）
  installer_e2e.py       清单与真实文件一致性（18 项）
docs/
  protocol.md      容器格式与 Range 协议细节
```

---

## 测试

```bash
lua tests/run_lua_tests.lua         # 85 项，模块级
lua tests/run_play_test.lua         # 56 项，play.lua 全流程
lua tests/run_bili_test.lua         # 56 项，B 站解析
lua tests/run_installer_test.lua    # 63 项，安装器 + 镜像
python tests/e2e.py                 # 51 项，真实 HTTP + 真实 ffmpeg
python tests/installer_e2e.py       # 18 项，清单一致性
```

`run_lua_tests.lua` 里有两项专门防止复现已修的两个真机 bug：

* `http.request` 返回 `true`（异步语义）——防止把布尔当 handle
* 并发调用 `http.get` 必须报错——CC 会丢弃对方的 `http_success`，
  所以所有请求都要串行化

`e2e.py` 会验证：索引 12 字节对齐、offset 首尾相接、每帧以 SOI/EOI（JPEG）
或 IEND（PNG）结尾、Pillow 可解码、尺寸正确、Range 语义
（206/416/If-Range/HEAD/后缀区间）、路径穿越被拒、以及批量取帧的请求数。

`installer_e2e.py` 会验证：清单条目与磁盘一致、size/sha1 全部匹配、
按清单逐个 HTTP 取回后字节相同、依赖闭合（`bilibili.lua` 依赖 `md5.lua` 等）、
support 与主清单不重叠。

## 发版流程

改了 `src/` 里的文件后，必须重新生成清单，否则安装器会拿到旧 size 而拒绝更新：

```bash
python tools/gen_manifest.py    # 重写 src/files.json
git add -A && git commit -m "..." && git push
```

后端改动在 `server` 分支：

```bash
git checkout server
# 改代码、跑 go test ./...
git add -A && git commit && git push origin server
git push "https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus.git" HEAD:server
```

---

## 环境要求

**CC 端**

* CC:Tweaked
* **DirectGPU**（推荐，JPEG 在 Java 侧解码）或 **Tom's Peripherals**（`tm_gpu`），
  二选一 + 显示器
* 扬声器（可选）

**后端 / 打包**

* Go 1.22+（编译后端）
* ffmpeg / ffprobe
* yt-dlp（可选，直链探测失败时兜底）
* Python 3.8+（仅在用 `tools/pack.py` 离线打包时需要）

## License

GPL-2.0，与上游一致。DirectGPU 本体为 ARR，本仓库不包含其代码，只调用其外设 API。
