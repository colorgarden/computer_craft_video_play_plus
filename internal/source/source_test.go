package source

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// ---------------------------------------------------------------- 本地文件

func TestResolveLocalFile(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "a.mp4")
	os.WriteFile(p, []byte("x"), 0o644)

	r := New(Options{FFprobe: "ffprobe"})
	res, err := r.Resolve(context.Background(), p)
	if err != nil {
		t.Fatal(err)
	}
	if res.Kind != KindLocal {
		t.Fatalf("kind = %s, want local", res.Kind)
	}
	if res.Path != p {
		t.Fatalf("path = %s", res.Path)
	}
}

func TestResolveFileURL(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "b.mp4")
	os.WriteFile(p, []byte("x"), 0o644)

	r := New(Options{FFprobe: "ffprobe"})
	res, err := r.Resolve(context.Background(), "file://"+p)
	if err != nil {
		t.Fatal(err)
	}
	if res.Kind != KindLocal || res.Path != p {
		t.Fatalf("got kind=%s path=%s", res.Kind, res.Path)
	}
}

// ---------------------------------------------------------------- 无回退

func TestNoFallbackWhenDisabled(t *testing.T) {
	r := New(Options{FFprobe: "/nonexistent/ffprobe", Download: false})
	_, err := r.Resolve(context.Background(), "https://example.invalid/v.mp4")
	if err == nil {
		t.Fatal("expected error")
	}
	if !strings.Contains(err.Error(), "禁用下载回退") {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestNoFallbackWithoutYtDlp(t *testing.T) {
	// /nonexistent/ffprobe 必定失败；ytdlp 留空且设成不存在
	r := New(Options{FFprobe: "/nonexistent/ffprobe", YtDlp: "", Download: true})
	// 强制清空（New 会自动从 PATH 找 yt-dlp）
	r.opts.YtDlp = ""
	_, err := r.Resolve(context.Background(), "https://example.invalid/v.mp4")
	if err == nil {
		t.Fatal("expected error")
	}
	if !strings.Contains(err.Error(), "未找到 yt-dlp") {
		t.Fatalf("unexpected error: %v", err)
	}
}

// ---------------------------------------------------------------- 两级失败信息

func TestBothPathsFailReported(t *testing.T) {
	r := New(Options{
		FFprobe:  "/nonexistent/ffprobe",
		YtDlp:    "/nonexistent/yt-dlp",
		WorkDir:  t.TempDir(),
		Download: true,
	})
	_, err := r.Resolve(context.Background(), "https://example.invalid/v.mp4")
	if err == nil {
		t.Fatal("expected error")
	}
	msg := err.Error()
	if !strings.Contains(msg, "两种方式都失败") {
		t.Fatalf("missing summary: %v", err)
	}
	if !strings.Contains(msg, "直链:") || !strings.Contains(msg, "yt-dlp:") {
		t.Fatalf("missing per-path detail: %v", err)
	}
}

// ---------------------------------------------------------------- headers

func TestDefaultHeadersForBilibili(t *testing.T) {
	h := defaultHeaders("https://xy1.mcdn.bilivideo.cn:8082/v1/x.m4s?e=abc")
	if h["Referer"] != "https://www.bilibili.com/" {
		t.Fatalf("Referer = %q", h["Referer"])
	}
	if h["User-Agent"] == "" {
		t.Fatal("missing UA")
	}

	h2 := defaultHeaders("https://example.com/v.mp4")
	if _, ok := h2["Referer"]; ok {
		t.Fatalf("Referer should not be set for generic hosts: %v", h2)
	}
}

// ---------------------------------------------------------------- 真实 ffmpeg

func haveFFmpeg(t *testing.T) (string, string) {
	t.Helper()
	ff, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("no ffmpeg")
	}
	fp, err := exec.LookPath("ffprobe")
	if err != nil {
		t.Skip("no ffprobe")
	}
	return ff, fp
}

// makeClip 生成一个 2 秒的测试视频。
func makeClip(t *testing.T, ffmpeg, path string) {
	t.Helper()
	cmd := exec.Command(ffmpeg, "-y", "-v", "error",
		"-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10:duration=2",
		"-c:v", "libx264", "-pix_fmt", "yuv420p", path)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("makeClip: %v\n%s", err, out)
	}
}

// serveFile 起一个静态 HTTP 服务，返回 server 和要请求的 URL。
func serveFile(t *testing.T, dir, name string) (*http.Server, string) {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.Handle("/", http.FileServer(http.Dir(dir)))
	srv := &http.Server{Handler: mux}
	go srv.Serve(l)
	url := "http://" + l.Addr().String() + "/" + name
	return srv, url
}

