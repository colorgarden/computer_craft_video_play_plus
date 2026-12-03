// Package source 负责把「任意输入」变成一个 ffmpeg 能吃的本地文件或直链。
//
// 解析顺序（与用户要求一致）：
//
//  1. 本地文件          -> 直接用
//  2. 直链本身可探测     -> 直接用（不走 yt-dlp，省一次下载）
//  3. 直链探测失败       -> 调 yt-dlp 下载到本地，再用本地文件
//  4. yt-dlp 也失败      -> 报错，附带两条路径的失败原因
//
// 为什么不是「先 yt-dlp」：yt-dlp 会下载整段视频，即使能直链播也要先落盘。
// 能直连时直接交给 ffmpeg 更省磁盘和时间。
package source

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/pack"
)

// Kind 是解析结果类型。
type Kind string

const (
	KindLocal  Kind = "local"   // 本地文件
	KindDirect Kind = "direct"  // 可直连的地址（ffmpeg 能直接读）
	KindYtDlp  Kind = "ytdlp"   // yt-dlp 下载后的本地文件
)

// Resolved 是解析结果。
type Resolved struct {
	Path    string            // 交给 ffmpeg 的输入（路径或 URL）
	Kind    Kind              //
	Headers map[string]string // 需要附带给 ffmpeg/ffprobe 的头
	Title   string            // 尽量填，用于日志与清单
	Note    string            // 解析过程说明，写进任务日志
}

// Options 控制解析行为。
type Options struct {
	FFprobe  string
	YtDlp    string // 空则从 PATH 找
	WorkDir  string // yt-dlp 下载目录
	Download bool   // 是否允许 yt-dlp 回退
	Timeout  time.Duration
	LogFn    func(string)
}

// Resolver 执行解析。
type Resolver struct {
	opts Options
	log  func(string)
}

// New 构造解析器。
func New(opts Options) *Resolver {
	if opts.FFprobe == "" {
		opts.FFprobe = "ffprobe"
	}
	if opts.YtDlp == "" {
		if p, err := exec.LookPath("yt-dlp"); err == nil {
			opts.YtDlp = p
		}
	}
	if opts.Timeout <= 0 {
		opts.Timeout = 15 * time.Minute
	}
	log := opts.LogFn
	if log == nil {
		log = func(string) {}
	}
	return &Resolver{opts: opts, log: log}
}

// Resolve 按「直链优先，yt-dlp 兜底」的顺序解析输入。
func (r *Resolver) Resolve(ctx context.Context, input string) (*Resolved, error) {
	input = strings.TrimSpace(input)
	if input == "" {
		return nil, errors.New("输入为空")
	}

	// 0. 补全裸 ID：CC 端解析失败时会直接把 BV 号发过来
	input = expandBareID(input)

	// 1. 本地文件
	if fi, err := os.Stat(input); err == nil && !fi.IsDir() {
		r.log("输入是本地文件: " + input)
		return &Resolved{Path: input, Kind: KindLocal, Note: "local file"}, nil
	}
	if strings.HasPrefix(input, "file://") {
		p := strings.TrimPrefix(input, "file://")
		if fi, err := os.Stat(p); err == nil && !fi.IsDir() {
			return &Resolved{Path: p, Kind: KindLocal, Note: "file:// URL"}, nil
		}
	}

	// 2. 直链探测
	var directErr error
	if strings.HasPrefix(input, "http://") || strings.HasPrefix(input, "https://") {
		headers := defaultHeaders(input)
		if err := r.probeDirect(ctx, input, headers); err == nil {
			r.log("直链可用，跳过 yt-dlp")
			return &Resolved{
				Path:    input,
				Kind:    KindDirect,
				Headers: headers,
				Note:    "direct link (probe ok)",
			}, nil
		} else {
			directErr = err
			r.log("直链探测失败: " + err.Error())
		}
	} else {
		directErr = fmt.Errorf("不是可识别的地址: %s", input)
	}

	// 3. yt-dlp 回退
	if !r.opts.Download {
		return nil, fmt.Errorf("无法直接使用该输入（%v），且已禁用下载回退", directErr)
	}
	if r.opts.YtDlp == "" {
		return nil, fmt.Errorf("无法直接使用该输入（%v），且未找到 yt-dlp", directErr)
	}

	r.log("改用 yt-dlp 下载")
	path, title, err := r.download(ctx, input)
	if err != nil {
		retErr := fmt.Errorf("两种方式都失败\n  直链: %v\n  yt-dlp: %v", directErr, err)
		return nil, retErr
	}
	return &Resolved{
		Path:  path,
		Kind:  KindYtDlp,
		Title: title,
		Note:  "downloaded by yt-dlp",
	}, nil
}

