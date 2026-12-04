// Package pack 把视频源转成 CC 可消费的静态资源：
// frames.idx / frames.pak / audio*.dfpwm。
//
// 与 Python 版 tools/pack.py 的差别：
//   - 帧切分用 Go 直接扫描 marker，不再依赖 Python 的字节操作
//   - 转码用 ffmpeg 子进程流式读 stdout，边转边写盘（支持边转边播）
//   - 进度通过回调上报，供 HTTP 层查询
package pack

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// AudioBytesPerSecond 是 DFPWM1a 48000Hz 单声道的字节率。
const AudioBytesPerSecond = 6000

// Options 是一次打包的参数。
type Options struct {
	Input       string            // 本地路径或 http(s) URL
	AudioInput  string            // 独立音频源（B 站 dash 音视频分离）；空则用 Input 的音轨
	Cookie      string            // 传给 ffmpeg 的 Cookie（B 站高清晰度 CDN 需要登录态）
	OutDir      string            // 输出目录
	Width       int               // 目标宽
	Height      int               // 目标高
	FPS         int               // 抽帧帧率
	Format      string            // "jpg" | "png"
	JPEGQuality int               // 2..31，越小越好
	PixFmt      string            // png 时的像素格式：pal8 | rgb24
	Fit         string            // pad | fit | stretch
	WithAudio   bool              // 是否转音频
	FFmpeg      string            // ffmpeg 可执行文件
	FFprobe     string            // ffprobe 可执行文件
	Name        string            // 清单里的名字
	Headers     map[string]string // 传给 ffmpeg/ffprobe 的 -headers（B 站 CDN 需要 Referer）
}

// Progress 是打包进度快照。
type Progress struct {
	FramesDone   int     `json:"frames_done"`
	FramesTotal  int     `json:"frames_total"`
	BytesWritten int64   `json:"bytes_written"`
	Stage        string  `json:"stage"`
	Duration     float64 `json:"duration"`
	FPS          float64 `json:"fps"`
	Width        int     `json:"width"`
	Height       int     `json:"height"`
	Audio        bool    `json:"audio"`
}

// Result 是打包完成后的产物信息。
type Result struct {
	Frames       int     `json:"frames"`
	IndexBytes   int64   `json:"index_bytes"`
	PakBytes     int64   `json:"pak_bytes"`
	Duration     float64 `json:"duration"`
	Width        int     `json:"width"`
	Height       int     `json:"height"`
	FPS          int     `json:"fps"`
	Format       string  `json:"format"`
	AudioTracks  []string `json:"audio_tracks"`
	ManifestPath string  `json:"manifest_path"`
}

// Probe 返回源的关键信息。
type Probe struct {
	Duration float64
	Width    int
	Height   int
	HasAudio bool
	Codec    string
}

// Prober 探测视频元信息。
//
// headers 会作为 ffprobe 的 -headers 传入。B 站 CDN 需要 Referer，
// 否则返回 403，ffprobe 报 "Server returned 403 Forbidden"。
func Prober(ffprobe, path string, headers map[string]string) (Probe, error) {
	args := []string{"-v", "error"}
	args = appendHeaderArgs(args, headers)
	args = append(args,
		"-show_entries", "format=duration",
		"-show_entries", "stream=codec_type,codec_name,width,height",
		"-of", "default=noprint_wrappers=1", path)

	cmd := exec.Command(ffprobe, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		detail := strings.TrimSpace(stderr.String())
		if detail == "" {
			detail = strings.TrimSpace(stdout.String())
		}
		detail = tailOf(detail, 400)
		return Probe{}, fmt.Errorf("ffprobe 失败: %v: %s", err, detail)
	}
	out := stdout.Bytes()

	var p Probe
	for _, line := range strings.Split(string(out), "\n") {
		line = strings.TrimSpace(line)
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		switch k {
		case "duration":
			p.Duration, _ = strconv.ParseFloat(v, 64)
		case "codec_type":
			if v == "audio" {
				p.HasAudio = true
			}
		case "codec_name":
			if p.Codec == "" {
				p.Codec = v
			}
		case "width":
			if p.Width == 0 {
				p.Width, _ = strconv.Atoi(v)
			}
		case "height":
			if p.Height == 0 {
				p.Height, _ = strconv.Atoi(v)
			}
		}
	}
	if p.Duration <= 0 {
		return p, fmt.Errorf("无法获取视频时长")
	}
	return p, nil
}

