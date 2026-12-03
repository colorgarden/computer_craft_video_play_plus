//go:build e2e

// e2e_test.go —— 真实进程级端到端：起服务器、跑真实 ffmpeg、多客户端并发读。
//
// 运行： go test -tags=e2e ./internal/httpapi/ -run TestE2E -v
//
// 这个测试刻意用 build tag 隔离，因为要启动子进程、跑 ffmpeg、耗时可到数十秒。
package httpapi

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func freePort(t *testing.T) int {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	return l.Addr().(*net.TCPAddr).Port
}

func TestE2E(t *testing.T) {
	ff, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg 不在 PATH")
	}
	fp, err := exec.LookPath("ffprobe")
	if err != nil {
		t.Skip("ffprobe 不在 PATH")
	}

	work := t.TempDir()
	// 生成 6 秒测试源，带 B 帧
	src := filepath.Join(work, "src.mp4")
	cmd := exec.Command(ff, "-y", "-v", "error",
		"-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=6",
		"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6",
		"-c:v", "libx264", "-pix_fmt", "yuv420p", "-bf", "3", "-g", "30",
		"-c:a", "aac", "-ac", "2", "-shortest", src)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("生成源失败: %v\n%s", err, out)
	}

	// 编译并启动服务器
	bin := filepath.Join(work, "ccvp.exe")
	if os.PathSeparator != '\\' {
		bin = filepath.Join(work, "ccvp")
	}
	build := exec.Command("go", "build", "-o", bin, "./cmd/ccvp")
	build.Dir = "../../"
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("编译失败: %v\n%s", err, out)
	}

	port := freePort(t)
	dataDir := filepath.Join(work, "data")
	srv := exec.Command(bin, "serve",
		"-addr", fmt.Sprintf("127.0.0.1:%d", port),
		"-data", dataDir,
		"-ffmpeg", ff, "-ffprobe", fp,
		"-max-range", "1048576")
	srv.Stdout = os.Stdout
	srv.Stderr = os.Stderr
	if err := srv.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		srv.Process.Kill()
		srv.Wait()
	}()

	base := fmt.Sprintf("http://127.0.0.1:%d", port)
	if err := waitHealthy(base, 15*time.Second); err != nil {
		t.Fatal(err)
	}

	// ---- 创建任务 ----
	body, _ := json.Marshal(map[string]any{
		"video_url": src, "w": 64, "h": 36, "fps": 20,
		"format": "jpg", "audio": true,
	})
	resp, err := http.Post(base+"/api/jobs", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusAccepted {
		b, _ := io.ReadAll(resp.Body)
		t.Fatalf("create: %d %s", resp.StatusCode, b)
	}
	var created struct {
		JobID string `json:"job_id"`
	}
	json.NewDecoder(resp.Body).Decode(&created)
	jobID := created.JobID
	t.Logf("job = %s", jobID)

	// ---- 轮询进度，同时验证「转码中可读」 ----
	var sawPartial atomic.Bool
	var framesReadyDuringRun int
	deadline := time.Now().Add(120 * time.Second)
	for time.Now().Before(deadline) {
		time.Sleep(150 * time.Millisecond)
		st, snap := getStatus(t, base, jobID)
		if st != http.StatusOK {
			t.Fatalf("status: %d", st)
		}
		if snap.Status == "running" && snap.Frames > 0 && snap.Frames < snap.Progress.FramesTotal {
			sawPartial.Store(true)
			if snap.Frames > framesReadyDuringRun {
				framesReadyDuringRun = snap.Frames
			}
		}
		if snap.Status == "completed" {
			t.Logf("完成: %d 帧, index=%d pak=%d", snap.Frames, snap.IndexSize, snap.PakSize)
			if snap.Frames < 110 || snap.Frames > 130 {
				t.Errorf("frames = %d, want ~120", snap.Frames)
			}
			if snap.Format != "jpg" {
				t.Errorf("format = %s", snap.Format)
			}
			break
		}
		if snap.Status == "error" {
			t.Fatalf("任务失败: %s", snap.Error)
		}
	}
	if !sawPartial.Load() {
		t.Log("警告: 未观察到转码中的增量可见（输入太短）")
	} else {
		t.Logf("转码中已可读 %d 帧", framesReadyDuringRun)
	}

	// ---- 验证 Range 语义 ----
	t.Run("Range", func(t *testing.T) {
		total := int64(120 * 12)

		code, hdrs, data := doRange(t, base+"/stream/"+jobID+"/frames.idx", "")
		if code != 200 || int64(len(data)) != total {
			t.Fatalf("full: %d len=%d", code, len(data))
		}
		if hdrs.Get("Accept-Ranges") != "bytes" {
			t.Fatal("missing Accept-Ranges")
		}

		code, hdrs, data = doRange(t, base+"/stream/"+jobID+"/frames.idx", "bytes=0-11")
		if code != 206 {
			t.Fatalf("range: %d", code)
		}
		if got := hdrs.Get("Content-Range"); !strings.HasPrefix(got, "bytes 0-11/") {
			t.Fatalf("Content-Range = %q", got)
		}
		if len(data) != 12 {
			t.Fatalf("len = %d", len(data))
		}

		code, _, _ = doRange(t, base+"/stream/"+jobID+"/frames.idx",
			fmt.Sprintf("bytes=%d-", total+100))
		if code != 416 {
			t.Fatalf("416: %d", code)
		}

		// 音频窗口：0.5 秒 = 3000 字节
		code, _, data = doRange(t, base+"/stream/"+jobID+"/audio.dfpwm", "bytes=0-2999")
		if code != 206 || len(data) != 3000 {
			t.Fatalf("audio: %d len=%d", code, len(data))
		}
	})

	// ---- 多客户端并发 ----
	t.Run("ConcurrentClients", func(t *testing.T) {
		const clients = 16
		const roundsPerClient = 20

		var wg sync.WaitGroup
		var errCount atomic.Int32
		var reqCount atomic.Int32

		for c := 0; c < clients; c++ {
			wg.Add(1)
			go func(c int) {
				defer wg.Done()
				for r := 0; r < roundsPerClient; r++ {
					// 每个客户端读不同的帧区间
					first := (c*7+r*11)%110 + 1
					start := int64(first-1) * 12
					code, _, idx := doRange(t,
						fmt.Sprintf("%s/stream/%s/frames.idx", base, jobID),
						fmt.Sprintf("bytes=%d-%d", start, start+119))
					if code != 206 || len(idx) != 120 {
						errCount.Add(1)
						return
					}

					// 解析索引，取首帧的 offset/length
					off := uint64(idx[0])<<56 | uint64(idx[1])<<48 | uint64(idx[2])<<40 |
						uint64(idx[3])<<32 | uint64(idx[4])<<24 | uint64(idx[5])<<16 |
						uint64(idx[6])<<8 | uint64(idx[7])
					ln := uint32(idx[8])<<24 | uint32(idx[9])<<16 |
						uint32(idx[10])<<8 | uint32(idx[11])

					code, _, frame := doRange(t,
						fmt.Sprintf("%s/stream/%s/frames.pak", base, jobID),
						fmt.Sprintf("bytes=%d-%d", off, off+uint64(ln)-1))
					if code != 206 || len(frame) != int(ln) {
						errCount.Add(1)
						return
					}
					if frame[0] != 0xFF || frame[1] != 0xD8 ||
						frame[len(frame)-2] != 0xFF || frame[len(frame)-1] != 0xD9 {
						errCount.Add(1)
						return
					}
					reqCount.Add(2)
				}
			}(c)
		}
		wg.Wait()

		if n := errCount.Load(); n > 0 {
			t.Fatalf("%d 个客户端出错", n)
		}
		t.Logf("%d 个客户端共完成 %d 次 Range 请求，全部校验通过",
			clients, reqCount.Load())
	})

	// ---- 任务复用：同参数第二次请求应 cache_hit ----
	t.Run("JobReuse", func(t *testing.T) {
		resp, err := http.Post(base+"/api/jobs", "application/json", bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("reuse: %d (want 200)", resp.StatusCode)
		}
		var reused struct {
			JobID    string `json:"job_id"`
			CacheHit bool   `json:"cache_hit"`
		}
		json.NewDecoder(resp.Body).Decode(&reused)
		if !reused.CacheHit {
			t.Fatal("expected cache_hit=true")
		}
		if reused.JobID != jobID {
			t.Fatalf("job id = %s, want %s", reused.JobID, jobID)
		}
	})

	// ---- 帧包 ----
	t.Run("FramePacket", func(t *testing.T) {
		resp, err := http.Get(fmt.Sprintf("%s/api/frames?job=%s&start=1&count=5", base, jobID))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		data, _ := io.ReadAll(resp.Body)
		if resp.StatusCode != 200 {
			t.Fatalf("code = %d", resp.StatusCode)
		}
		if string(data[0:4]) != "CCVP" {
			t.Fatalf("magic = %q", data[0:4])
		}
		if data[4] != 1 {
			t.Fatalf("version = %d", data[4])
		}
		jl := int(data[6])
		if string(data[7:7+jl]) != jobID {
			t.Fatalf("job id = %q", data[7:7+jl])
		}
		pos := 7 + jl
		cnt := uint32(data[pos+4])<<24 | uint32(data[pos+5])<<16 |
			uint32(data[pos+6])<<8 | uint32(data[pos+7])
		if cnt != 5 {
			t.Fatalf("count = %d", cnt)
		}
		pos += 8
		for i := 0; i < int(cnt); i++ {
			l := uint32(data[pos])<<24 | uint32(data[pos+1])<<16 |
				uint32(data[pos+2])<<8 | uint32(data[pos+3])
			pos += 4
			if data[pos] != 0xFF || data[pos+1] != 0xD8 {
				t.Fatalf("frame %d not JPEG", i)
			}
			pos += int(l)
		}
		if pos != len(data) {
			t.Fatalf("trailing: pos=%d len=%d", pos, len(data))
		}
	})
}

