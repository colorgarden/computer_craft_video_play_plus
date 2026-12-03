// Package jobs 管理打包任务的生命周期。
//
// 核心设计：**同一个源 + 同一组参数 = 同一个任务**。
// 多个 CC 客户端请求同一个视频时，只跑一次 ffmpeg，所有客户端
// 共享同一份产物和同一个进度。这是「多客户端同时连接」的关键——
// 不是并发跑 N 份转码，而是 N 个客户端读同一份。
//
// 状态机：
//
//	pending -> running -> completed
//	                   \-> error
//
// 产物在任务完成（或失败）后保留 TTL，期间任意客户端可反复读。
package jobs

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/pack"
	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/source"
	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/store"
)

// Status 是任务状态。
type Status string

const (
	StatusPending   Status = "pending"
	StatusRunning   Status = "running"
	StatusCompleted Status = "completed"
	StatusError     Status = "error"
)

// Job 是一次打包任务。
type Job struct {
	ID        string    `json:"job_id"`
	Status    Status    `json:"status"`
	CreatedAt time.Time `json:"created_at"`
	StartedAt time.Time `json:"started_at,omitempty"`
	EndedAt   time.Time `json:"ended_at,omitempty"`
	Error     string    `json:"error,omitempty"`

	Opts      pack.Options `json:"-"`
	Dir       string       `json:"-"`
	Signature string       `json:"-"`

	// 输入解析结果（直链 / yt-dlp / 本地）
	SourceKind  string
	SourceTitle string
	SourceNote  string

	// 共享读取：多个客户端同时 Range 读同一份文件
	reader *store.Reader

	mu        sync.RWMutex
	runner    *pack.Runner
	logs      []string
	logSeq    int64
	lastTouch time.Time
	cancel    context.CancelFunc
	done      chan struct{}
}

// Snapshot 是给 HTTP 层返回的任务视图。
type Snapshot struct {
	ID        string        `json:"job_id"`
	Status    Status        `json:"status"`
	CreatedAt float64       `json:"created_at"`
	StartedAt float64       `json:"started_at,omitempty"`
	EndedAt   float64       `json:"ended_at,omitempty"`
	Error     string        `json:"error,omitempty"`
	Progress  pack.Progress `json:"progress"`
	Frames    int           `json:"frames_ready"`
	IndexSize int64         `json:"index_bytes"`
	PakSize   int64         `json:"pak_bytes"`
	Format    string        `json:"format"`
	Width     int           `json:"width"`
	Height    int           `json:"height"`
	FPS       int           `json:"fps"`
	Duration  float64       `json:"duration"`
	Logs      []string      `json:"logs,omitempty"`

	// 输入解析结果
	SourceKind  string `json:"source_kind,omitempty"`  // local | direct | ytdlp
	SourceTitle string `json:"source_title,omitempty"`
	SourceNote  string `json:"source_note,omitempty"`
	Source      string `json:"source,omitempty"` // 实际交给 ffmpeg 的路径/URL
}

// Manager 管理所有任务。
type Manager struct {
	root    string
	ttl     time.Duration
	maxJobs int
	ffmpeg  string
	ffprobe string
	ytdlp   string

	mu    sync.RWMutex
	jobs  map[string]*Job
	bySig map[string]string // signature -> job id

	stopCh chan struct{}
}

// NewManager 构造任务管理器。root 是产物根目录。
func NewManager(root string, ttl time.Duration, maxJobs int, ffmpeg, ffprobe, ytdlp string) (*Manager, error) {
	if err := os.MkdirAll(root, 0o755); err != nil {
		return nil, err
	}
	m := &Manager{
		root:    root,
		ttl:     ttl,
		maxJobs: maxJobs,
		ffmpeg:  ffmpeg,
		ffprobe: ffprobe,
		ytdlp:   ytdlp,
		jobs:    make(map[string]*Job),
		bySig:   make(map[string]string),
		stopCh:  make(chan struct{}),
	}
	go m.sweeper()
	return m, nil
}

// signature 由影响产物的参数决定。同样的参数复用同一个任务。
func signature(o pack.Options) string {
	// AudioInput 必须参与签名：同一个视频配不同音轨（或没音轨）是不同的产物，
	// 漏掉它会让后来「带音频」的请求错误复用之前「无音频」的任务。
	key := fmt.Sprintf("%s|%s|%d|%d|%d|%s|%d|%s|%s|%v",
		o.Input, o.AudioInput, o.Width, o.Height, o.FPS, o.Format,
		o.JPEGQuality, o.PixFmt, o.Fit, o.WithAudio)
	sum := sha256.Sum256([]byte(key))
	return hex.EncodeToString(sum[:16])
}