// BuildFilter 构造 ffmpeg 的 -vf 参数。
func BuildFilter(w, h, fps int, mode string) string {
	switch mode {
	case "stretch":
		return fmt.Sprintf("scale=%d:%d,fps=%d", w, h, fps)
	case "fit":
		return fmt.Sprintf("scale='min(%d,iw*min(1,%d/ih))':'min(%d,ih*min(1,%d/iw))',fps=%d",
			w, h, h, w, fps)
	default: // pad
		return fmt.Sprintf(
			"scale=%d:%d:force_original_aspect_ratio=decrease,pad=%d:%d:(ow-iw)/2:(oh-ih)/2:color=black,fps=%d",
			w, h, w, h, fps)
	}
}

// splitter 从连续字节流中切出独立帧。
type splitter interface {
	// feed 追加数据，返回已完整的帧。
	feed(chunk []byte) [][]byte
}

// NewSplitter 按格式返回切分器。
func NewSplitter(format string) splitter {
	if format == "jpg" || format == "jpeg" {
		return &jpegSplitter{}
	}
	return &pngSplitter{}
}

// ---------------------------------------------------------------- PNG

var pngSig = []byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}

type pngSplitter struct{ buf []byte }

func (s *pngSplitter) feed(chunk []byte) [][]byte {
	s.buf = append(s.buf, chunk...)
	var out [][]byte
	for {
		start := bytes.Index(s.buf, pngSig)
		if start < 0 {
			// 保留尾部 8 字节，防止签名跨块
			if len(s.buf) > 8 {
				s.buf = s.buf[len(s.buf)-8:]
			}
			return out
		}
		if start > 0 {
			s.buf = s.buf[start:]
		}
		n := pngFrameLen(s.buf)
		if n == 0 {
			return out
		}
		out = append(out, append([]byte(nil), s.buf[:n]...))
		s.buf = s.buf[n:]
	}
}

// pngFrameLen 返回整帧字节数，未完整返回 0。
func pngFrameLen(buf []byte) int {
	pos := len(pngSig)
	for {
		if len(buf) < pos+8 {
			return 0
		}
		length := int(uint32(buf[pos])<<24 | uint32(buf[pos+1])<<16 |
			uint32(buf[pos+2])<<8 | uint32(buf[pos+3]))
		ctype := string(buf[pos+4 : pos+8])
		next := pos + 12 + length
		if len(buf) < next {
			return 0
		}
		if ctype == "IEND" {
			return next
		}
		pos = next
	}
}

// ---------------------------------------------------------------- JPEG

type jpegSplitter struct{ buf []byte }

func (s *jpegSplitter) feed(chunk []byte) [][]byte {
	s.buf = append(s.buf, chunk...)
	var out [][]byte
	for {
		start := bytes.Index(s.buf, []byte{0xFF, 0xD8})
		if start < 0 {
			if len(s.buf) > 2 {
				s.buf = s.buf[len(s.buf)-2:]
			}
			return out
		}
		if start > 0 {
			s.buf = s.buf[start:]
		}
		n := jpegFrameLen(s.buf)
		if n == 0 {
			return out
		}
		out = append(out, append([]byte(nil), s.buf[:n]...))
		s.buf = s.buf[n:]
	}
}

