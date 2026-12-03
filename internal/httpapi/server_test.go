package httpapi

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"

	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/jobs"
	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/store"
)

// newTestServer 构造一个已注入假任务的服务器。
func newTestServer(t *testing.T, frames int, format string) (*Server, string) {
	t.Helper()
	root := t.TempDir()
	mgr, err := jobs.NewManager(root, 3600*1e9, 16, "ffmpeg", "ffprobe", "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(mgr.Close)

	srv := New(Config{Jobs: mgr, MaxRange: 1 << 20, EnableCORS: true})
	return srv, root
}

// seedJob 直接往任务目录写帧数据，绕过 ffmpeg。
func seedJob(t *testing.T, root string, jobID string, frames int, format string) {
	t.Helper()
	dir := filepath.Join(root, jobID)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	w, err := store.NewWriter(dir, "frames")
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < frames; i++ {
		var f []byte
		if format == "jpg" {
			f = append([]byte{0xFF, 0xD8}, bytes.Repeat([]byte{byte(i)}, 60)...)
			f = append(f, 0xFF, 0xD9)
		} else {
			f = append([]byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A},
				bytes.Repeat([]byte{byte(i)}, 60)...)
		}
		if _, err := w.Append(f); err != nil {
			t.Fatal(err)
		}
	}
	w.Close()

	// 音频占位
	os.WriteFile(filepath.Join(dir, "audio.dfpwm"), bytes.Repeat([]byte{0x80}, 6000), 0o644)
}

// ---------------------------------------------------------------- Range

func TestParseRange(t *testing.T) {
	cases := []struct {
		header     string
		total      int64
		start, end int64
		ok         bool
	}{
		{"bytes=0-99", 1000, 0, 99, true},
		{"bytes=500-", 1000, 500, 999, true},
		{"bytes=-100", 1000, 900, 999, true},
		{"bytes=900-2000", 1000, 900, 999, true},
		{"bytes=2000-", 1000, 0, 0, false},
		{"bytes=abc", 1000, 0, 0, false},
		{"items=0-1", 1000, 0, 0, false},
		{"bytes=0-99,200-299", 1000, 0, 99, true}, // 只取第一段
		{"bytes=-0", 1000, 0, 0, false},
		{"bytes=5-3", 1000, 0, 0, false},
	}
	for _, c := range cases {
		s, e, ok := parseRange(c.header, c.total)
		if ok != c.ok || (ok && (s != c.start || e != c.end)) {
			t.Errorf("parseRange(%q) = (%d,%d,%v), want (%d,%d,%v)",
				c.header, s, e, ok, c.start, c.end, c.ok)
		}
	}
}

func TestServeRangeFullAndPartial(t *testing.T) {
	srv, root := newTestServer(t, 50, "jpg")
	seedJob(t, root, "job1", 50, "jpg")

	// 需要让 manager 认识这个任务，这里用真实的 Create 会启动 ffmpeg，
	// 所以直接测 serveRange（不经过 job 查找）。
	path := filepath.Join(root, "job1", "frames.idx")
	total := int64(50 * store.RecordSize)

	// 无 Range
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/x", nil)
	serveRange(rec, req, path, 0)
	if rec.Code != http.StatusOK {
		t.Fatalf("full: code = %d", rec.Code)
	}
	if rec.Body.Len() != int(total) {
		t.Fatalf("full: len = %d, want %d", rec.Body.Len(), total)
	}
	if rec.Header().Get("Accept-Ranges") != "bytes" {
		t.Fatal("missing Accept-Ranges")
	}

	// 单区间
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/x", nil)
	req.Header.Set("Range", "bytes=0-11")
	serveRange(rec, req, path, 0)
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("range: code = %d", rec.Code)
	}
	want := fmt.Sprintf("bytes 0-11/%d", total)
	if got := rec.Header().Get("Content-Range"); got != want {
		t.Fatalf("Content-Range = %q, want %q", got, want)
	}
	if rec.Body.Len() != 12 {
		t.Fatalf("range len = %d", rec.Body.Len())
	}

	// 越界 416
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/x", nil)
	req.Header.Set("Range", fmt.Sprintf("bytes=%d-", total+100))
	serveRange(rec, req, path, 0)
	if rec.Code != http.StatusRequestedRangeNotSatisfiable {
		t.Fatalf("416: code = %d", rec.Code)
	}
	if got := rec.Header().Get("Content-Range"); got != fmt.Sprintf("bytes */%d", total) {
		t.Fatalf("416 Content-Range = %q", got)
	}

	// HEAD
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodHead, "/x", nil)
	serveRange(rec, req, path, 0)
	if rec.Code != http.StatusOK {
		t.Fatalf("head: code = %d", rec.Code)
	}
	if rec.Body.Len() != 0 {
		t.Fatalf("head body = %d, want 0", rec.Body.Len())
	}

	// MaxRange 截断
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/x", nil)
	req.Header.Set("Range", "bytes=0-9999")
	serveRange(rec, req, path, 100)
	if rec.Body.Len() != 100 {
		t.Fatalf("maxrange len = %d, want 100", rec.Body.Len())
	}

	_ = srv
}

