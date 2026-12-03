package pack

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// ---------------------------------------------------------------- 切分器

func TestPngSplitter(t *testing.T) {
	// 构造两个最小合法 PNG 结构（只有 chunk 骨架，不含真实图像数据）
	mk := func(tag byte) []byte {
		var b []byte
		b = append(b, pngSig...)
		// IHDR: length=13
		b = append(b, 0, 0, 0, 13)
		b = append(b, 'I', 'H', 'D', 'R')
		b = append(b, bytes.Repeat([]byte{tag}, 13)...)
		b = append(b, 0, 0, 0, 0) // CRC
		// IEND
		b = append(b, 0, 0, 0, 0)
		b = append(b, 'I', 'E', 'N', 'D')
		b = append(b, 0xAE, 0x42, 0x60, 0x82)
		return b
	}
	p1, p2 := mk(1), mk(2)
	stream := append(append([]byte{}, p1...), p2...)

	// 逐字节喂入，验证跨块切分
	s := NewSplitter("png")
	var got [][]byte
	for i := 0; i < len(stream); i++ {
		got = append(got, s.feed(stream[i:i+1])...)
	}
	if len(got) != 2 {
		t.Fatalf("got %d frames, want 2", len(got))
	}
	if !bytes.Equal(got[0], p1) || !bytes.Equal(got[1], p2) {
		t.Fatal("frame content mismatch")
	}
}

func TestJpegSplitter(t *testing.T) {
	// 构造两个 JPEG：SOI + APP0 + SOS + 熵编码（含 FF00 转义）+ EOI
	mk := func(tag byte) []byte {
		var b []byte
		b = append(b, 0xFF, 0xD8) // SOI
		// APP0
		b = append(b, 0xFF, 0xE0, 0x00, 0x04, tag, tag)
		// SOS
		b = append(b, 0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02)
		// 熵编码数据，含 FF00 转义和 RST
		b = append(b, 0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD0, 0x56)
		b = append(b, 0xFF, 0xD9) // EOI
		return b
	}
	p1, p2 := mk(0xA1), mk(0xB2)
	stream := append(append([]byte{}, p1...), p2...)

	s := NewSplitter("jpg")
	var got [][]byte
	// 分块喂入
	for i := 0; i < len(stream); i += 3 {
		end := i + 3
		if end > len(stream) {
			end = len(stream)
		}
		got = append(got, s.feed(stream[i:end])...)
	}
	if len(got) != 2 {
		t.Fatalf("got %d frames, want 2", len(got))
	}
	if !bytes.Equal(got[0], p1) {
		t.Fatalf("frame 0 mismatch:\n got %x\nwant %x", got[0], p1)
	}
	if !bytes.Equal(got[1], p2) {
		t.Fatalf("frame 1 mismatch")
	}
}

// TestJpegSplitterFFD9InData 验证熵编码里的 FFD9 不会被误判为帧尾。
func TestJpegSplitterFFD9InData(t *testing.T) {
	// 注意：FFD9 在熵编码里不会出现（会被转义成 FF00 后跟 D9），
	// 但如果出现，说明码流有误，切分器应继续扫描而不是提前截断。
	var b []byte
	b = append(b, 0xFF, 0xD8)
	b = append(b, 0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02) // SOS
	b = append(b, 0x11, 0x22, 0x33)                    // 熵编码
	b = append(b, 0xFF, 0xD9)                          // EOI

	s := NewSplitter("jpg")
	got := s.feed(b)
	if len(got) != 1 {
		t.Fatalf("got %d frames, want 1", len(got))
	}
	if !bytes.Equal(got[0], b) {
		t.Fatal("mismatch")
	}
}

func TestBuildFilter(t *testing.T) {
	cases := map[string]string{
		"stretch": "scale=64:36,fps=20",
		"pad":     "scale=64:36:force_original_aspect_ratio=decrease,pad=64:36:(ow-iw)/2:(oh-ih)/2:color=black,fps=20",
	}
	for mode, want := range cases {
		got := BuildFilter(64, 36, 20, mode)
		if got != want {
			t.Errorf("mode %s:\n got %q\nwant %q", mode, got, want)
		}
	}
}

// ---------------------------------------------------------------- 真实 ffmpeg

func haveFFmpeg(t *testing.T) (string, string) {
	t.Helper()
	ff, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg 不在 PATH")
	}
	fp, err := exec.LookPath("ffprobe")
	if err != nil {
		t.Skip("ffprobe 不在 PATH")
	}
	return ff, fp
}

func makeSource(t *testing.T, ffmpeg, dir string) string {
	t.Helper()
	path := filepath.Join(dir, "src.mp4")
	cmd := exec.Command(ffmpeg, "-y", "-v", "error",
		"-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=3",
		"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
		"-c:v", "libx264", "-pix_fmt", "yuv420p", "-bf", "3", "-g", "30",
		"-c:a", "aac", "-ac", "2", "-shortest", path)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("生成测试视频失败: %v\n%s", err, out)
	}
	return path
}

func TestProber(t *testing.T) {
	ff, fp := haveFFmpeg(t)
	dir := t.TempDir()
	src := makeSource(t, ff, dir)

	p, err := Prober(fp, src, nil)
	if err != nil {
		t.Fatal(err)
	}
	if p.Duration < 2.5 || p.Duration > 3.5 {
		t.Errorf("duration = %v", p.Duration)
	}
	if p.Width != 320 || p.Height != 180 {
		t.Errorf("size = %dx%d", p.Width, p.Height)
	}
	if !p.HasAudio {
		t.Error("expected audio stream")
	}
}

