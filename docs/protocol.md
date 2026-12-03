# 协议与格式说明

本文说明 CC 端与静态资源之间的全部约定。没有后端 API，只有静态文件 + HTTP Range。

---

## 1. 容器格式

### 1.1 frames.idx

定长记录，**每帧 12 字节**，大端：

```
偏移  长度  字段
0     8     offset   uint64  该帧 PNG 在 frames.pak 中的起始字节
8     4     length   uint32  该帧 PNG 的字节长度
```

第 N 帧（1 起）的记录位于 `(N-1)*12` 处。

索引条数 = 已就绪帧数。CC 端通过 `Content-Length / 12` 得到总帧数，
因为 `Content-Length` 天然按字节返回，取整即可，不需要额外的元数据请求。

### 1.2 frames.pak

所有 PNG 首尾相接的裸字节流，无分隔符、无头部。

```
[PNG#1][PNG#2][PNG#3]...
```

帧边界完全由索引决定，因此 pak 本身不可自解析——这是有意的：
它让「读一批帧」退化成一次连续 `Range` 读，而不是 N 次随机读。

### 1.3 音频

DFPWM1a，48000 Hz，单声道，**6000 字节/秒**（1 bit/样本）。

| 文件 | 内容 |
| --- | --- |
| `audio.dfpwm` | 混音轨（左右相加） |
| `audio_left.dfpwm` | 左声道（源为单声道时复制主轨） |
| `audio_right.dfpwm` | 右声道（同上） |

定长编码是整套 seek / 流式播放的基础：

```
第 t 秒  ->  字节偏移 = floor(t * 6000)
播放 d 秒 ->  字节长度 = floor(d * 6000)
```

DFPWM 解码器有预测器状态，**必须连续读取**。所以窗口请求一律按顺序、
按整窗口推进，不能跳着取。

### 1.4 manifest.json

```json
{
  "version": 1,
  "name": "demo",
  "fps": 20,
  "width": 64,
  "height": 36,
  "pix_fmt": "pal8",
  "fit": "pad",
  "duration": 12.0,
  "frames": 240,
  "index_bytes": 2880,
  "pak_bytes": 452256,
  "frames_file": "frames",
  "audio": {
    "sample_rate": 48000,
    "bytes_per_second": 6000,
    "channels_source": 2,
    "tracks": {
      "mix": "audio.dfpwm",
      "left": "audio_left.dfpwm",
      "right": "audio_right.dfpwm"
    }
  }
}
```

CC 端只依赖 `fps` / `width` / `height` / `frames` / `duration` /
`frames_file` / `audio`。其余字段是给人看的。

---

## 2. HTTP 交互

### 2.1 取帧

一次取 N 帧（从第 F 帧开始）：

```http
GET /frames.idx HTTP/1.1
Range: bytes=(F-1)*12-((F-1)*12 + N*12 - 1)
```

```
HTTP/1.1 206 Partial Content
Content-Range: bytes 0-119/2880
Content-Length: 120
Accept-Ranges: bytes
```

解析出 N 条 `(offset, length)` 后，一次读数据：

```http
GET /frames.pak HTTP/1.1
Range: bytes=<第一条offset>-<最后一条offset+length-1>
```

所以 **N 帧 = 2 次请求**。逐帧取则需要 N 次（上游的 FramePack 是每 10 帧 1 次，
本方案在 N=10 时是 2 次，N=20 时仍是 2 次）。

### 2.2 取音频窗口

```http
GET /audio.dfpwm HTTP/1.1
Range: bytes=<t*6000>-<t*6000 + d*6000 - 1>
```

### 2.3 探测

`rangehttp.probe()` 发 `Range: bytes=0-0`，从响应判断：

| 响应 | 结论 |
| --- | --- |
| `206` + `Content-Range: bytes 0-0/TOTAL` | 支持 Range，总长 = TOTAL |
| `200` + `Content-Length: TOTAL` | 不支持 Range，只能整取 |
| `416` | 资源为空 |

### 2.4 服务端要求

必须正确实现：

| 项 | 要求 |
| --- | --- |
| `206 Partial Content` | 带正确的 `Content-Range` |
| `Accept-Ranges: bytes` | 探测依赖它 |
| `416` | 越界时返回，并带 `Content-Range: bytes */TOTAL` |
| `If-Range` | 失配时回退 200 全量 |
| `HEAD` | 不返回 body |
| 不压缩 | `.pak` / `.idx` / `.dfpwm` 必须原样传输 |

`Content-Encoding: gzip` 会让 Range 的字节位置失去意义，因此客户端一律发送
`Accept-Encoding: identity`，服务端也必须不压缩这些类型。

---

## 3. 客户端策略

### 3.1 批量

`BATCH_SIZE = 10`（与上游一致）。索引一次多读 256 条，减少后续索引请求。

### 3.2 预缓存

起播前抓 `min(fps*20, 剩余帧)` 帧，按 10 帧一批并发下载（`parallel.waitForAll`）。
与上游的「前 20 秒」策略一致。

### 3.3 边播缓冲

播放中维持 `当前帧 + fps*20` 的缓存窗口，缺哪批补哪批。缓存上限
`max(64, fps*20 + 20)` 帧，超出淘汰最早的。

### 3.4 追帧

每帧比较「理论帧号」与「当前帧号」：

```
理论 = floor(播放时钟 * fps) + 1
理论 > 当前 + 3  ->  跳到理论帧
```

播放时钟在 `range` 音频模式下取自音频（`已喂字节 / 6000`），
在 `speakerlib` / 静音模式下取自 `os.clock()`。

### 3.5 饥饿处理

连续 5 次取不到帧即判定饥饿，停止并提示降低 `-size`。

---

## 4. 与上游 FramePack 的差异

| 项 | 上游 | 本版 |
| --- | --- | --- |
| 容器 | `>I count` + `[>I len][data]...` | `.idx` 定长索引 + `.pak` 裸流 |
| 单位 | 每包 10 帧 | 每请求 N 帧（客户端决定） |
| 随机访问 | 只能按包 | 任意帧号 |
| 转码中可读 | 已生成的包 | 索引已有的帧（天然增量） |
| 音频 | 整条 | 窗口流式 |

上游的 FramePack 是把「计数 + 长度 + 数据」塞进一个包；本版把「长度」拆到独立
的定长索引里，于是索引可以整段缓存、数据可以连续读，两者都能用 Range 精确切片。

---

## 5. CC 端限制对照

| 限制 | 值 | 应对 |
| --- | --- | --- |
| 单次响应体 | 16 MiB | 窗口默认 512 KiB，上限 4 MiB；整文件走 `cc_big_http` |
| 并发 HTTP 请求 | 16 | 预缓存批次数受此约束 |
| `http.request` timeout | ≤ 60s | 默认 20s |
| 上传体 | 4 MiB | 本方案不需要上传 |
| `decodeImage` | 需传全部字节 | 每帧一次 `table.unpack`，是主要开销 |

`decodeImage` 的开销决定了可承受帧率。`renderer:benchmark()` 可在现场测量：
在 64×36 的 pal8 帧上，解码耗时通常远小于 1/20 秒；分辨率越高越吃紧，
这也是 `-size` 参数存在的意义。