// Create 创建（或复用）任务。返回 job 和是否命中复用。
func (m *Manager) Create(o pack.Options) (*Job, bool, error) {
	o.FFmpeg = m.ffmpeg
	o.FFprobe = m.ffprobe
	sig := signature(o)

	m.mu.Lock()
	if id, ok := m.bySig[sig]; ok {
		if j, alive := m.jobs[id]; alive {
			m.mu.Unlock()
			j.touch()
			return j, true, nil
		}
		delete(m.bySig, sig)
	}
	if len(m.jobs) >= m.maxJobs {
		m.mu.Unlock()
		return nil, false, fmt.Errorf("任务数已达上限 %d", m.maxJobs)
	}

	id := newID()
	dir := filepath.Join(m.root, id)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		m.mu.Unlock()
		return nil, false, err
	}
	// OutDir 必须在这里填：signature 之后、runner 创建之前。
	// 放在 signature 之后是为了让签名只反映「影响产物内容的参数」，
	// 目录名（job id）不参与签名。
	o.OutDir = dir

	j := &Job{
		ID:        id,
		Status:    StatusPending,
		CreatedAt: time.Now(),
		Opts:      o,
		Dir:       dir,
		Signature: sig,
		reader:    store.NewReader(dir, "frames"),
		done:      make(chan struct{}),
	}
	j.lastTouch = time.Now()
	m.jobs[id] = j
	m.bySig[sig] = id
	m.mu.Unlock()

	m.start(j)
	return j, false, nil
}

func (m *Manager) start(j *Job) {
	runner := pack.NewRunner(j.Opts)
	runner.LogFn = func(line string) { j.log("%s", line) }

	ctx, cancel := context.WithCancel(context.Background())

	j.mu.Lock()
	j.runner = runner
	j.cancel = cancel
	j.Status = StatusRunning
	j.StartedAt = time.Now()
	j.mu.Unlock()

	go func() {
		defer close(j.done)
		defer cancel()

		// 解析输入：直链优先，yt-dlp 兜底
		resolver := source.New(source.Options{
			FFprobe:  j.Opts.FFprobe,
			YtDlp:    m.ytdlp,
			WorkDir:  filepath.Join(j.Dir, "_src"),
			Download: true,
			LogFn:    func(line string) { j.log("[source] %s", line) },
		})
		res, resolveErr := resolver.Resolve(ctx, j.Opts.Input)
		if resolveErr != nil {
			j.finish(resolveErr, 0)
			return
		}
		j.setResolved(res.Kind, res.Title, res.Note, res.Headers)

		// 用解析结果覆盖 Input / Headers
		j.Opts.Input = res.Path
		j.Opts.Headers = res.Headers
		if res.Title != "" {
			j.Opts.Name = res.Title
		}
		runner.Opts.Input = res.Path
		runner.Opts.Headers = res.Headers
		if res.Title != "" {
			runner.Opts.Name = res.Title
		}

		_, err := runner.Run(ctx)
		j.finish(err, j.reader.Ready())
	}()
}

// finish 统一收尾，避免在持锁期间调用 log()。
func (j *Job) finish(err error, frames int) {
	j.mu.Lock()
	j.EndedAt = time.Now()
	if err != nil {
		j.Status = StatusError
		j.Error = err.Error()
	} else {
		j.Status = StatusCompleted
	}
	j.mu.Unlock()

	if err != nil {
		j.log("失败: %v", err)
		return
	}
	j.log("完成: %d 帧", frames)
}

// setResolved 记录解析结果，供状态接口展示。
func (j *Job) setResolved(kind source.Kind, title, note string, headers map[string]string) {
	j.mu.Lock()
	j.SourceKind = string(kind)
	j.SourceTitle = title
	j.SourceNote = note
	j.mu.Unlock()
	j.log("输入解析: kind=%s note=%s title=%s", kind, note, title)
}

// Get 按 ID 取任务。
func (m *Manager) Get(id string) (*Job, bool) {
	m.mu.RLock()
	j, ok := m.jobs[id]
	m.mu.RUnlock()
	if ok {
		j.touch()
	}
	return j, ok
}

// List 返回所有任务快照。
func (m *Manager) List() []Snapshot {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]Snapshot, 0, len(m.jobs))
	for _, j := range m.jobs {
		out = append(out, j.Snapshot(0))
	}
	return out
}

