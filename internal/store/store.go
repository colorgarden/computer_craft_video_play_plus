// Package store 定义帧容器格式：定长索引 + 连续数据流。
//
// 布局（与 tools/pack.py 完全一致，CC 端无需改动）：
//
//	frames.idx  每帧 12 字节，大端：offset uint64 + length uint32
//	frames.pak  所有帧（JPEG 或 PNG）首尾相接的裸字节流
//
// 为什么要索引：JPEG/PNG 是变长压缩，帧号无法直接算偏移。索引把变长变成
// 定长查表，于是一批 N 帧只需 2 次 Range 请求。
package store

import (
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"
)

// RecordSize 是索引记录长度：offset(8) + length(4)。
const RecordSize = 12

// Record 是单帧索引。
type Record struct {
	Offset uint64
	Length uint32
}

// Writer 追加写 pak 与 idx。
//
// 顺序保证：先写 pak 并 Sync，再写 idx。因此任何 idx 中可见的记录，
// 其 pak 数据必然已经落盘可读。这一点对「边转码边播放」是硬要求。
type Writer struct {
	mu     sync.Mutex
	pak    *os.File
	idx    *os.File
	offset uint64
	count  int
}

// NewWriter 在 dir 下创建 frames.pak / frames.idx。
func NewWriter(dir, name string) (*Writer, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	pak, err := os.Create(filepath.Join(dir, name+".pak"))
	if err != nil {
		return nil, err
	}
	idx, err := os.Create(filepath.Join(dir, name+".idx"))
	if err != nil {
		pak.Close()
		return nil, err
	}
	return &Writer{pak: pak, idx: idx}, nil
}

// Append 追加一帧，返回追加后的总帧数。
func (w *Writer) Append(frame []byte) (int, error) {
	if len(frame) == 0 {
		return w.count, nil
	}
	w.mu.Lock()
	defer w.mu.Unlock()

	if _, err := w.pak.Write(frame); err != nil {
		return w.count, err
	}
	// pak 先落盘，idx 才能暴露这条记录
	if err := w.pak.Sync(); err != nil {
		return w.count, err
	}

	var buf [RecordSize]byte
	binary.BigEndian.PutUint64(buf[0:8], w.offset)
	binary.BigEndian.PutUint32(buf[8:12], uint32(len(frame)))
	if _, err := w.idx.Write(buf[:]); err != nil {
		return w.count, err
	}
	if err := w.idx.Sync(); err != nil {
		return w.count, err
	}

	w.offset += uint64(len(frame))
	w.count++
	return w.count, nil
}

// Count 返回已写入帧数。
func (w *Writer) Count() int {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.count
}

// Bytes 返回 pak 已写字节数。
func (w *Writer) Bytes() uint64 {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.offset
}

// Close 关闭两个文件。
func (w *Writer) Close() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	var firstErr error
	for _, f := range []*os.File{w.pak, w.idx} {
		if f == nil {
			continue
		}
		if err := f.Sync(); err != nil && firstErr == nil {
			firstErr = err
		}
		if err := f.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	w.pak, w.idx = nil, nil
	return firstErr
}

// Reader 只读访问。每次调用独立打开文件，天然并发安全。
type Reader struct {
	dir  string
	name string
}

// NewReader 指向 dir 下的 frames 容器。
func NewReader(dir, name string) *Reader {
	return &Reader{dir: dir, name: name}
}

func (r *Reader) idxPath() string { return filepath.Join(r.dir, r.name+".idx") }
func (r *Reader) pakPath() string { return filepath.Join(r.dir, r.name+".pak") }

// Ready 返回索引中已就绪的帧数（按 12 字节向下取整）。
//
// 只读文件大小，不读内容——这是「转码中可播」的关键：
// 已落盘的记录立即可见，半条记录被向下取整自然丢弃。
func (r *Reader) Ready() int {
	st, err := os.Stat(r.idxPath())
	if err != nil {
		return 0
	}
	return int(st.Size() / RecordSize)
}

// IndexBytes 返回索引文件当前字节数。
func (r *Reader) IndexBytes() int64 {
	st, err := os.Stat(r.idxPath())
	if err != nil {
		return 0
	}
	return st.Size()
}