// TestConcurrentClients 模拟多个 CC 客户端同时请求不同区间。
func TestConcurrentClients(t *testing.T) {
	_, root := newTestServer(t, 100, "jpg")
	seedJob(t, root, "job2", 100, "jpg")
	path := filepath.Join(root, "job2", "frames.pak")

	const clients = 24
	var wg sync.WaitGroup
	errCh := make(chan error, clients)

	for c := 0; c < clients; c++ {
		wg.Add(1)
		go func(c int) {
			defer wg.Done()
			for round := 0; round < 10; round++ {
				start := int64((c*37 + round*53) % 2000)
				end := start + 99
				rec := httptest.NewRecorder()
				req := httptest.NewRequest(http.MethodGet, "/x", nil)
				req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", start, end))
				serveRange(rec, req, path, 0)

				if rec.Code != http.StatusPartialContent {
					errCh <- fmt.Errorf("client %d: code %d", c, rec.Code)
					return
				}
				if rec.Body.Len() != 100 {
					errCh <- fmt.Errorf("client %d: len %d", c, rec.Body.Len())
					return
				}
			}
		}(c)
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatal(err)
	}
}

// ---------------------------------------------------------------- 帧包

func TestFramePacketFormat(t *testing.T) {
	_, root := newTestServer(t, 40, "jpg")
	seedJob(t, root, "job3", 40, "jpg")

	// 直接用 store 读，校验帧包格式
	r := store.NewReader(filepath.Join(root, "job3"), "frames")
	frames, covered, err := r.ReadFrames(1, 5)
	if err != nil {
		t.Fatal(err)
	}
	if covered != 5 {
		t.Fatalf("covered = %d", covered)
	}
	if len(frames[0]) < 2 || frames[0][0] != 0xFF || frames[0][1] != 0xD8 {
		t.Fatal("frame 0 is not JPEG")
	}

	// 手工组包，校验格式与 CC 端解析一致
	jobID := []byte("job3")
	var buf []byte
	buf = append(buf, 'C', 'C', 'V', 'P', 1, 0, byte(len(jobID)))
	buf = append(buf, jobID...)
	buf = binary.BigEndian.AppendUint32(buf, 1)
	buf = binary.BigEndian.AppendUint32(buf, uint32(covered))
	for _, f := range frames {
		buf = binary.BigEndian.AppendUint32(buf, uint32(len(f)))
		buf = append(buf, f...)
	}

	// 解析回来
	if string(buf[0:4]) != "CCVP" {
		t.Fatal("bad magic")
	}
	if buf[4] != 1 {
		t.Fatal("bad version")
	}
	jl := int(buf[6])
	if string(buf[7:7+jl]) != "job3" {
		t.Fatal("bad job id")
	}
	pos := 7 + jl
	first := binary.BigEndian.Uint32(buf[pos : pos+4])
	cnt := binary.BigEndian.Uint32(buf[pos+4 : pos+8])
	if first != 1 || cnt != 5 {
		t.Fatalf("first=%d cnt=%d", first, cnt)
	}
	pos += 8
	var got [][]byte
	for i := 0; i < int(cnt); i++ {
		l := binary.BigEndian.Uint32(buf[pos : pos+4])
		pos += 4
		got = append(got, buf[pos:pos+int(l)])
		pos += int(l)
	}
	if pos != len(buf) {
		t.Fatalf("trailing bytes: pos=%d len=%d", pos, len(buf))
	}
	for i := range got {
		if !bytes.Equal(got[i], frames[i]) {
			t.Fatalf("frame %d mismatch", i)
		}
	}
}

// ---------------------------------------------------------------- 路由

func TestHealthAndIndex(t *testing.T) {
	srv, _ := newTestServer(t, 0, "jpg")

	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/health", nil))
	if rec.Code != http.StatusOK || rec.Body.String() != "ok" {
		t.Fatalf("health: %d %q", rec.Code, rec.Body.String())
	}

	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("index: %d", rec.Code)
	}
	if !bytes.Contains(rec.Body.Bytes(), []byte("/api/jobs")) {
		t.Fatal("index page missing API docs")
	}
}

