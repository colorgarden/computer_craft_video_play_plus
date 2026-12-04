// ccvp —— computer_craft_video_play_plus 后端
//
// 一个进程同时承担两件事：
//   1. 打包（ffmpeg 转帧 + 转 DFPWM）
//   2. 服务（RFC 7233 Range，供多个 CC 客户端并发读取）
//
// 用法：
//
//	ccvp serve                         启动服务（默认 :8080）
//	ccvp serve -addr :9000 -data ./data
//	ccvp pack video.mp4 -o out         命令行打包（等价于 tools/pack.py）
//	ccvp pack "https://www.bilibili.com/video/BV..." -o out
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"syscall"
	"time"

	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/httpapi"
	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/jobs"
	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/pack"
)

const version = "1.0.0"

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(1)
	}
	switch os.Args[1] {
	case "serve":
		cmdServe(os.Args[2:])
	case "pack":
		cmdPack(os.Args[2:])
	case "version", "-v", "--version":
		fmt.Printf("ccvp %s (%s/%s)\n", version, runtime.GOOS, runtime.GOARCH)
	case "help", "-h", "--help":
		usage()
	default:
		fmt.Fprintf(os.Stderr, "未知命令: %s\n\n", os.Args[1])
		usage()
		os.Exit(1)
	}
}

func usage() {
	fmt.Print(`ccvp — computer_craft_video_play_plus backend

Usage:
  ccvp serve [options]          启动 HTTP 服务（打包 + Range）
  ccvp pack <input> -o <dir>    命令行打包
  ccvp version
  ccvp help

Serve options:
  -addr :8080           监听地址
  -data ./data          产物根目录
  -ttl 2h               任务保留时长
  -max-jobs 64          同时保留的任务上限
  -max-range 8388608    单次 Range 上限（字节，0=不限）
  -ffmpeg ffmpeg        ffmpeg 路径
  -ffprobe ffprobe      ffprobe 路径
  -cors                 开启 CORS（默认开）
  -verbose              详细日志

Pack options:
  -o <dir>              输出目录（必填）
  -w 64 -h 36           目标分辨率
  -fps 20               抽帧帧率
  -format jpg           jpg（DirectGPU）| png（tm_gpu）
  -q 5                  JPEG 质量 2..31
  -pix-fmt pal8         png 像素格式
  -fit pad              pad | fit | stretch
  -no-audio             不转音频
-audio-src <path>    独立音频源（B 站 dash 音视频分离）
  -ffmpeg / -ffprobe
`)
}

func findBin(name string) string {
	if p, err := exec.LookPath(name); err == nil {
		return p
	}
	return name
}

func cmdServe(args []string) {
	fs := flag.NewFlagSet("serve", flag.ExitOnError)
	addr := fs.String("addr", ":8080", "监听地址")
	data := fs.String("data", "./data", "产物根目录")
	ttl := fs.Duration("ttl", 2*time.Hour, "任务保留时长")
	maxJobs := fs.Int("max-jobs", 64, "任务上限")
	maxRange := fs.Int64("max-range", 8*1024*1024, "单次 Range 上限")
	ffmpeg := fs.String("ffmpeg", "", "ffmpeg 路径")
	ffprobe := fs.String("ffprobe", "", "ffprobe 路径")
	ytdlp := fs.String("yt-dlp", "", "yt-dlp 路径（留空则从 PATH 找，找不到就不回退）")
	cors := fs.Bool("cors", true, "开启 CORS")
	verbose := fs.Bool("verbose", false, "详细日志")
	fs.Parse(args)

	ff := *ffmpeg
	if ff == "" {
		ff = findBin("ffmpeg")
	}
	fp := *ffprobe
	if fp == "" {
		fp = findBin("ffprobe")
	}
	yd := *ytdlp
	if yd == "" {
		// 找不到就留空：source 层会跳过 yt-dlp 回退
		if p, err := exec.LookPath("yt-dlp"); err == nil {
			yd = p
		}
	}

	root, err := filepath.Abs(*data)
	if err != nil {
		log.Fatalf("data 路径无效: %v", err)
	}

	mgr, err := jobs.NewManager(root, *ttl, *maxJobs, ff, fp, yd)
	if err != nil {
		log.Fatalf("初始化失败: %v", err)
	}
	defer mgr.Close()

	handler := httpapi.New(httpapi.Config{
		Jobs:       mgr,
		MaxRange:   *maxRange,
		EnableCORS: *cors,
	})

	srv := &http.Server{
		Addr:              *addr,
		Handler:           logMiddleware(handler, *verbose),
		ReadHeaderTimeout: 10 * time.Second,
		// 不设 WriteTimeout：Range 响应可能持续很久（慢速 CC 客户端）
		IdleTimeout: 120 * time.Second,
	}

	log.Printf("ccvp %s", version)
	log.Printf("  地址: http://%s", displayAddr(*addr))
	log.Printf("  数据: %s", root)
	log.Printf("  ffmpeg: %s", ff)
	log.Printf("  TTL: %v  任务上限: %d  Range 上限: %d", *ttl, *maxJobs, *maxRange)

	go func() {
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("监听失败: %v", err)
		}
	}()

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	<-sig

	log.Print("正在关闭...")
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	srv.Shutdown(ctx)
}