// Remove 删除任务及其产物。
func (m *Manager) Remove(id string) bool {
	m.mu.Lock()
	j, ok := m.jobs[id]
	if ok {
		delete(m.jobs, id)
		delete(m.bySig, j.Signature)
	}
	m.mu.Unlock()
	if !ok {
		return false
	}
	j.mu.Lock()
	if j.cancel != nil {
		j.cancel()
	}
	j.mu.Unlock()
	os.RemoveAll(j.Dir)
	return true
}

// Wait 等待任务结束或 ctx 取消。
func (j *Job) Wait(ctx context.Context) error {
	select {
	case <-j.done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Reader 返回该任务的帧读取器（并发安全）。
func (j *Job) Reader() *store.Reader { return j.reader }

// DirPath 返回产物目录。
func (j *Job) DirPath() string { return j.Dir }

// Format 返回帧格式。
func (j *Job) Format() string { return j.Opts.Format }

func (j *Job) touch() {
	j.mu.Lock()
	j.lastTouch = time.Now()
	j.mu.Unlock()
}

func (j *Job) log(format string, args ...any) {
	j.mu.Lock()
	j.logs = append(j.logs, fmt.Sprintf(format, args...))
	if len(j.logs) > 500 {
		j.logs = j.logs[len(j.logs)-500:]
	}
	j.logSeq++
	j.mu.Unlock()
}

// Snapshot 生成任务视图。since 为日志起始序号（0 表示全量）。
func (j *Job) Snapshot(since int64) Snapshot {
	j.mu.RLock()
	status := j.Status
	errMsg := j.Error
	created := j.CreatedAt
	started := j.StartedAt
	ended := j.EndedAt
	srcKind := j.SourceKind
	srcTitle := j.SourceTitle
	srcNote := j.SourceNote
	srcPath := j.Opts.Input
	var logs []string
	if since < int64(len(j.logs)) {
		logs = append(logs, j.logs[since:]...)
	}
	runner := j.runner
	j.mu.RUnlock()

	var prog pack.Progress
	if runner != nil {
		prog = runner.Progress()
	}

	return Snapshot{
		ID:        j.ID,
		Status:    status,
		CreatedAt: float64(created.UnixNano()) / 1e9,
		StartedAt: float64(started.UnixNano()) / 1e9,
		EndedAt:   float64(ended.UnixNano()) / 1e9,
		Error:     errMsg,
		Progress:  prog,
		Frames:    j.reader.Ready(),
		IndexSize: j.reader.IndexBytes(),
		PakSize:   j.reader.PakBytes(),
		Format:    j.Opts.Format,
		Width:     j.Opts.Width,
		Height:    j.Opts.Height,
		FPS:       j.Opts.FPS,
		Duration:  prog.Duration,
		Logs:      logs,

		SourceKind:  srcKind,
		SourceTitle: srcTitle,
		SourceNote:  srcNote,
		Source:      srcPath,
	}
}

// sweeper 定期清理过期任务。
func (m *Manager) sweeper() {
	interval := m.ttl / 4
	if interval < 10*time.Second {
		interval = 10 * time.Second
	}
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-m.stopCh:
			return
		case <-t.C:
			m.sweep()
		}
	}
}

func (m *Manager) sweep() {
	cutoff := time.Now().Add(-m.ttl)

	m.mu.RLock()
	var stale []string
	for id, j := range m.jobs {
		j.mu.RLock()
		status := j.Status
		last := j.lastTouch
		j.mu.RUnlock()
		if status == StatusRunning || status == StatusPending {
			continue
		}
		if last.Before(cutoff) {
			stale = append(stale, id)
		}
	}
	m.mu.RUnlock()

	for _, id := range stale {
		m.Remove(id)
	}
}

// Close 停止清理线程。
func (m *Manager) Close() {
	close(m.stopCh)
	m.mu.RLock()
	defer m.mu.RUnlock()
	for _, j := range m.jobs {
		j.mu.Lock()
		if j.cancel != nil {
			j.cancel()
		}
		j.mu.Unlock()
	}
}

// MarshalJSON 便于调试。
func (j *Job) MarshalJSON() ([]byte, error) {
	return json.Marshal(j.Snapshot(0))
}

var idCounter struct {
	sync.Mutex
	n int64
}

func newID() string {
	idCounter.Lock()
	defer idCounter.Unlock()
	idCounter.n++
	return fmt.Sprintf("%06x%03x", time.Now().UnixNano()&0xFFFFFF, idCounter.n&0xFFF)
}