// TestDirectLinkSkippedFallback 验证可直连时不走 yt-dlp。
func TestDirectLinkSkippedFallback(t *testing.T) {
	ff, fp := haveFFmpeg(t)
	dir := t.TempDir()

	// 起一个本地 HTTP 服务提供视频
	srv, url := serveFile(t, dir, "clip.mp4")
	defer srv.Close()

	makeClip(t, ff, filepath.Join(dir, "clip.mp4"))

	r := New(Options{
		FFprobe: fp,
		// yt-dlp 指向一个必然失败的路径：如果它被调用，测试会失败
		YtDlp:    "/nonexistent/yt-dlp-should-not-run",
		WorkDir:  filepath.Join(dir, "dl"),
		Download: true,
	})
	res, err := r.Resolve(context.Background(), url)
	if err != nil {
		t.Fatal(err)
	}
	if res.Kind != KindDirect {
		t.Fatalf("kind = %s, want direct (yt-dlp must not run)", res.Kind)
	}
}

// buildFakeBin 编译一个假的 yt-dlp，稳定复现「两行输出」的行为。
//
// Windows 不能直接跑 shell 脚本，所以用 go run 生成真实 exe。
func buildFakeBin(t *testing.T, dir, filePath, title string) string {
	t.Helper()

	src := filepath.Join(dir, "fakebin_src.go")
	code := fmt.Sprintf(`package main

import (
	"fmt"
	"os"
)

func main() {
	fmt.Println(%q)
	fmt.Println(%q)
	_ = os.Stdout
}
`, filePath, title)
	if err := os.WriteFile(src, []byte(code), 0o644); err != nil {
		t.Fatalf("write fake src: %v", err)
	}

	exe := filepath.Join(dir, "fake-ytdlp")
	if os.PathSeparator == '\\' {
		exe += ".exe"
	}
	cmd := exec.Command("go", "build", "-o", exe, src)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Skipf("cannot build fake yt-dlp: %v\n%s", err, out)
	}
	return exe
}

// TestFallbackToYtDlp 验证直链探测失败时调用 yt-dlp。
func TestFallbackToYtDlp(t *testing.T) {
	ff, fp := haveFFmpeg(t)
	dir := t.TempDir()

	clip := filepath.Join(dir, "payload.mp4")
	makeClip(t, ff, clip)

	fake := buildFakeBin(t, dir, clip, "Fake Title")

	r := New(Options{
		FFprobe:  fp,
		YtDlp:    fake,
		WorkDir:  filepath.Join(dir, "dl"),
		Download: true,
	})

	_, err := r.Resolve(context.Background(), "http://127.0.0.1:1/nope.mp4")
	if err != nil {
		t.Fatalf("expected yt-dlp fallback to succeed: %v", err)
	}
}

// TestYtDlpOutputParsing 直接测 download() 的输出解析。
func TestYtDlpOutputParsing(t *testing.T) {
	ff, fp := haveFFmpeg(t)
	dir := t.TempDir()
	clip := filepath.Join(dir, "out.mp4")
	makeClip(t, ff, clip)

	fake := buildFakeBin(t, dir, clip, "Some Video Title")

	r := New(Options{
		FFprobe: fp,
		YtDlp:   fake,
		WorkDir: dir,
	})
	path, title, err := r.download(context.Background(), "https://example.invalid/x")
	if err != nil {
		t.Fatal(err)
	}
	if path != clip {
		t.Fatalf("path = %s, want %s", path, clip)
	}
	if title != "Some Video Title" {
		t.Fatalf("title = %q", title)
	}
}

// TestNewestMedia 验证目录扫描兜底。
func TestNewestMedia(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "a.txt"), []byte("x"), 0o644)
	os.WriteFile(filepath.Join(dir, "b.mp4"), []byte("x"), 0o644)
	os.WriteFile(filepath.Join(dir, "c.mkv"), []byte("x"), 0o644)

	got := newestMedia(dir)
	if got == "" {
		t.Fatal("expected a media file")
	}
	if filepath.Ext(got) != ".mp4" && filepath.Ext(got) != ".mkv" {
		t.Fatalf("picked non-media file: %s", got)
	}
}

func TestExpandBareID(t *testing.T) {
	cases := map[string]string{
		"BV1GJ411x7h7":              "https://www.bilibili.com/video/BV1GJ411x7h7",
		"bv1GJ411x7h7":              "https://www.bilibili.com/video/bv1GJ411x7h7",
		"av1074402":                 "https://www.bilibili.com/video/av1074402",
		"https://example.com/v.mp4": "https://example.com/v.mp4",
		"/var/lib/x.mp4":            "/var/lib/x.mp4",
		"BV":                        "BV",
	}
	for in, want := range cases {
		if got := expandBareID(in); got != want {
			t.Errorf("expandBareID(%q) = %q, want %q", in, got, want)
		}
	}
}