// jpegFrameLen 从 FFD8 开始扫描到 FFD9。
//
// 难点：FFD9 可能出现在熵编码数据里。真正的 marker 判定规则：
//   - FF00 是转义，跳过 2 字节
//   - FFD0..FFD7 是 RSTn，无长度，跳过 2 字节
//   - FFFF 是填充，跳过 1 字节
//   - 其余 marker 后跟 2 字节长度
func jpegFrameLen(buf []byte) int {
	pos := 2
	for pos+1 < len(buf) {
		if buf[pos] != 0xFF {
			pos++
			continue
		}
		marker := buf[pos+1]
		if marker == 0xFF {
			pos++
			continue
		}
		if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) {
			pos += 2
			continue
		}
		if marker == 0xD9 {
			return pos + 2
		}
		if marker == 0xD8 {
			return 0 // 意外的 SOI
		}
		if pos+4 > len(buf) {
			return 0
		}
		seglen := int(uint32(buf[pos+2])<<8 | uint32(buf[pos+3]))
		if seglen < 2 {
			return 0
		}
		next := pos + 2 + seglen
		if next > len(buf) {
			return 0
		}
		if marker == 0xDA { // SOS：之后是熵编码，需扫描到下一个真 marker
			pos = next
			for pos+1 < len(buf) {
				if buf[pos] == 0xFF {
					m := buf[pos+1]
					if m == 0x00 || (m >= 0xD0 && m <= 0xD7) {
						pos += 2
						continue
					}
					if m == 0xFF {
						pos++
						continue
					}
					break
				}
				pos++
			}
			continue
		}
		pos = next
	}
	return 0
}

// ---------------------------------------------------------------- 主流程

// Runner 执行一次打包。
type Runner struct {
	Opts     Options
	progress Progress
	mu       sync.RWMutex
	LogFn    func(string)
}

// NewRunner 构造打包器。
func NewRunner(opts Options) *Runner {
	if opts.Format == "" {
		opts.Format = "jpg"
	}
	if opts.FPS <= 0 {
		opts.FPS = 20
	}
	if opts.Width <= 0 {
		opts.Width = 64
	}
	if opts.Height <= 0 {
		opts.Height = 36
	}
	if opts.JPEGQuality <= 0 {
		opts.JPEGQuality = 5
	}
	// tm_gpu 是真彩：wiki 明确颜色是 ARGB 32 位，imageFromBuffer 收
	// unpacked ARGB。所以 pal8（256 色）没必要的损失画质，默认用 rgb24。
	// pal8 仍可通过 -pix-fmt pal8 显式选择以省带宽（见 dither=none 处理）。
	if opts.PixFmt == "" {
		opts.PixFmt = "rgb24"
	}
	if opts.Fit == "" {
		opts.Fit = "pad"
	}
	if opts.FFmpeg == "" {
		opts.FFmpeg = "ffmpeg"
	}
	if opts.FFprobe == "" {
		opts.FFprobe = "ffprobe"
	}
	return &Runner{Opts: opts}
}

func (r *Runner) log(format string, args ...any) {
	if r.LogFn != nil {
		r.LogFn(fmt.Sprintf(format, args...))
	}
}

// Progress 返回当前进度快照。
func (r *Runner) Progress() Progress {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.progress
}

func (r *Runner) setProgress(fn func(*Progress)) {
	r.mu.Lock()
	fn(&r.progress)
	r.mu.Unlock()
}

