# ccvp server

Go 重写的后端，替代 `tools/pack.py` + `tools/serve.py`。

一个进程同时做两件事：**打包**（ffmpeg 转帧 + DFPWM）和**服务**（RFC 7233 Range），
支持多个 CC 客户端同时连接同一份产物。

---

## 为什么用 Go

| 维度 | Python 版 | Go 版 |
| --- | --- | --- |
| 并发模型 | Flask + 线程，GIL 下 Range 请求互相争抢 | 每请求一个 goroutine，无 GIL |
| 二进制分发 | 需要 Python + 依赖 | 单文件，无运行时依赖 |
| 边转边播 | 需要自己管临时文件与锁 | `store.Writer` 顺序保证，读端无锁 |
| 多客户端 | 每客户端独立任务会重复跑 ffmpeg | 签名去重，N 个客户端共享一份产物 |

实测（本机，64×36 JPEG，100 帧）：**16 客户端 × 20 轮 = 320 次 Range 往返，
0.62 秒完成，约 1000 req/s**，单请求 0.5–1 ms。

---

## 快速开始

### 编译

```bash
cd server
go build -o ccvp ./cmd/ccvp
```

交叉编译：

```bash
GOOS=linux   GOARCH=amd64 go build -o ccvp-linux   ./cmd/ccvp
GOOS=windows GOARCH=amd64 go build -o ccvp.exe     ./cmd/ccvp
GOOS=darwin  GOARCH=arm64 go build -o ccvp-mac     ./cmd/ccvp
```

### 启动服务

```bash
./ccvp serve -addr :8080 -data ./data
```

```
-addr :8080           监听地址
-data ./data          产物根目录
-ttl 2h               任务保留时长
-max-jobs 64          同时保留的任务上限
-max-range 8388608    单次 Range 上限（0=不限）
-ffmpeg ffmpeg        ffmpeg 路径（默认从 PATH 找）
-ffprobe ffprobe
-cors                 开启 CORS（默认开）
-verbose              打印每个请求
```

### 命令行打包（不启动服务）

```bash
./ccvp pack video.mp4 -o out
./ccvp pack video.mp4 -o out -w 128 -h 72 -fps 30 -format png
```

---

## API

### 创建任务

```http
POST /api/jobs
Content-Type: application/json

{
  "video_url": "https://example.com/video.mp4",
  "w": 64, "h": 36,
  "fps": 20,
  "format": "jpg",
  "audio": true
}
```

响应：

```json
{
  "status": "success",
  "job_id": "68eee8001",
  "status_url": "http://host/api/jobs/68eee8001",
  "index_url": "http://host/stream/68eee8001/frames.idx",
  "pak_url":   "http://host/stream/68eee8001/frames.pak",
  "format": "jpg",
  "cache_hit": false,
  "progress": { "frames_total": 100, ... }
}
```

**状态码语义**：

| 码 | 含义 |
| --- | --- |
| `202 Accepted` | 新建任务，转码已开始 |
| `200 OK` | 命中已有任务（`cache_hit: true`），直接复用 |

### 查询进度

```http
GET /api/jobs/{id}
```

```json
{
  "job_id": "68eee8001",
  "status": "running",
  "frames_ready": 47,
  "index_bytes": 564,
  "pak_bytes": 54210,
  "format": "jpg",
  "width": 64, "height": 36, "fps": 20,
  "progress": {
    "frames_done": 47,
    "frames_total": 100,
    "stage": "video",
    "fps": 312.5
  }
}
```

`frames_ready` 是**当前已可读的帧数**——转码进行中就能读，不用等完成。
这是 `store.Writer` 的顺序保证：先写 pak 并 Sync，再写 idx，所以 idx 中
可见的记录其数据必然完整。

### Range 流

```http
GET /stream/{id}/frames.idx      # 12 字节/帧，offset u64 + length u32
GET /stream/{id}/frames.pak      # 帧数据
GET /stream/{id}/audio.dfpwm     # DFPWM 混音轨，6000 字节/秒
GET /stream/{id}/audio_left.dfpwm
GET /stream/{id}/audio_right.dfpwm
```