func displayAddr(addr string) string {
	if len(addr) > 0 && addr[0] == ':' {
		return "127.0.0.1" + addr
	}
	return addr
}

func logMiddleware(next http.Handler, verbose bool) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		next.ServeHTTP(w, r)
		if verbose {
			log.Printf("%s %s %s (%v)", r.RemoteAddr, r.Method, r.URL.Path, time.Since(start))
		}
	})
}

func cmdPack(args []string) {
	fs := flag.NewFlagSet("pack", flag.ExitOnError)
	out := fs.String("o", "", "输出目录")
	w := fs.Int("w", 64, "目标宽")
	h := fs.Int("h", 36, "目标高")
	fps := fs.Int("fps", 20, "抽帧帧率")
	format := fs.String("format", "jpg", "jpg | png")
	q := fs.Int("q", 5, "JPEG 质量")
	pixFmt := fs.String("pix-fmt", "", "png 像素格式：rgb24（默认，真彩）| pal8（256 色）")
	fit := fs.String("fit", "pad", "pad | fit | stretch")
	noAudio := fs.Bool("no-audio", false, "不转音频")
	audioSrc := fs.String("audio-src", "", "独立音频源（B 站 dash 音视频分离时用）")
	ffmpeg := fs.String("ffmpeg", "", "ffmpeg 路径")
	ffprobe := fs.String("ffprobe", "", "ffprobe 路径")
	fs.Parse(args)

	if fs.NArg() < 1 {
		fmt.Fprintln(os.Stderr, "缺少输入文件")
		os.Exit(1)
	}
	if *out == "" {
		fmt.Fprintln(os.Stderr, "缺少 -o 输出目录")
		os.Exit(1)
	}

	ff := *ffmpeg
	if ff == "" {
		ff = findBin("ffmpeg")
	}
	fp := *ffprobe
	if fp == "" {
		fp = findBin("ffprobe")
	}

	runner := pack.NewRunner(pack.Options{
		Input:       fs.Arg(0),
		AudioInput:  *audioSrc,
		OutDir:      *out,
		Width:       *w,
		Height:      *h,
		FPS:         *fps,
		Format:      *format,
		JPEGQuality: *q,
		PixFmt:      *pixFmt,
		Fit:         *fit,
		WithAudio:   !*noAudio,
		FFmpeg:      ff,
		FFprobe:     fp,
	})
	runner.LogFn = func(line string) { log.Printf("[pack] %s", line) }

	res, err := runner.Run(context.Background())
	if err != nil {
		log.Fatalf("打包失败: %v", err)
	}
	fmt.Printf("\n完成:\n")
	fmt.Printf("  帧数: %d\n", res.Frames)
	fmt.Printf("  索引: %d 字节\n", res.IndexBytes)
	fmt.Printf("  数据: %d 字节\n", res.PakBytes)
	fmt.Printf("  时长: %.2fs  %dx%d @%dfps  %s\n", res.Duration, res.Width, res.Height, res.FPS, res.Format)
	if len(res.AudioTracks) > 0 {
		fmt.Printf("  音频: %v\n", res.AudioTracks)
	}
}
