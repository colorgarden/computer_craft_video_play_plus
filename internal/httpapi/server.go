// Package httpapi 提供 CC 客户端需要的全部 HTTP 接口。
//
// 多客户端设计的三个要点：
//
//  1. **任务复用**：同样的源+参数只跑一次 ffmpeg，N 个客户端读同一份产物。
//     `POST /api/jobs` 命中已有签名时返回 200 + cache_hit=true，不新建任务。
//
//  2. **无状态 Range**：所有帧数据走标准 RFC 7233，服务端不保存任何客户端
//     游标。任意客户端可以在任意时刻请求任意字节区间，互不影响。
//
//  3. **只读并发**：store.Reader 每次调用独立打开文件，天然支持并发读，
//     不需要锁。ffmpeg 写入与客户端读取通过「先写 pak 再写 idx」的顺序保证一致。
package httpapi

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/jobs"
	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/pack"
	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/store"
)

// Config 是 HTTP 层配置。
type Config struct {
	Jobs       *jobs.Manager
	MaxRange   int64 // 单次 Range 上限，0 表示不限
	EnableCORS bool
}

// Server 实现 http.Handler。
type Server struct {
	cfg Config
	mux *http.ServeMux
}

// New 构造路由。
func New(cfg Config) *Server {
	s := &Server{cfg: cfg, mux: http.NewServeMux()}

	s.mux.HandleFunc("POST /api/jobs", s.handleCreateJob)
	s.mux.HandleFunc("GET /api/jobs", s.handleListJobs)
	s.mux.HandleFunc("GET /api/jobs/{id}", s.handleJobStatus)
	s.mux.HandleFunc("DELETE /api/jobs/{id}", s.handleDeleteJob)
	s.mux.HandleFunc("GET /api/jobs/{id}/index", s.handleIndexSlice)
	s.mux.HandleFunc("GET /api/frames", s.handleFramePacket)

	s.mux.HandleFunc("GET /stream/{id}/{file}", s.handleStream)
	s.mux.HandleFunc("HEAD /stream/{id}/{file}", s.handleStream)

	s.mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Write([]byte("ok"))
	})
	s.mux.HandleFunc("GET /", s.handleIndexPage)

	return s
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if s.cfg.EnableCORS {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, DELETE, HEAD, OPTIONS")
		w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Range, If-Range")
		w.Header().Set("Access-Control-Expose-Headers", "Content-Range, Accept-Ranges, Content-Length")
	}
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	s.mux.ServeHTTP(w, r)
}

// ---------------------------------------------------------------- 创建任务

type createRequest struct {
	VideoURL  string `json:"video_url"`
	URL       string `json:"url"` // 别名
	// AudioURL 是独立音频源。B 站 dash 音视频分成两条 URL，
	// video_url 只含视频轨；不给 audio_url 就转不出音频。
	AudioURL  string `json:"audio_url"`
	// Cookie 是调用方提供的登录态（B 站 SESSDATA）。720P 及以上的直链
	// 通常要求带登录态，否则 CDN 403。
	Cookie    string `json:"cookie"`
	Width     int    `json:"w"`
	Height    int    `json:"h"`
	FPS       int    `json:"fps"`
	Format    string `json:"format"`
	JPEGQ     int    `json:"jpeg_quality"`
	PixFmt    string `json:"pix_fmt"`
	Fit       string `json:"fit"`
	Audio     *bool  `json:"audio"`
	Name      string `json:"name"`
}

func (s *Server) handleCreateJob(w http.ResponseWriter, r *http.Request) {
	var req createRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid JSON: "+err.Error())
		return
	}

	src := req.VideoURL
	if src == "" {
		src = req.URL
	}
	if src == "" {
		writeErr(w, http.StatusBadRequest, "缺少 video_url")
		return
	}
	if req.Width < 0 || req.Width > 2048 || req.Height < 0 || req.Height > 2048 {
		writeErr(w, http.StatusBadRequest, "宽高超出范围")
		return
	}
	if req.FPS < 0 || req.FPS > 120 {
		writeErr(w, http.StatusBadRequest, "fps 超出范围")
		return
	}
	if req.Format != "" && req.Format != "jpg" && req.Format != "png" {
		writeErr(w, http.StatusBadRequest, "format 只能是 jpg 或 png")
		return
	}

	withAudio := true
	if req.Audio != nil {
		withAudio = *req.Audio
	}

	opts := pack.Options{
		Input:       src,
		AudioInput:  req.AudioURL,
		Cookie:      req.Cookie,
		Width:       req.Width,
		Height:      req.Height,
		FPS:         req.FPS,
		Format:      req.Format,
		JPEGQuality: req.JPEGQ,
		PixFmt:      req.PixFmt,
		Fit:         req.Fit,
		WithAudio:   withAudio,
		Name:        req.Name,
	}

	job, reused, err := s.cfg.Jobs.Create(opts)
	if err != nil {
		writeErr(w, http.StatusServiceUnavailable, err.Error())
		return
	}

	snap := job.Snapshot(0)
	base := baseURL(r)
	resp := map[string]any{
		"status":     "success",
		"job_id":     job.ID,
		"status_url": base + "/api/jobs/" + job.ID,
		"index_url":  base + "/stream/" + job.ID + "/frames.idx",
		"pak_url":    base + "/stream/" + job.ID + "/frames.pak",
		"format":     job.Format(),
		"cache_hit":  reused,
		"progress":   snap.Progress,
	}

	code := http.StatusAccepted
	if reused {
		code = http.StatusOK
	}
	writeJSON(w, code, resp)
}

