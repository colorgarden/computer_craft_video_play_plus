package store

import (
	"bytes"
	"os"
	"path/filepath"
	"sync"
	"testing"
)

func TestWriterReaderRoundTrip(t *testing.T) {
	dir := t.TempDir()
	w, err := NewWriter(dir, "frames")
	if err != nil {
		t.Fatal(err)
	}

	// 20 帧，长度递增，便于校验 offset 连续性
	var payloads [][]byte
	for i := 1; i <= 20; i++ {
		p := bytes.Repeat([]byte{byte(i)}, 100+i)
		payloads = append(payloads, p)
		if _, err := w.Append(p); err != nil {
			t.Fatal(err)
		}
	}
	if w.Count() != 20 {
		t.Fatalf("count = %d, want 20", w.Count())
	}
	wantBytes := uint64(0)
	for _, p := range payloads {
		wantBytes += uint64(len(p))
	}
	if w.Bytes() != wantBytes {
		t.Fatalf("bytes = %d, want %d", w.Bytes(), wantBytes)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	r := NewReader(dir, "frames")
	if got := r.Ready(); got != 20 {
		t.Fatalf("ready = %d, want 20", got)
	}

	recs, err := r.ReadIndex(1, 5)
	if err != nil {
		t.Fatal(err)
	}
	if len(recs) != 5 {
		t.Fatalf("index len = %d, want 5", len(recs))
	}
	if recs[0].Offset != 0 {
		t.Fatalf("first offset = %d, want 0", recs[0].Offset)
	}
	if recs[0].Length != 101 {
		t.Fatalf("first length = %d, want 101", recs[0].Length)
	}
	// offset 必须首尾相接
	for i := 0; i+1 < len(recs); i++ {
		if recs[i].Offset+uint64(recs[i].Length) != recs[i+1].Offset {
			t.Fatalf("offset gap at %d", i)
		}
	}

	frames, covered, err := r.ReadFrames(3, 4)
	if err != nil {
		t.Fatal(err)
	}
	if covered != 4 {
		t.Fatalf("covered = %d, want 4", covered)
	}
	for i := range frames {
		if !bytes.Equal(frames[i], payloads[2+i]) {
			t.Fatalf("frame %d mismatch", i)
		}
	}
}

func TestPartialIndexRecordIgnored(t *testing.T) {
	dir := t.TempDir()
	w, _ := NewWriter(dir, "frames")
	for i := 0; i < 5; i++ {
		w.Append([]byte{1, 2, 3, 4})
	}
	w.Close()

	// 追加半条记录（模拟写入中途）
	f, _ := os.OpenFile(filepath.Join(dir, "frames.idx"), os.O_APPEND|os.O_WRONLY, 0o644)
	f.Write([]byte{0, 0, 0})
	f.Close()

	r := NewReader(dir, "frames")
	if got := r.Ready(); got != 5 {
		t.Fatalf("ready = %d, want 5 (partial record must be ignored)", got)
	}
}

func TestReadFramesBeyondEnd(t *testing.T) {
	dir := t.TempDir()
	w, _ := NewWriter(dir, "frames")
	for i := 0; i < 10; i++ {
		w.Append(bytes.Repeat([]byte{byte(i)}, 50))
	}
	w.Close()

	r := NewReader(dir, "frames")

	// 尾部截断：从第 9 帧取 10 帧，只应拿到 2 帧
	_, covered, err := r.ReadFrames(9, 10)
	if err != nil {
		t.Fatal(err)
	}
	if covered != 2 {
		t.Fatalf("covered = %d, want 2", covered)
	}

	// 完全越界
	_, covered, err = r.ReadFrames(50, 5)
	if err != nil {
		t.Fatal(err)
	}
	if covered != 0 {
		t.Fatalf("covered = %d, want 0", covered)
	}
}

// TestConcurrentReaders 验证多客户端并发读同一份数据。
func TestConcurrentReaders(t *testing.T) {
	dir := t.TempDir()
	w, _ := NewWriter(dir, "frames")
	const n = 100
	for i := 0; i < n; i++ {
		w.Append(bytes.Repeat([]byte{byte(i)}, 60))
	}
	w.Close()

	r := NewReader(dir, "frames")

	const readers = 32
	var wg sync.WaitGroup
	errCh := make(chan error, readers)

	for k := 0; k < readers; k++ {
		wg.Add(1)
		go func(k int) {
			defer wg.Done()
			first := (k*7)%n + 1
			frames, covered, err := r.ReadFrames(first, 8)
			if err != nil {
				errCh <- err
				return
			}
			if covered == 0 {
				errCh <- errNoFrames
				return
			}
			// 校验内容：第 first 帧应该是 (first-1) 填充
			if len(frames[0]) > 0 && frames[0][0] != byte(first-1) {
				errCh <- errBadContent
			}
		}(k)
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatal(err)
	}
}

// TestConcurrentReadDuringWrite 验证「边写边读」：
// 已落盘的帧必须立即可见，且内容完整。
func TestConcurrentReadDuringWrite(t *testing.T) {
	dir := t.TempDir()
	w, _ := NewWriter(dir, "frames")
	r := NewReader(dir, "frames")

	const total = 200
	var wg sync.WaitGroup
	stop := make(chan struct{})

	// 读者：持续读已就绪的帧
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			select {
			case <-stop:
				return
			default:
			}
			ready := r.Ready()
			if ready > 0 {
				frames, covered, err := r.ReadFrames(1, ready)
				if err != nil {
					t.Error(err)
					return
				}
				for i := 0; i < covered; i++ {
					if len(frames[i]) != 40 {
						t.Errorf("frame %d len = %d, want 40", i, len(frames[i]))
						return
					}
				}
			}
		}
	}()

	// 写者
	for i := 0; i < total; i++ {
		if _, err := w.Append(bytes.Repeat([]byte{byte(i)}, 40)); err != nil {
			t.Fatal(err)
		}
	}
	close(stop)
	wg.Wait()
	w.Close()

	if got := r.Ready(); got != total {
		t.Fatalf("final ready = %d, want %d", got, total)
	}
}

func TestValidateMagic(t *testing.T) {
	jpeg := append([]byte{0xFF, 0xD8}, bytes.Repeat([]byte{0}, 20)...)
	jpeg = append(jpeg, 0xFF, 0xD9)
	if err := ValidateMagic("jpg", jpeg); err != nil {
		t.Fatalf("valid jpeg rejected: %v", err)
	}
	if err := ValidateMagic("jpg", jpeg[:len(jpeg)-2]); err == nil {
		t.Fatal("truncated jpeg accepted")
	}

	png := append([]byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}, bytes.Repeat([]byte{0}, 20)...)
	if err := ValidateMagic("png", png); err != nil {
		t.Fatalf("valid png rejected: %v", err)
	}
	if err := ValidateMagic("png", []byte{1, 2, 3, 4, 5, 6, 7, 8}); err == nil {
		t.Fatal("bad png accepted")
	}
}

var (
	errNoFrames   = errString("no frames returned")
	errBadContent = errString("bad frame content")
)

type errString string

func (e errString) Error() string { return string(e) }
