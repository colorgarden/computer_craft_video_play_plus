# ccvp — ComputerCraft 视频流后端

`computer_craft_video_play_plus` 的后端服务。一个 Go 二进制同时负责：

1. **打包**：把任意视频转成 CC 可消费的帧序列 + DFPWM 音频
2. **服务**：RFC 7233 Range 接口，多客户端并发读取同一份产物

CC 端（Lua 播放器）在 [main 分支](https://github.com/colorgarden/computer_craft_video_play_plus/tree/main/src)。

---

## 为什么需要后端

CC 的 Lua 没有任何视频解码器。实测 B 站 AVC 360P 的 GOP 结构是
**IDR 间隔 125 帧**，每个 GOP 内部 124 个 P/B 帧强依赖前帧，不可能在 CC 上实时解码。
所以解码必须在这里完成，CC 只取已经解好的独立 JPEG/PNG 帧。

---

## 输入解析：直链优先，yt-dlp 兜底

```
1. 本地文件          -> 直接用
2. 直链探测成功       -> 直接用（不走 yt-dlp，省一次下载）
3. 直链探测失败       -> yt-dlp 下载到本地，再用本地文件
4. yt-dlp 也失败      -> 报错，附带两条路径的具体原因
```

裸 BV/av 号会自动补全为完整 URL（CC 端解析失败时会直接发裸 ID）。

失败时的错误形态：

```
两种方式都失败
  直链: 不是可识别的地址: xxx
  yt-dlp: yt-dlp 失败: exit status 1: ERROR: ...
```

---

## 快速开始

### 编译

```bash
git clone -b server https://github.com/colorgarden/computer_craft_video_play_plus.git ccvp
cd ccvp
go build -o ccvp ./cmd/ccvp
```

交叉编译（部署到 ARM 板子）：

```bash
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o ccvp-linux-arm64 ./cmd/ccvp
```

### 启动

```bash
./ccvp serve -addr :8437 -data ./data
```

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `-addr` | `:8080` | 监听地址 |
| `-data` | `./data` | 产物根目录 |
| `-ttl` | `2h` | 任务保留时长 |
| `-max-jobs` | 64 | 任务上限 |
| `-max-range` | 8 MiB | 单次 Range 上限 |
| `-ffmpeg` / `-ffprobe` | PATH | 可执行文件路径 |
| `-yt-dlp` | PATH | 留空或找不到则不回退 |
| `-cors` | `true` | 开启 CORS |
| `-verbose` | `false` | 打印每个请求 |

### 命令行打包（不起服务）

```bash
./ccvp pack video.mp4 -o out
./ccvp pack video.mp4 -o out -w 128 -h 72 -fps 30 -format png
```

---

## API

### 创建/复用任务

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

| 状态码 | 含义 |
| --- | --- |
| `202` | 新建任务 |
| `200` | 命中已有任务（`cache_hit: true`），复用同一份产物 |

`video_url` 接受：本地路径、http(s) 直链、B 站地址/裸 BV 号、任意 yt-dlp 支持的站点。

### 查询进度

```http
GET /api/jobs/{id}
```

```json
{
  "job_id": "007d5e001",
  "status": "running",
  "frames_ready": 540,
  "format": "jpg",
  "progress": { "frames_done": 540, "frames_total": 1273, "stage": "video" },
  "source_kind": "ytdlp",
  "source_title": "【官方 MV】Never Gonna Give You Up - Rick Astley",
  "source_note": "downloaded by yt-dlp",
  "logs": ["[source] 改用 yt-dlp 下载", "..."]
}
```

`frames_ready` 是**当前已可读的帧数**——转码进行中就能读，不用等完成。

### Range 流

```http
GET /stream/{id}/frames.idx      # 12 字节/帧：offset u64 + length u32
GET /stream/{id}/frames.pak      # 帧数据
GET /stream/{id}/audio.dfpwm     # DFPWM 混音轨，6000 字节/秒
GET /stream/{id}/audio_left.dfpwm
GET /stream/{id}/audio_right.dfpwm
```

标准 RFC 7233：

| 情形 | 响应 |
| --- | --- |
| 无 Range | 200 + 全量 |
| 单区间 `bytes=0-11` | 206 + `Content-Range` |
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
magic  4s  "CCVP"
ver    u8  1
rsv    u8  0
joblen u8
job    ...
first  u32
count  u32
then count * (u32 length + bytes)
```

---

## 多客户端设计

### 任务复用

`signature()` 对「影响产物内容的参数」做 SHA-256：

```
video_url | w | h | fps | format | jpeg_quality | pix_fmt | fit | audio
```

同样签名只跑一次 ffmpeg。第 2..N 个客户端拿到同一个 `job_id`，读同一份产物。

`OutDir`（含 job id）不参与签名，因为目录名不影响内容。

### 无状态 Range

服务端不保存任何客户端游标。每个请求自带区间，任意时刻任意客户端可以请求任意字节。

### 只读并发

`store.Reader` 每次调用独立 `os.Open`，无共享句柄，不需要锁。
`store.Writer` 用 `pak.Sync() → idx.Write()` 的顺序保证：任何 idx 中可见的记录，
其 pak 数据必然已落盘。因此：

- **转码中可读**：`Ready()` 只 `stat` 索引大小，向下取整到 12 字节，半条记录自然丢弃
- **读端永远看到一致前缀**，不需要读写锁

### 实测

64×36 JPEG，100 帧，24 客户端 × 20 轮：

```
480 次 Range 往返，0 失败
单请求 0.5–1 ms，约 1000 req/s
```

---

## 部署

`deploy/ccvp.service` 是 systemd 单元模板（加固项：`NoNewPrivileges`、
`ProtectSystem=strict`、`PrivateTmp`、`MemoryMax`）。

```bash
install -m 644 deploy/ccvp.service /etc/systemd/system/ccvp.service
systemctl daemon-reload && systemctl enable --now ccvp
```

**注意**：`PrivateTmp=true` 让服务有独立的 `/tmp`，宿主 `/tmp` 下的输入文件看不到。
输入请放在服务可读的目录（如 `/var/lib/ccvp/sources/`）。

---

## 目录

```
cmd/ccvp/          CLI（serve / pack / version）
internal/store/    容器格式（定长索引 + 连续流）
internal/pack/     ffmpeg 转码（帧切分 / 音频 / 进度）
internal/source/   输入解析（直链优先 / yt-dlp 兜底）
internal/jobs/     任务生命周期（签名去重 / TTL / 状态）
internal/httpapi/  路由（Range / 任务 API / 帧包）
deploy/            systemd 单元
```

---

## 测试

```bash
go test ./...                                          # 全部单元测试
go test -tags=e2e ./internal/httpapi -run TestE2E -v   # 进程级端到端
```

| 包 | 内容 |
| --- | --- |
| `store` | 读写往返、半条记录忽略、尾部截断、32 并发读者、边写边读、魔数校验 |
| `pack` | PNG/JPEG 切分（逐字节喂入）、熵编码里的 FFD9、真实 ffmpeg 产物校验 |
| `source` | 本地/直链/yt-dlp 三级路径、两级失败信息、B 站 Referer、裸 ID 补全 |
| `httpapi` | Range 解析、206/416/HEAD、24 并发客户端、帧包格式、路由、CORS |

e2e 测试会真的编译二进制、启动进程、跑 ffmpeg、开 16 个 goroutine 并发读。

---

## License

GPL-2.0