// ---------------------------------------------------------------- 查询

func (s *Server) handleListJobs(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"jobs": s.cfg.Jobs.List(),
	})
}

func (s *Server) handleJobStatus(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	job, ok := s.cfg.Jobs.Get(id)
	if !ok {
		writeErr(w, http.StatusNotFound, "任务不存在或已过期")
		return
	}
	since := int64(0)
	if v := r.URL.Query().Get("since"); v != "" {
		since, _ = strconv.ParseInt(v, 10, 64)
	}
	snap := job.Snapshot(since)
	writeJSON(w, http.StatusOK, snap)
}

func (s *Server) handleDeleteJob(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if s.cfg.Jobs.Remove(id) {
		writeJSON(w, http.StatusOK, map[string]any{"status": "success"})
		return
	}
	writeErr(w, http.StatusNotFound, "任务不存在")
}

// handleIndexSlice 返回索引切片的 JSON 视图（调试用）。
func (s *Server) handleIndexSlice(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	job, ok := s.cfg.Jobs.Get(id)
	if !ok {
		writeErr(w, http.StatusNotFound, "任务不存在")
		return
	}
	first, _ := strconv.Atoi(r.URL.Query().Get("from"))
	count, _ := strconv.Atoi(r.URL.Query().Get("count"))
	if first < 1 {
		first = 1
	}
	if count < 1 || count > 512 {
		count = 64
	}
	recs, err := job.Reader().ReadIndex(first, count)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	type entry struct {
		Offset uint64 `json:"offset"`
		Length uint32 `json:"length"`
	}
	out := make([]entry, len(recs))
	for i, rec := range recs {
		out[i] = entry{rec.Offset, rec.Length}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"job_id":      id,
		"from":        first,
		"count":       len(out),
		"frames_ready": job.Reader().Ready(),
		"entries":     out,
	})
}

// handleFramePacket 是便捷帧包，内部仍走同一份 Range 逻辑。
//
// 格式（大端）：
//
//	magic 4s "CCVP" | ver u8 | rsv u8 | joblen u8 | job | first u32 | count u32
//	then count * (u32 len + bytes)
func (s *Server) handleFramePacket(w http.ResponseWriter, r *http.Request) {
	id := r.URL.Query().Get("job")
	job, ok := s.cfg.Jobs.Get(id)
	if !ok {
		writeErr(w, http.StatusNotFound, "任务不存在")
		return
	}
	first, _ := strconv.Atoi(r.URL.Query().Get("start"))
	count, _ := strconv.Atoi(r.URL.Query().Get("count"))
	if first < 1 {
		first = 1
	}
	if count < 1 || count > 64 {
		count = 10
	}

	frames, covered, err := job.Reader().ReadFrames(first, count)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	if covered == 0 {
		w.Header().Set("X-Frames-Ready", strconv.Itoa(job.Reader().Ready()))
		w.WriteHeader(http.StatusNotFound)
		return
	}

	jobID := []byte(id)
	if len(jobID) > 255 {
		jobID = jobID[:255]
	}

	var buf []byte
	buf = append(buf, 'C', 'C', 'V', 'P', 1, 0, byte(len(jobID)))
	buf = append(buf, jobID...)
	buf = appendU32(buf, uint32(first))
	buf = appendU32(buf, uint32(covered))
	for _, f := range frames {
		buf = appendU32(buf, uint32(len(f)))
		buf = append(buf, f...)
	}

	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("X-Frames-Ready", strconv.Itoa(job.Reader().Ready()))
	w.Header().Set("X-First-Frame", strconv.Itoa(first))
	w.Header().Set("X-Frame-Count", strconv.Itoa(covered))
	w.WriteHeader(http.StatusOK)
	w.Write(buf)
}

func appendU32(b []byte, v uint32) []byte {
	return append(b, byte(v>>24), byte(v>>16), byte(v>>8), byte(v))
}

// ---------------------------------------------------------------- Range 流

var allowedFiles = map[string]bool{
	"frames.idx":        true,
	"frames.pak":        true,
	"audio.dfpwm":       true,
	"audio_left.dfpwm":  true,
	"audio_right.dfpwm": true,
}

func (s *Server) handleStream(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	name := r.PathValue("file")
	if !allowedFiles[name] {
		writeErr(w, http.StatusForbidden, "文件类型不允许")
		return
	}
	job, ok := s.cfg.Jobs.Get(id)
	if !ok {
		writeErr(w, http.StatusNotFound, "任务不存在")
		return
	}

	path := filepath.Join(job.DirPath(), name)
	w.Header().Set("X-Job-Status", string(job.Snapshot(0).Status))
	if name == "frames.idx" {
		w.Header().Set("X-Frames-Ready", strconv.Itoa(job.Reader().Ready()))
	}
	if strings.HasPrefix(name, "audio") {
		w.Header().Set("X-Audio-Bytes-Per-Second", strconv.Itoa(pack.AudioBytesPerSecond))
	}

	serveRange(w, r, path, s.cfg.MaxRange)
}

