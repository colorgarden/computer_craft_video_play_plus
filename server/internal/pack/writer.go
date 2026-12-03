package pack

import (
	"os"
	"path/filepath"
	"sync"

	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/store"
)

// FrameWriter 包装 store.Writer，提供 pack 层需要的额外统计。
type FrameWriter struct {
	w     *store.Writer
	mu    sync.Mutex
	count int
	bytes uint64
}

// NewFrameWriter 在 dir 下创建 frames.pak / frames.idx。
func NewFrameWriter(dir string) (*FrameWriter, error) {
	w, err := store.NewWriter(dir, "frames")
	if err != nil {
		return nil, err
	}
	return &FrameWriter{w: w}, nil
}

// Append 追加一帧。
func (f *FrameWriter) Append(frame []byte) (int, error) {
	n, err := f.w.Append(frame)
	if err != nil {
		return n, err
	}
	f.mu.Lock()
	f.count = n
	f.bytes = f.w.Bytes()
	f.mu.Unlock()
	return n, nil
}

// Count 返回帧数。
func (f *FrameWriter) Count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.count
}

// Bytes 返回 pak 字节数。
func (f *FrameWriter) Bytes() uint64 {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.bytes
}

// IndexBytes 返回索引字节数。
func (f *FrameWriter) IndexBytes() int64 {
	return int64(f.Count()) * store.RecordSize
}

// Close 关闭底层写入器。
func (f *FrameWriter) Close() error {
	return f.w.Close()
}

// SourceDir 返回打包产物所在目录下的子路径（供测试使用）。
func SourceDir(root, job string) string {
	return filepath.Join(root, job)
}

// EnsureDir 创建目录。
func EnsureDir(p string) error { return os.MkdirAll(p, 0o755) }