// Run 执行打包。ctx 取消会杀掉 ffmpeg 子进程。
func (r *Runner) Run(ctx context.Context) (*Result, error) {
	o := r.Opts
	if err := os.MkdirAll(o.OutDir, 0o755); err != nil {
		return nil, err
	}

	// Cookie 并入 ffmpeg 的请求头。B 站高清晰度（720P 及以上）的 dash
	// 直链通常要求带登录态，否则 CDN 直接 403。
	if o.Cookie != "" {
		if o.Headers == nil {
			o.Headers = map[string]string{}
		}
		o.Headers["Cookie"] = o.Cookie
		r.log("请求头: 已附加登录 Cookie")
	}

	probe, err := Prober(o.FFprobe, o.Input, o.Headers)
	if err != nil {
		return nil, err
	}
	// 源分辨率小于目标时不放大：放大会浪费带宽且画面不会更清楚
	if probe.Width > 0 && o.Width > probe.Width {
		r.log("目标宽 %d > 源宽 %d，按源宽处理", o.Width, probe.Width)
		o.Width = probe.Width
	}
	if probe.Height > 0 && o.Height > probe.Height {
		o.Height = probe.Height
	}
	expected := int(probe.Duration*float64(o.FPS) + 0.5)
	if expected < 1 {
		expected = 1
	}
	r.setProgress(func(p *Progress) {
		p.Stage = "probing"
		p.FramesTotal = expected
		p.Duration = probe.Duration
		p.Width = o.Width
		p.Height = o.Height
		p.Audio = probe.HasAudio && o.WithAudio
	})
	r.log("源: %dx%d %s 时长 %.2fs 音频=%v", probe.Width, probe.Height, probe.Codec, probe.Duration, probe.HasAudio)

	// ---- 帧转码 ----
	writer, err := NewFrameWriter(o.OutDir)
	if err != nil {
		return nil, err
	}
	defer writer.Close()

	if err := r.transcodeVideo(ctx, writer, probe, expected); err != nil {
		return nil, err
	}

	frames := writer.Count()
	if frames == 0 {
		return nil, fmt.Errorf("ffmpeg 未产出任何帧")
	}

	// ---- 音频 ----
	// 音频源判定必须看 AudioInput：B 站 dash 的 video_url 是纯视频轨，
	// probe.HasAudio 为 false，真正的音轨在 AudioInput 上。
	audioSource := o.Input
	audioAvailable := probe.HasAudio
	if o.AudioInput != "" {
		audioSource = o.AudioInput
		audioAvailable = true
	}
	r.setProgress(func(p *Progress) { p.Audio = audioAvailable && o.WithAudio })

	var audioTracks []string
	if audioAvailable && o.WithAudio {
		r.setProgress(func(p *Progress) { p.Stage = "audio" })
		if o.AudioInput != "" {
			r.log("音频源: 独立音轨（dash）")
		}
		audioTracks, err = r.transcodeAudio(ctx, audioSource)
		if err != nil {
			r.log("音频转码失败（继续）: %v", err)
		}
	} else if o.WithAudio {
		r.log("源不含音轨且未提供 audio_url，产物无音频")
	}

	// ---- 清单 ----
	res := &Result{
		Frames:      frames,
		IndexBytes:  writer.IndexBytes(),
		PakBytes:    int64(writer.Bytes()),
		Duration:    float64(frames) / float64(o.FPS),
		Width:       o.Width,
		Height:      o.Height,
		FPS:         o.FPS,
		Format:      o.Format,
		AudioTracks: audioTracks,
	}

	r.setProgress(func(p *Progress) {
		p.Stage = "done"
		p.FramesDone = frames
		p.FramesTotal = frames
		p.BytesWritten = int64(writer.Bytes())
	})
	return res, nil
}

