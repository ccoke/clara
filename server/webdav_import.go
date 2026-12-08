package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const davImportMaxBytes int64 = 8 << 30

type davImportFile struct {
	path string
	name string
}

type davImportedFile struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Size int64  `json:"size"`
	path string
}

var errDAVImportTooLarge = errors.New("单次导入最多 8 GiB")

func (a *app) importDAVFiles(w http.ResponseWriter, r *http.Request, owner, sourceID string, files []davImportFile) {
	source, err := a.davCredentials(sourceID)
	if err != nil {
		jsonOut(w, 409, map[string]string{"error": "WebDAV 来源不可用"})
		return
	}

	dataDir := os.Getenv("CLARA_DATA")
	if dataDir == "" {
		dataDir = "/data"
	}
	mediaDir := filepath.Join(dataDir, "media")
	if err := os.MkdirAll(mediaDir, 0755); err != nil {
		jsonOut(w, 500, map[string]string{"error": "无法写入实例媒体目录"})
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), 15*time.Minute)
	defer cancel()
	items := make([]davImportedFile, 0, len(files))
	committed := false
	defer func() {
		if !committed {
			for _, item := range items {
				_ = os.Remove(item.path)
			}
		}
	}()

	transfer := newDAVImportStream(w, r)
	reply := func(status int, body map[string]any) {
		if transfer == nil {
			jsonOut(w, status, body)
			return
		}
		body["status"] = status
		body["phase"] = "finished"
		transfer.emit(body)
	}

	remaining := davImportMaxBytes
	for index, file := range files {
		progress := transfer.reporter(index)
		item := davImportedFile{ID: id("media"), Name: file.name}
		item.path = filepath.Join(mediaDir, item.ID)
		item.Size, err = downloadDAVImportProgress(ctx, source, file.path, item.path, remaining, progress)
		if err != nil {
			var networkError net.Error
			switch {
			case errors.Is(err, errDAVImportTooLarge):
				reply(413, map[string]any{"error": errDAVImportTooLarge.Error()})
			case ctx.Err() == context.DeadlineExceeded, errors.As(err, &networkError) && networkError.Timeout():
				reply(504, map[string]any{"error": "读取 WebDAV 素材超时"})
			case errors.Is(err, os.ErrNotExist):
				reply(404, map[string]any{"error": "来源文件已移动或删除"})
			default:
				var diskError *os.PathError
				if errors.As(err, &diskError) {
					reply(500, map[string]any{"error": "写入素材失败，请检查实例存储"})
				} else {
					reply(502, map[string]any{"error": "无法完整读取 WebDAV 素材"})
				}
			}
			return
		}
		remaining -= item.Size
		items = append(items, item)
	}

	if transfer != nil {
		transfer.emit(map[string]any{"phase": "saving"})
	}
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		reply(500, map[string]any{"error": "无法保存素材记录"})
		return
	}
	defer tx.Rollback()
	for _, item := range items {
		if _, err := tx.ExecContext(ctx, "INSERT INTO media_files VALUES(?,?,?,?,?,?)", item.ID, owner, item.Name, item.path, item.Size, now()); err != nil {
			reply(500, map[string]any{"error": "无法保存素材记录"})
			return
		}
	}
	if err := tx.Commit(); err != nil {
		reply(500, map[string]any{"error": "无法保存素材记录"})
		return
	}
	committed = true
	reply(201, map[string]any{"items": items})
}

func downloadDAVImport(ctx context.Context, source webDAVInput, path, target string, limit int64) (int64, error) {
	return downloadDAVImportProgress(ctx, source, path, target, limit, nil)
}

func downloadDAVImportProgress(ctx context.Context, source webDAVInput, path, target string, limit int64, progress func(received, total int64)) (int64, error) {
	response, err := openDAVMedia(ctx, source, http.MethodGet, path, "")
	if err != nil {
		return 0, err
	}
	defer response.Body.Close()
	switch response.StatusCode {
	case http.StatusNotFound, http.StatusGone:
		return 0, os.ErrNotExist
	case http.StatusOK:
	default:
		return 0, errors.New("WebDAV 拒绝读取")
	}
	if response.ContentLength > limit {
		return 0, errDAVImportTooLarge
	}
	if encoding := response.Header.Get("Content-Encoding"); encoding != "" && encoding != "identity" {
		return 0, errors.New("WebDAV 返回了不支持的编码")
	}

	file, err := os.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return 0, err
	}
	saved := false
	defer func() {
		if !saved {
			_ = os.Remove(target)
		}
	}()
	var destination io.Writer = file
	if progress != nil {
		progress(0, response.ContentLength)
		destination = &davProgressWriter{file: file, total: response.ContentLength, report: progress}
	}
	size, copyErr := io.Copy(destination, io.LimitReader(response.Body, limit+1))
	closeErr := file.Close()
	if copyErr != nil {
		return 0, copyErr
	}
	if closeErr != nil {
		return 0, closeErr
	}
	if size > limit {
		return 0, errDAVImportTooLarge
	}
	if size == 0 || (response.ContentLength >= 0 && response.ContentLength != size) {
		return 0, io.ErrUnexpectedEOF
	}
	saved = true
	if progress != nil {
		progress(size, size)
	}
	return size, nil
}

type davProgressWriter struct {
	file            *os.File
	total, received int64
	report          func(received, total int64)
}

func (w *davProgressWriter) Write(p []byte) (int, error) {
	n, err := w.file.Write(p)
	w.received += int64(n)
	w.report(w.received, w.total)
	return n, err
}

type davImportStream struct {
	writer  http.ResponseWriter
	encoder *json.Encoder
}

func newDAVImportStream(w http.ResponseWriter, r *http.Request) *davImportStream {
	if !strings.Contains(r.Header.Get("Accept"), "application/x-ndjson") {
		return nil
	}
	if _, ok := w.(http.Flusher); !ok {
		return nil
	}
	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Accel-Buffering", "no")
	return &davImportStream{w, json.NewEncoder(w)}
}

func (s *davImportStream) emit(event map[string]any) {
	if s.encoder.Encode(event) == nil {
		_ = http.NewResponseController(s.writer).Flush()
	}
}

func (s *davImportStream) reporter(index int) func(received, total int64) {
	if s == nil {
		return nil
	}
	s.emit(map[string]any{"phase": "waiting", "fileIndex": index})
	var lastUpdate time.Time
	var lastReceived, lastTotal int64
	return func(received, total int64) {
		at := time.Now()
		elapsed := at.Sub(lastUpdate).Seconds()
		if (received == lastReceived && total == lastTotal && !lastUpdate.IsZero()) || (elapsed < 0.5 && received != total) {
			return
		}
		var speed float64
		if !lastUpdate.IsZero() && elapsed > 0 {
			speed = float64(received-lastReceived) / elapsed
		}
		lastUpdate, lastReceived, lastTotal = at, received, total
		s.emit(map[string]any{
			"phase": "transferring", "fileIndex": index,
			"receivedBytes": received, "totalBytes": total, "bytesPerSecond": speed,
		})
	}
}