// serveRange 实现 RFC 7233 单区间 Range。
//
// 这是多客户端并发的基础：无状态、可重入、任意区间。
func serveRange(w http.ResponseWriter, r *http.Request, path string, maxRange int64) {
	f, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			writeErr(w, http.StatusNotFound, "文件不存在")
			return
		}
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	defer f.Close()

	st, err := f.Stat()
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	total := st.Size()

	w.Header().Set("Accept-Ranges", "bytes")
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "no-cache")
	etag := fmt.Sprintf(`"%x-%x"`, st.ModTime().UnixNano(), total)
	w.Header().Set("ETag", etag)

	rangeHdr := r.Header.Get("Range")
	if ir := r.Header.Get("If-Range"); ir != "" && rangeHdr != "" && ir != etag {
		rangeHdr = "" // 资源已变，回退全量
	}

	if rangeHdr == "" {
		w.Header().Set("Content-Length", strconv.FormatInt(total, 10))
		w.WriteHeader(http.StatusOK)
		if r.Method != http.MethodHead {
			copyRange(w, f, 0, total)
		}
		return
	}

	start, end, ok := parseRange(rangeHdr, total)
	if !ok {
		w.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", total))
		w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return
	}
	if maxRange > 0 && end-start+1 > maxRange {
		end = start + maxRange - 1
	}

	length := end - start + 1
	w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, total))
	w.Header().Set("Content-Length", strconv.FormatInt(length, 10))
	w.WriteHeader(http.StatusPartialContent)
	if r.Method != http.MethodHead {
		copyRange(w, f, start, length)
	}
}

// parseRange 解析单区间 Range 头。只支持 bytes=a-b / bytes=a- / bytes=-n。
func parseRange(header string, total int64) (start, end int64, ok bool) {
	h := strings.TrimSpace(header)
	if !strings.HasPrefix(strings.ToLower(h), "bytes=") {
		return 0, 0, false
	}
	spec := strings.TrimSpace(h[6:])
	if i := strings.IndexByte(spec, ','); i >= 0 {
		spec = spec[:i]
	}
	left, right, found := strings.Cut(spec, "-")
	if !found {
		return 0, 0, false
	}
	left = strings.TrimSpace(left)
	right = strings.TrimSpace(right)

	if left == "" {
		n, err := strconv.ParseInt(right, 10, 64)
		if err != nil || n <= 0 || total <= 0 {
			return 0, 0, false
		}
		if n > total {
			n = total
		}
		return total - n, total - 1, true
	}

	s, err := strconv.ParseInt(left, 10, 64)
	if err != nil || s < 0 || s >= total {
		return 0, 0, false
	}
	var e int64
	if right == "" {
		e = total - 1
	} else {
		e, err = strconv.ParseInt(right, 10, 64)
		if err != nil || e < s {
			return 0, 0, false
		}
		if e >= total {
			e = total - 1
		}
	}
	return s, e, true
}

// copyRange 用 32KB 块拷贝，避免大 buffer 占用。
func copyRange(w http.ResponseWriter, f *os.File, start, length int64) {
	if _, err := f.Seek(start, 0); err != nil {
		return
	}
	buf := make([]byte, 32*1024)
	remaining := length
	for remaining > 0 {
		n := int64(len(buf))
		if remaining < n {
			n = remaining
		}
		read, err := f.Read(buf[:n])
		if read > 0 {
			if _, werr := w.Write(buf[:read]); werr != nil {
				return
			}
			remaining -= int64(read)
		}
		if err != nil {
			return
		}
	}
}

// ---------------------------------------------------------------- 杂项

func (s *Server) handleIndexPage(w http.ResponseWriter, r *http.Request) {
	body := `computer_craft_video_play_plus server

POST   /api/jobs                    创建/复用打包任务
GET    /api/jobs                    列出所有任务
GET    /api/jobs/{id}               任务状态（?since=N 取增量日志）
DELETE /api/jobs/{id}               删除任务
GET    /api/jobs/{id}/index         索引切片（JSON，调试用）
GET    /api/frames?job=&start=&count=  便捷帧包
GET    /stream/{id}/frames.idx      Range 读帧索引（12 字节/帧）
GET    /stream/{id}/frames.pak      Range 读帧数据
GET    /stream/{id}/audio*.dfpwm    Range 读音频轨
GET    /health
`
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Write([]byte(body))
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]any{"error": "error", "detail": msg})
}

func baseURL(r *http.Request) string {
	scheme := "http"
	if r.TLS != nil {
		scheme = "https"
	}
	if p := r.Header.Get("X-Forwarded-Proto"); p != "" {
		scheme = p
	}
	return scheme + "://" + r.Host
}

// 确保 store 包被引用（ValidateMagic 供测试使用）。
var _ = store.RecordSize
var _ = context.Background
var _ = time.Now