func (r *Runner) transcodeVideo(ctx context.Context, w *FrameWriter, probe Probe, expected int) error {
	o := r.Opts
	vf := BuildFilter(o.Width, o.Height, o.FPS, o.Fit)

	args := []string{"-hide_banner", "-nostdin", "-y"}
	args = appendHeaderArgs(args, o.Headers)

	// pal8 是 256 色调色板。ffmpeg 用 -pix_fmt pal8 直接转换时会做
	// **有序抖动**（swscale 的默认 dither）来模拟更多颜色 —— 画面上就是
	// 一层规则的全屏噪点。改用 palettegen + paletteuse=dither=none
	// 关掉抖动：画面干净，而且因为噪点本身要占像素熵，文件反而更小
	// （实测同帧 6286 -> 3863 字节）。
	if o.Format != "jpg" && o.Format != "jpeg" && o.PixFmt == "pal8" {
		vf += ",split[pga][pgb]" +
			";[pga]palettegen=max_colors=256:stats_mode=single[pal]" +
			";[pgb][pal]paletteuse=dither=none"
	}

	args = append(args, "-i", o.Input, "-an", "-sn", "-dn", "-vf", vf)
	if o.Format == "jpg" || o.Format == "jpeg" {
		args = append(args, "-q:v", strconv.Itoa(o.JPEGQuality),
			"-f", "image2pipe", "-vcodec", "mjpeg", "-")
	} else {
		args = append(args, "-pix_fmt", o.PixFmt,
			"-compression_level", "6", "-pred", "mixed",
			"-f", "image2pipe", "-vcodec", "png", "-")
	}

	cmd := exec.CommandContext(ctx, o.FFmpeg, args...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("启动 ffmpeg: %w", err)
	}

	split := NewSplitter(o.Format)
	buf := make([]byte, 64*1024)
	lastReport := time.Now()
	started := time.Now()

	for {
		n, readErr := stdout.Read(buf)
		if n > 0 {
			for _, frame := range split.feed(buf[:n]) {
				if _, err := w.Append(frame); err != nil {
					cmd.Process.Kill()
					return err
				}
			}
			done := w.Count()
			if time.Since(lastReport) >= 300*time.Millisecond {
				lastReport = time.Now()
				elapsed := time.Since(started).Seconds()
				r.setProgress(func(p *Progress) {
					p.Stage = "video"
					p.FramesDone = done
					p.BytesWritten = int64(w.Bytes())
					if elapsed > 0 {
						p.FPS = float64(done) / elapsed
					}
				})
			}
		}
		if readErr != nil {
			if readErr == io.EOF {
				break
			}
			cmd.Process.Kill()
			return readErr
		}
	}

	if err := cmd.Wait(); err != nil {
		tail := stderr.String()
		if len(tail) > 600 {
			tail = tail[len(tail)-600:]
		}
		return fmt.Errorf("ffmpeg 拆帧失败: %v: %s", err, tail)
	}
	if w.Count() == 0 {
		return fmt.Errorf("ffmpeg 未产出帧")
	}
	r.log("帧完成: %d 帧, %d 字节", w.Count(), w.Bytes())
	return nil
}

func (r *Runner) transcodeAudio(ctx context.Context, src string) ([]string, error) {
	o := r.Opts
	tracks := []struct {
		name string
		file string
		af   string
	}{
		{"mix", "audio.dfpwm", ""},
		{"left", "audio_left.dfpwm", "pan=mono|c0=c0"},
		{"right", "audio_right.dfpwm", "pan=mono|c0=c1"},
	}

	var ok []string
	for _, t := range tracks {
		args := []string{"-hide_banner", "-nostdin", "-y"}
		args = appendHeaderArgs(args, o.Headers)
		args = append(args, "-i", src, "-vn", "-sn", "-dn")
		if t.af != "" {
			args = append(args, "-af", t.af)
		}
		out := o.OutDir + string(os.PathSeparator) + t.file
		args = append(args, "-ar", "48000", "-ac", "1", "-f", "dfpwm", out)

		cmd := exec.CommandContext(ctx, o.FFmpeg, args...)
		var stderr bytes.Buffer
		cmd.Stderr = &stderr
		if err := cmd.Run(); err != nil {
			r.log("音轨 %s 失败: %s", t.name, tailOf(stderr.String(), 300))
			continue
		}
		if st, err := os.Stat(out); err == nil {
			r.log("音轨 %s: %d 字节 (%.2fs)", t.name, st.Size(),
				float64(st.Size())/AudioBytesPerSecond)
			ok = append(ok, t.file)
		}
	}
	if len(ok) == 0 {
		return nil, fmt.Errorf("所有音轨都失败")
	}
	return ok, nil
}

func tailOf(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[len(s)-n:]
}

// appendHeaderArgs 把 header map 编成 ffmpeg 的 -headers 值。
// 格式要求：每行 "Key: Value\r\n"，整体作为单个参数。
func appendHeaderArgs(args []string, headers map[string]string) []string {
	if len(headers) == 0 {
		return args
	}
	// 排序保证可复现（map 遍历顺序随机）
	keys := make([]string, 0, len(headers))
	for k := range headers {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	var sb strings.Builder
	for _, k := range keys {
		sb.WriteString(k)
		sb.WriteString(": ")
		sb.WriteString(headers[k])
		sb.WriteString("\r\n")
	}
	return append(args, "-headers", sb.String())
}