// PakBytes 返回数据文件当前字节数。
func (r *Reader) PakBytes() int64 {
	st, err := os.Stat(r.pakPath())
	if err != nil {
		return 0
	}
	return st.Size()
}

// ReadIndex 读取 [first, first+count) 的索引记录（first 从 1 起）。
// 越界部分被截断，不报错。
func (r *Reader) ReadIndex(first, count int) ([]Record, error) {
	if first <= 0 || count <= 0 {
		return nil, nil
	}
	f, err := os.Open(r.idxPath())
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	defer f.Close()

	start := int64(first-1) * RecordSize
	if _, err := f.Seek(start, io.SeekStart); err != nil {
		return nil, err
	}
	raw := make([]byte, count*RecordSize)
	n, err := io.ReadFull(f, raw)
	if err != nil && err != io.ErrUnexpectedEOF && err != io.EOF {
		return nil, err
	}
	raw = raw[:n]

	out := make([]Record, 0, len(raw)/RecordSize)
	for i := 0; i+RecordSize <= len(raw); i += RecordSize {
		rec := Record{
			Offset: binary.BigEndian.Uint64(raw[i : i+8]),
			Length: binary.BigEndian.Uint32(raw[i+8 : i+12]),
		}
		if rec.Length == 0 {
			break
		}
		out = append(out, rec)
	}
	return out, nil
}

// ReadFrames 一次读取连续帧。返回 (帧字节, 实际覆盖帧数, error)。
//
// 只读索引中已就绪的帧；遇到空洞或未写完的记录立即停止。
func (r *Reader) ReadFrames(first, count int) ([][]byte, int, error) {
	recs, err := r.ReadIndex(first, count)
	if err != nil || len(recs) == 0 {
		return nil, 0, err
	}

	base := recs[0].Offset
	last := recs[len(recs)-1]
	end := last.Offset + uint64(last.Length)
	span := int(end - base)
	if span <= 0 {
		return nil, 0, nil
	}

	f, err := os.Open(r.pakPath())
	if err != nil {
		if os.IsNotExist(err) {
			return nil, 0, nil
		}
		return nil, 0, err
	}
	defer f.Close()

	if _, err := f.Seek(int64(base), io.SeekStart); err != nil {
		return nil, 0, err
	}
	blob := make([]byte, span)
	n, err := io.ReadFull(f, blob)
	if err != nil && err != io.ErrUnexpectedEOF && err != io.EOF {
		return nil, 0, err
	}
	blob = blob[:n]

	frames := make([][]byte, 0, len(recs))
	for _, rec := range recs {
		rel := int(rec.Offset - base)
		if rel < 0 || rel+int(rec.Length) > len(blob) {
			break
		}
		frames = append(frames, blob[rel:rel+int(rec.Length)])
	}
	return frames, len(frames), nil
}

// ReadPak 读取 pak 的字节区间。
func (r *Reader) ReadPak(offset int64, length int64) ([]byte, error) {
	if length <= 0 {
		return nil, nil
	}
	f, err := os.Open(r.pakPath())
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	defer f.Close()

	if _, err := f.Seek(offset, io.SeekStart); err != nil {
		return nil, err
	}
	buf := make([]byte, length)
	n, err := io.ReadFull(f, buf)
	if err != nil && err != io.ErrUnexpectedEOF && err != io.EOF {
		return nil, err
	}
	return buf[:n], nil
}

// ValidateMagic 按格式校验帧头尾，避免把错位数据喂给 GPU。
func ValidateMagic(format string, frame []byte) error {
	switch format {
	case "jpg", "jpeg":
		if len(frame) < 4 {
			return fmt.Errorf("jpeg frame too short: %d", len(frame))
		}
		if frame[0] != 0xFF || frame[1] != 0xD8 {
			return fmt.Errorf("missing JPEG SOI")
		}
		if frame[len(frame)-2] != 0xFF || frame[len(frame)-1] != 0xD9 {
			return fmt.Errorf("missing JPEG EOI")
		}
	default: // png
		if len(frame) < 8 {
			return fmt.Errorf("png frame too short: %d", len(frame))
		}
		sig := []byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}
		for i := range sig {
			if frame[i] != sig[i] {
				return fmt.Errorf("missing PNG signature")
			}
		}
	}
	return nil
}