标准 RFC 7233：

```http
Range: bytes=0-11
→ 206 Partial Content
  Content-Range: bytes 0-11/1200
  Accept-Ranges: bytes
```

| 情形 | 响应 |
| --- | --- |
| 无 Range | 200 + 全量 |
| 单区间 | 206 + `Content-Range` |
| 后缀 `bytes=-12` | 206 |
| 越界 | 416 + `Content-Range: bytes */TOTAL` |
| `If-Range` 失配 | 200 全量 |
| HEAD | 200，无 body |

### 便捷帧包

```http
GET /api/frames?job={id}&start=1&count=5
```

二进制格式（大端）：

```
magic   4s   "CCVP"
ver     u8   1
rsv     u8   0
joblen  u8
job     ...
first   u32
count   u32
then count * (u32 length + bytes)
```

---

## 多客户端设计

### 1. 任务复用

`signature()` 对「影响产物内容的参数」做 SHA-256：

```
video_url | w | h | fps | format | jpeg_quality | pix_fmt | fit | audio
```

同样的签名只跑一次 ffmpeg。第 2..N 个客户端拿到同一个 `job_id`，
读同一份 `frames.idx` / `frames.pak`。

**注意**：`OutDir`（含 job id）不参与签名，因为目录名不影响内容。
签名算完之后才填 `OutDir`。

### 2. 无状态 Range

服务端不保存任何客户端游标。每个请求自带区间，任意时刻任意客户端
可以请求任意字节，互不影响。这是能水平扩展的前提。

### 3. 只读并发

`store.Reader` 每次调用独立 `os.Open`，没有共享文件句柄，因此不需要锁。
写入端的 `store.Writer` 用 `pak.Sync() → idx.Write()` 的顺序保证：
任何 idx 中可见的记录，其 pak 数据必然已落盘。

这带来两个好处：

- **转码中可读**：`Ready()` 只 `stat` 索引文件大小，向下取整到 12 字节，
  半条记录自然被丢弃。
- **不需要读写锁**：读端永远看到一致的前缀。

### 4. 连接数

HTTP/1.1 默认 keep-alive，`IdleTimeout` 120 秒。不设 `WriteTimeout`，
因为慢速 CC 客户端的 Range 响应可能持续很久。

CC 端 `http.request` 的并发上限是 16，服务端不需要限流。

---

## 目录

```
server/
  cmd/ccvp/main.go        CLI（serve / pack / version）
  internal/store/         容器格式（定长索引 + 连续流）
  internal/pack/          ffmpeg 转码（帧切分 / 音频 / 进度）
  internal/jobs/          任务生命周期（签名去重 / TTL / 状态）
  internal/httpapi/       路由（Range / 任务 API / 帧包）
  go.mod
```

---

## 测试

```bash
go test ./...                              # 单元测试
go test -tags=e2e ./internal/httpapi -run TestE2E -v   # 进程级端到端
```

单元测试覆盖：

| 包 | 项数 | 内容 |
| --- | --- | --- |
| `store` | 6 | 读写往返、半条记录忽略、尾部截断、32 并发读者、边写边读、魔数校验 |
| `pack` | 9 | PNG/JPEG 切分（逐字节喂入）、熵编码里的 FFD9、真实 ffmpeg 产物校验 |
| `httpapi` | 12 | Range 解析、206/416/HEAD、24 并发客户端、帧包格式、路由、CORS |

`e2e` 测试会真的编译二进制、启动进程、跑 ffmpeg、开 16 个 goroutine 并发读。

对运行中的服务做外部验证：

```bash
python tests/go_server_e2e.py \
    --base http://127.0.0.1:8080 \
    --source /path/to/video.mp4 \
    --clients 16 --rounds 20
```

---

## 与 Python 版的关系

`tools/pack.py` 和 `tools/serve.py` 仍保留，功能等价。差别：

- Python 版适合**一次性打包**，不需要常驻进程
- Go 版适合**多客户端共享**，转码一次服务多人

产物格式完全一致，CC 端不需要区分。