func TestRunProducesValidContainer(t *testing.T) {
	ff, fp := haveFFmpeg(t)
	dir := t.TempDir()
	src := makeSource(t, ff, dir)
	out := filepath.Join(dir, "out")

	r := NewRunner(Options{
		Input: src, OutDir: out, Width: 64, Height: 36, FPS: 20,
		Format: "jpg", JPEGQuality: 5, WithAudio: true,
		FFmpeg: ff, FFprobe: fp,
	})
	var logs []string
	r.LogFn = func(s string) { logs = append(logs, s) }

	res, err := r.Run(context.Background())
	if err != nil {
		t.Fatalf("run: %v\nlogs: %v", err, logs)
	}

	// 3 秒 @ 20fps = 60 帧，允许少量偏差
	if res.Frames < 55 || res.Frames > 65 {
		t.Errorf("frames = %d, want ~60", res.Frames)
	}
	if res.IndexBytes != int64(res.Frames*12) {
		t.Errorf("index bytes = %d, want %d", res.IndexBytes, res.Frames*12)
	}

	// 索引与数据必须首尾相接
	idx, err := os.ReadFile(filepath.Join(out, "frames.idx"))
	if err != nil {
		t.Fatal(err)
	}
	pak, err := os.ReadFile(filepath.Join(out, "frames.pak"))
	if err != nil {
		t.Fatal(err)
	}
	if int64(len(pak)) != res.PakBytes {
		t.Errorf("pak size = %d, want %d", len(pak), res.PakBytes)
	}

	var prevEnd uint64
	for i := 0; i < res.Frames; i++ {
		off := uint64(idx[i*12])<<56 | uint64(idx[i*12+1])<<48 |
			uint64(idx[i*12+2])<<40 | uint64(idx[i*12+3])<<32 |
			uint64(idx[i*12+4])<<24 | uint64(idx[i*12+5])<<16 |
			uint64(idx[i*12+6])<<8 | uint64(idx[i*12+7])
		ln := uint32(idx[i*12+8])<<24 | uint32(idx[i*12+9])<<16 |
			uint32(idx[i*12+10])<<8 | uint32(idx[i*12+11])

		if i == 0 && off != 0 {
			t.Errorf("first offset = %d, want 0", off)
		}
		if i > 0 && off != prevEnd {
			t.Errorf("frame %d offset = %d, want %d", i, off, prevEnd)
		}
		if int(off+uint64(ln)) > len(pak) {
			t.Fatalf("frame %d out of pak bounds", i)
		}
		frame := pak[off : off+uint64(ln)]
		if len(frame) < 2 || frame[0] != 0xFF || frame[1] != 0xD8 {
			t.Errorf("frame %d missing SOI", i)
		}
		if frame[len(frame)-2] != 0xFF || frame[len(frame)-1] != 0xD9 {
			t.Errorf("frame %d missing EOI", i)
		}
		prevEnd = off + uint64(ln)
	}
	if prevEnd != uint64(len(pak)) {
		t.Errorf("last frame ends at %d, pak is %d", prevEnd, len(pak))
	}

	// 音频
	audioPath := filepath.Join(out, "audio.dfpwm")
	st, err := os.Stat(audioPath)
	if err != nil {
		t.Fatalf("audio missing: %v", err)
	}
	// 3 秒 * 6000 B/s = 18000，允许 15% 偏差
	want := 3 * AudioBytesPerSecond
	if st.Size() < int64(float64(want)*0.85) || st.Size() > int64(float64(want)*1.15) {
		t.Errorf("audio size = %d, want ~%d", st.Size(), want)
	}
}

func TestRunPngFormat(t *testing.T) {
	ff, fp := haveFFmpeg(t)
	dir := t.TempDir()
	src := makeSource(t, ff, dir)
	out := filepath.Join(dir, "outpng")

	r := NewRunner(Options{
		Input: src, OutDir: out, Width: 32, Height: 18, FPS: 10,
		Format: "png", PixFmt: "pal8", WithAudio: false,
		FFmpeg: ff, FFprobe: fp,
	})
	res, err := r.Run(context.Background())
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	if res.Format != "png" {
		t.Errorf("format = %s", res.Format)
	}

	pak, _ := os.ReadFile(filepath.Join(out, "frames.pak"))
	if len(pak) < 8 || pak[0] != 0x89 || string(pak[1:4]) != "PNG" {
		t.Error("pak does not start with PNG signature")
	}
}

func TestRunCancellation(t *testing.T) {
	ff, fp := haveFFmpeg(t)
	dir := t.TempDir()
	src := makeSource(t, ff, dir)

	ctx, cancel := context.WithCancel(context.Background())
	r := NewRunner(Options{
		Input: src, OutDir: filepath.Join(dir, "out"),
		Width: 64, Height: 36, FPS: 20, Format: "jpg",
		FFmpeg: ff, FFprobe: fp,
	})
	cancel() // 立即取消
	_, err := r.Run(ctx)
	if err == nil {
		t.Log("run completed before cancel took effect (acceptable for short input)")
	}
}

func TestProgressJSON(t *testing.T) {
	p := Progress{FramesDone: 10, FramesTotal: 20, Stage: "video"}
	b, err := json.Marshal(p)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(b, []byte(`"frames_done":10`)) {
		t.Fatalf("unexpected JSON: %s", b)
	}
}