func TestUnknownJobReturns404(t *testing.T) {
	srv, _ := newTestServer(t, 0, "jpg")
	for _, path := range []string{
		"/api/jobs/nope",
		"/stream/nope/frames.idx",
		"/api/frames?job=nope",
	} {
		rec := httptest.NewRecorder()
		srv.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
		if rec.Code != http.StatusNotFound {
			t.Errorf("%s: code = %d, want 404", path, rec.Code)
		}
	}
}

func TestForbiddenFile(t *testing.T) {
	srv, _ := newTestServer(t, 0, "jpg")
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/stream/x/secret.txt", nil))
	if rec.Code != http.StatusForbidden {
		t.Fatalf("code = %d, want 403", rec.Code)
	}
}

func TestCreateJobValidation(t *testing.T) {
	srv, _ := newTestServer(t, 0, "jpg")

	cases := []struct {
		body string
		code int
	}{
		{`{}`, 400},
		{`{"video_url":"x","w":99999}`, 400},
		{`{"video_url":"x","fps":999}`, 400},
		{`{"video_url":"x","format":"gif"}`, 400},
		{`not json`, 400},
	}
	for _, c := range cases {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodPost, "/api/jobs",
			io.NopCloser(bytes.NewBufferString(c.body)))
		srv.ServeHTTP(rec, req)
		if rec.Code != c.code {
			t.Errorf("body %q: code = %d, want %d", c.body, rec.Code, c.code)
		}
	}
}

func TestCORSHeaders(t *testing.T) {
	srv, _ := newTestServer(t, 0, "jpg")
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/health", nil))
	if rec.Header().Get("Access-Control-Allow-Origin") != "*" {
		t.Fatal("missing CORS header")
	}

	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, httptest.NewRequest(http.MethodOptions, "/api/jobs", nil))
	if rec.Code != http.StatusNoContent {
		t.Fatalf("options: %d", rec.Code)
	}
}

// ---------------------------------------------------------------- 任务复用

// TestJobSignatureReuse 验证相同参数只创建一个任务。
func TestJobSignatureReuse(t *testing.T) {
	root := t.TempDir()
	mgr, err := jobs.NewManager(root, 3600*1e9, 16, "ffmpeg", "ffprobe", "")
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.Close()

	// 用不存在的输入，Create 仍会成功（异步失败），但签名复用可测
	opts := jobsTestOptions("same.mp4")
	j1, reused1, err := mgr.Create(opts)
	if err != nil {
		t.Fatal(err)
	}
	if reused1 {
		t.Fatal("first create should not be reused")
	}

	j2, reused2, err := mgr.Create(opts)
	if err != nil {
		t.Fatal(err)
	}
	if !reused2 {
		t.Fatal("second create with same params should be reused")
	}
	if j1.ID != j2.ID {
		t.Fatalf("job ids differ: %s vs %s", j1.ID, j2.ID)
	}

	// 参数不同则应新建
	opts2 := opts
	opts2.Width = 128
	j3, reused3, err := mgr.Create(opts2)
	if err != nil {
		t.Fatal(err)
	}
	if reused3 {
		t.Fatal("different params should not be reused")
	}
	if j3.ID == j1.ID {
		t.Fatal("different params got same id")
	}

	// audio_url 必须参与签名：同一个视频换音轨是不同产物。
	// 漏掉它会让后来「带音频」的请求复用之前「无音频」的任务，播放静音。
	opts3 := opts
	opts3.AudioInput = "https://example.com/a.m4s"
	j4, reused4, err := mgr.Create(opts3)
	if err != nil {
		t.Fatal(err)
	}
	if reused4 {
		t.Fatal("adding audio_url should not reuse the silent job")
	}
	if j4.ID == j1.ID {
		t.Fatal("audio_url variant got same id as silent job")
	}

	// 同一个 audio_url 再次请求应复用
	j5, reused5, err := mgr.Create(opts3)
	if err != nil {
		t.Fatal(err)
	}
	if !reused5 || j5.ID != j4.ID {
		t.Fatalf("same audio_url should reuse: reused=%v id=%s vs %s",
			reused5, j5.ID, j4.ID)
	}
}

func TestIndexSliceJSON(t *testing.T) {
	_, root := newTestServer(t, 30, "jpg")
	seedJob(t, root, "job4", 30, "jpg")

	r := store.NewReader(filepath.Join(root, "job4"), "frames")
	recs, err := r.ReadIndex(1, 4)
	if err != nil {
		t.Fatal(err)
	}
	if len(recs) != 4 {
		t.Fatalf("len = %d", len(recs))
	}
	b, _ := json.Marshal(recs)
	if !bytes.Contains(b, []byte("Offset")) && !bytes.Contains(b, []byte("offset")) {
		t.Logf("records: %s", b)
	}
	_ = strconv.Itoa(0)
}