// expandBareID 把裸 BV/av 号补成完整 URL。
//
// CC 端会先自己解析 B 站地址；解析失败时可能把原始 BV 号直接发过来，
// 而 yt-dlp 的 generic 提取器不认裸 ID，所以这里补全。
func expandBareID(s string) string {
	lower := strings.ToLower(s)
	if len(s) >= 10 && len(s) <= 16 && strings.HasPrefix(lower, "bv") {
		return "https://www.bilibili.com/video/" + s
	}
	if strings.HasPrefix(lower, "av") {
		rest := s[2:]
		if rest != "" {
			allDigit := true
			for _, c := range rest {
				if c < '0' || c > '9' {
					allDigit = false
					break
				}
			}
			if allDigit {
				return "https://www.bilibili.com/video/" + s
			}
		}
	}
	return s
}

// defaultHeaders 给常见站点补上必需的头。
//
// B 站 CDN 对 Referer 敏感，缺了会 403；拿不到具体页面时用站点根。
func defaultHeaders(rawURL string) map[string]string {
	h := map[string]string{
		"User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
			"(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36",
	}
	lower := strings.ToLower(rawURL)
	switch {
	case strings.Contains(lower, "bilivideo") || strings.Contains(lower, "bilibili"):
		h["Referer"] = "https://www.bilibili.com/"
		h["Origin"] = "https://www.bilibili.com"
	}
	return h
}

// probeDirect 用 ffprobe 验证地址能否被 ffmpeg 读取。
func (r *Resolver) probeDirect(ctx context.Context, path string, headers map[string]string) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()

	p, err := pack.Prober(r.opts.FFprobe, path, headers)
	if err != nil {
		return err
	}
	if p.Duration <= 0 && p.Width <= 0 {
		return errors.New("ffprobe 得到空信息")
	}
	return nil
}

// download 用 yt-dlp 拉取到 WorkDir。
func (r *Resolver) download(ctx context.Context, input string) (string, string, error) {
	dir := r.opts.WorkDir
	if dir == "" {
		var err error
		dir, err = os.MkdirTemp("", "ccvp-src-")
		if err != nil {
			return "", "", err
		}
	} else if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", "", err
	}

	ctx, cancel := context.WithTimeout(ctx, r.opts.Timeout)
	defer cancel()

	// 模板固定，便于找到产物；--no-playlist 只取第一个视频
	tmpl := filepath.Join(dir, "%(id)s.%(ext)s")
	args := []string{
		"--no-playlist",
		"--no-warnings",
		"--no-progress",
		"--newline",
		"-f", "bestvideo[height<=480]+bestaudio/best[height<=480]/best",
		"--merge-output-format", "mp4",
		"-o", tmpl,
		"--print", "after_move:filepath",
		"--print", "after_move:title",
		input,
	}

	cmd := exec.CommandContext(ctx, r.opts.YtDlp, args...)
	var stdout, stderr strings.Builder
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	if err := cmd.Run(); err != nil {
		detail := strings.TrimSpace(stderr.String())
		if detail == "" {
			detail = strings.TrimSpace(stdout.String())
		}
		if len(detail) > 500 {
			detail = detail[len(detail)-500:]
		}
		return "", "", fmt.Errorf("yt-dlp 失败: %v: %s", err, detail)
	}

	// --print after_move 会输出两行：filepath 与 title
	lines := strings.Split(strings.TrimSpace(stdout.String()), "\n")
	var path, title string
	for _, ln := range lines {
		ln = strings.TrimSpace(ln)
		if ln == "" {
			continue
		}
		if fi, err := os.Stat(ln); err == nil && !fi.IsDir() {
			if path == "" {
				path = ln
			}
			continue
		}
		if title == "" {
			title = ln
		}
	}

	if path == "" {
		// 兜底：扫描目录里最新的媒体文件
		if found := newestMedia(dir); found != "" {
			path = found
		}
	}
	if path == "" {
		return "", "", fmt.Errorf("yt-dlp 成功但没找到输出文件（目录 %s）", dir)
	}
	return path, title, nil
}

func newestMedia(dir string) string {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return ""
	}
	var best string
	var bestTime time.Time
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		ext := strings.ToLower(filepath.Ext(e.Name()))
		switch ext {
		case ".mp4", ".mkv", ".webm", ".m4a", ".mp3", ".flv", ".ts":
		default:
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		if best == "" || info.ModTime().After(bestTime) {
			best = filepath.Join(dir, e.Name())
			bestTime = info.ModTime()
		}
	}
	return best
}
