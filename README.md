# computer_craft_video_play_plus

CC:T 视频播放器 —— **纯 CC 端实现，用 HTTP Range 逐帧取画面、按窗口取音频**。

参考上游：

* 前端 <https://git.liulikeji.cn/xingluo/computer_craft_video_play>
* 后端 <https://git.liulikeji.cn/xingluo/GMapiServer>

本仓库**不保留后端**。上游那条「CC → Python 服务 → yt-dlp 下载 → ffmpeg 拆帧 →
轮询任务 → 打包下发」的链路被彻底拿掉，改成：

```
视频 ──pack.py（离线一次）──> 静态文件 ──HTTP Range──> CC 端解码播放
        manifest.json            (任意支持 Range 的服务器)
        frames.idx / frames.pak
        audio*.dfpwm
```

运行时不依赖任何 API，只要一个静态文件服务器。

---

## 为什么必须逐帧取

CC 的 Lua 没有 H.264/VP9 解码器，也没有 ffmpeg。能做的只有三件事：

| 环节 | 谁做 | 说明 |
| --- | --- | --- |
| 解 I/P/B 帧、抽帧 | **打包机**（PC） | ffmpeg 完整解码后输出独立帧 |
| 存帧和索引 | **静态服务器** | 任意支持 Range 的 HTTP 服务 |
| 取字节 | **CC** | `http` + Range |
| 解帧 | **CC** | DirectGPU（Java 侧 STBImage）/ tm_gpu（Lua 传字节） |
| 播音频 | **CC** | `cc.audio.dfpwm` / `speakerlib` |

**CC 上不跑 ffmpeg。** 视频解码发生在打包阶段，运行时 CC 只取已经解好的独立帧。

### 为什么必须逐帧

CC 的 Lua 没有 H.264/VP9 解码器，也没有 ffmpeg。能做的只有：

| CC 能解的 | CC 不能解的 |
| --- | --- |
| JPEG / PNG（图形外设内置 STBImage） | H.264 / H.265 / AV1 / VP9 |
| DFPWM（`cc.audio.dfpwm`） | AAC / MP3 / Opus |

所以「转码」只能在打包阶段完成，运行时是「按需取已经转好的帧」。

**关键点**：PNG 和 JPEG 每帧自包含，没有跨帧参考。所以索引表里的 `(offset, length)`
可以任意跳读，seek 到第 5000 帧和读第 1 帧成本一样。如果保留码流，B 帧的双向预测
会让随机访问退化成「必须从头解码到这个 GOP」，CC 的算力做不到。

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

### 1. 打包

```bash
python tools/pack.py video.mp4 -o out --fps 20 --width 64 --height 36
```

参数：

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `--format` | `jpg` | `jpg` 给 DirectGPU（推荐）/ `png` 给 tm_gpu |
| `--jpeg-quality` | 5 | JPEG 质量 2(最好)–31(最差) |
| `--fps` | 20 | 抽帧帧率 |
| `--width` / `--height` | 64 / 36 | 目标分辨率（应对齐显示像素尺寸） |
| `--pix-fmt` | `pal8` | 仅 `--format png`：`pal8` 省带宽 / `rgb24` 高彩 |
| `--fit` | `pad` | `pad` 补边 / `fit` 等比 / `stretch` 拉伸 |
| `--audio` | `stereo` | `none` / `mono` / `stereo` |
| `--page` | 1 | B 站分 P 序号 |
| `--prefer-height` | 360 | B 站优先清晰度高度 |

输入支持**本地文件**、**http(s) URL**、**B 站地址**。下载按 yt-dlp 的思路实现：
先探测、支持断点续传、校验 `Content-Range`、分块写入、失败重试。

B 站地址会自动解析成 dash 直链（音视频分离，分别下载后各自转码）：

```bash
python tools/pack.py "https://www.bilibili.com/video/BV1xx411c7mD" -o out
python tools/pack.py BV1xx411c7mD -o out --page 2 --prefer-height 480
python tools/pack.py "https://www.bilibili.com/bangumi/play/ep21495" -o out
```

| 参数 | 说明 |
| --- | --- |
| `--page` | 分 P 序号（默认 1） |
| `--prefer-height` | 优先清晰度高度（默认 360，未登录通常最高 480） |

### 2. 起静态服务

```bash
python tools/serve.py out --port 8080
```

`serve.py` 是**严格实现 RFC 7233** 的静态服务器：206 / `Content-Range` / `Accept-Ranges` /
416 / `If-Range` / HEAD 全部正确。用 nginx、Caddy、GitHub Pages 等任何支持 Range 的
服务器也一样，只要不压缩 `.pak` / `.idx` / `.dfpwm`。

### 3. CC 端安装

推荐用在线安装器：

```bash
wget https://raw.githubusercontent.com/colorgarden/computer_craft_video_play_plus/main/src/installer.lua
installer
```

安装器会：取 `files.json` 清单 → 逐个下载文件 → 按 `size` 校验 → 打印入口命令。

```
installer                        安装到当前目录
installer <目标目录>              安装到指定目录
installer -base <url>            自定义清单目录
installer -verify                sha1 强校验（较慢）
installer -force                 覆盖已存在文件
installer -list                  只打印清单
installer -no-support            不装 speakerlib / cc_big_http
```

也支持从本地仓库直接安装：`installer -base http://192.168.1.10:8080/src`

### 4. 播放