// ---------------------------------------------------------------- 工具

func waitHealthy(base string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		resp, err := http.Get(base + "/health")
		if err == nil {
			resp.Body.Close()
			if resp.StatusCode == 200 {
				return nil
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	return fmt.Errorf("服务器未在 %v 内就绪", timeout)
}

type snapT struct {
	Status   string `json:"status"`
	Frames   int    `json:"frames_ready"`
	IndexSize int64 `json:"index_bytes"`
	PakSize  int64  `json:"pak_bytes"`
	Format   string `json:"format"`
	Error    string `json:"error"`
	Progress struct {
		FramesDone  int     `json:"frames_done"`
		FramesTotal int     `json:"frames_total"`
		Stage       string  `json:"stage"`
		FPS         float64 `json:"fps"`
	} `json:"progress"`
}

func getStatus(t *testing.T, base, jobID string) (int, snapT) {
	t.Helper()
	resp, err := http.Get(base + "/api/jobs/" + jobID)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var s snapT
	json.NewDecoder(resp.Body).Decode(&s)
	return resp.StatusCode, s
}

func doRange(t *testing.T, url, rangeHdr string) (int, http.Header, []byte) {
	t.Helper()
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	if rangeHdr != "" {
		req.Header.Set("Range", rangeHdr)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, resp.Header, data
}