```bash
play http://192.168.1.10:8080/                                   # 静态包
play "https://www.bilibili.com/video/BV1xx411c7mD" -debug         # B 站直连
play http://192.168.1.10:8080/ -audio range -t 30                 # 从 30 秒起
```

首次运行会自动下载支持库：

* `speakerlib.lua` ← `https://git.liulikeji.cn/xingluo/cc_speakerlib/raw/branch/main/speakerlib.lua`
* `cc_big_http.lua` ← `https://git.liulikeji.cn/xingluo/cc_big_http/raw/branch/main/cc_big_http.lua`

---

## 参数

与上游保持一致，另加 `-backend` / `-t` / `-audio` / `-loop`：

| 参数 | 说明 |
| --- | --- |
| `-debug` | 帧进度 / FPS / 渲染耗时 / 分辨率 / ID |
| `-backend <kind>` | `directgpu`（默认）/ `tmgpu` |
| `-res <N>` | DirectGPU 分辨率倍率（0=自动） |
| `-auto` | 按 640×360 目标自动选 GPU Size（tm_gpu） |
| `-h` / `-high` | `rgb24` 高彩（tm_gpu，默认 `pal8`） |
| `-size <N>` | GPU Size，16–64（tm_gpu） |
| `-gpu <id>` | 指定外设 |
| `-t <sec>` | 从第 N 秒开始 |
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
* 预缓存前 20 秒、每批 10 帧、并发下载
* 边播边缓冲（保持当前帧后 20 秒窗口）
* 追帧：偏差 > 3 帧直接跳
* debug 指标格式 `帧/总数 A:FPS(ms) L:ms 分辨率 Size`
* `speaker_groups.cfg` 扬声器分组
* 失败写 `error.log`、结尾打印可重播命令

改变：

| 项 | 上游 | 本版 |
| --- | --- | --- |
| 数据来源 | Python 后端 API | 静态文件 + HTTP Range |
| 取帧 | `POST /api/framepack` 10 帧一包 | 2 次 Range（索引 + 连续数据） |
| 音频 | 整条下载 | 窗口流式（`range` 模式）或 speakerlib |
| 起播条件 | 等后端转码 | 等第一批 Range（毫秒级） |
| 服务端依赖 | Flask + ffmpeg + yt-dlp | 任意静态服务器 |

---

## 目录

```
src/
  installer.lua    在线安装器（读 files.json 清单逐个下载）
  files.json       文件清单（gen_manifest.py 生成，含 size / sha1）
  play.lua         主程序（参数、协程编排、HUD）
  bilibili.lua     B 站直链解析（wbi 签名 / playurl / dash 选流）
  md5.lua          纯 Lua MD5（wbi 签名需要，CC 无内置）
  rangehttp.lua    HTTP Range 客户端（16MiB 回退 cc_big_http）
  framesource.lua  索引解析 + 批量取帧 + 缓存淘汰
  audiosource.lua  DFPWM 字节窗口 + 流式播放器（音频主时钟）
  renderer.lua     tm_gpu 封装（decodeImage / drawImage / sync）
  util.lua         字节序、格式化等
  logo.lua         上游 logo 动画
tools/
  pack.py          离线打包（下载 + 抽帧 + 音频 + 索引，支持 B 站）
  bilibili.py      B 站解析的 Python 侧实现（打包时用）
  serve.py         严格 Range 静态服务器
  gen_manifest.py  扫描 src/ 生成 files.json
tests/
  run_lua_tests.lua      模块单测（60 项）
  run_play_test.lua      play.lua 全流程（28 项）
  run_bili_test.lua      B 站解析（56 项）
  run_installer_test.lua 安装器（39 项）
  mock_cc.lua            模拟 http/fs/peripheral/dfpwm/定时器
  e2e.py                 端到端（打包 + 服务 + 模拟 CC 取数，51 项）
  installer_e2e.py       清单与真实文件一致性（18 项）
docs/
  protocol.md      容器格式与 Range 协议细节
```

---

## 测试

```bash
lua tests/run_lua_tests.lua         # 60 项，模块级
lua tests/run_play_test.lua         # 28 项，play.lua 全流程
lua tests/run_bili_test.lua         # 56 项，B 站解析
lua tests/run_installer_test.lua    # 39 项，安装器
python tests/e2e.py                 # 51 项，真实 HTTP + 真实 ffmpeg
python tests/installer_e2e.py       # 18 项，清单一致性
```

`e2e.py` 会验证：索引 12 字节对齐、offset 首尾相接、每帧以 IEND 结尾、
Pillow 可解码、尺寸正确、Range 语义（206/416/If-Range/HEAD/后缀区间）、
路径穿越被拒、以及「120 帧只用 24 次请求」的批量效果。

`installer_e2e.py` 会验证：清单条目与磁盘一致、size/sha1 全部匹配、
按清单逐个 HTTP 取回后字节相同、依赖闭合（`bilibili.lua` 依赖 `md5.lua` 等）、
support 与主清单不重叠。

## 发版流程

改了 `src/` 里的文件后，必须重新生成清单，否则安装器会拿到旧 size 而拒绝更新：

```bash
python tools/gen_manifest.py    # 重写 src/files.json
git add -A && git commit -m "..." && git push
```

---

## 环境要求

* CC:Tweaked
* **DirectGPU**（推荐）或 **Tom's Peripherals**（`tm_gpu`），二选一 + 显示器
* 扬声器（可选）
* 打包机：Python 3.8+、ffmpeg

## License

GPL-2.0，与上游一致。DirectGPU 本体为 ARR，本仓库不包含其代码，只调用其外设 API。
