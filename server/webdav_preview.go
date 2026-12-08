package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

func (a *app) webDAVPreviewWorker() {
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	a.scanDueWebDAVPreviews()
	for range ticker.C {
		a.scanDueWebDAVPreviews()
	}
}

func nextDAVPreviewScanAt(lastScan int64, scanHours int) int64 {
	if lastScan == 0 {
		return 0
	}
	return lastScan + (time.Duration(scanHours) * time.Hour).Milliseconds()
}

func (a *app) scanDueWebDAVPreviews() {
	rows, err := a.db.Query(`SELECT s.id,s.scan_hours,COALESCE(st.last_scan,0),s.updated_at FROM webdav_sources s LEFT JOIN webdav_preview_state st ON st.source_id=s.id WHERE s.enabled=1 AND s.preview_enabled=1`)
	if err != nil {
		log.Printf("WebDAV preview scheduler: %v", err)
		return
	}
	type source struct {
		id       string
		hours    int
		last     int64
		revision int64
	}
	sources := []source{}
	for rows.Next() {
		var s source
		if rows.Scan(&s.id, &s.hours, &s.last, &s.revision) == nil && now() >= nextDAVPreviewScanAt(s.last, s.hours) {
			sources = append(sources, s)
		}
	}
	rows.Close()
	for _, s := range sources {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Minute)
		err := a.scanWebDAVSource(ctx, s.id)
		cancel()
		if errors.Is(err, errDAVPreviewSettingsChanged) {
			continue
		}
		status, message := "ok", "缩略图和 HLS 扫描完成"
		if err != nil {
			status = "error"
			message = err.Error()
			log.Printf("WebDAV preview %s: %v", s.id, err)
		}
		_, _ = a.db.Exec(`INSERT INTO webdav_preview_state(source_id,last_scan,status,message)
SELECT id,?,?,? FROM webdav_sources WHERE id=? AND updated_at=? AND enabled=1 AND preview_enabled=1
ON CONFLICT(source_id) DO UPDATE SET last_scan=excluded.last_scan,status=excluded.status,message=excluded.message`, now(), status, message, s.id, s.revision)
	}
}

const maxDAVPreviewSourceBytes = 256 << 20
const maxDAVPreviewOnDemandBytes = 16 << 20
const maxScheduledDAVHLSPending = 24

var (
	errDAVPreviewSettingsChanged = errors.New("WebDAV 预览设置已更改")
	errDAVPreviewTooLarge        = errors.New("文件超出缩略图生成限制")
	errDAVPreviewBusy            = errors.New("正在生成此缩略图")
	activeDAVPreviews            sync.Map
	davPreviewOnDemandSlots      = make(chan struct{}, 2)
)

type davPreviewKey struct {
	app          *app
	source, path string
}

func davPreviewCacheDir() string {
	dataDir := os.Getenv("CLARA_DATA")
	if dataDir == "" {
		dataDir = "/data"
	}
	return filepath.Join(dataDir, "previews", "webdav")
}

func (a *app) scanWebDAVSource(ctx context.Context, sourceID string) error {
	var sourceRevision int64
	err := a.db.QueryRowContext(ctx, "SELECT updated_at FROM webdav_sources WHERE id=? AND enabled=1 AND preview_enabled=1", sourceID).Scan(&sourceRevision)
	if errors.Is(err, sql.ErrNoRows) {
		return errDAVPreviewSettingsChanged
	}
	if err != nil {
		return err
	}
	cacheDir := davPreviewCacheDir()
	if err := os.MkdirAll(cacheDir, 0755); err != nil {
		return err
	}
	source, hlsRevision, err := a.davHLSSource(ctx, sourceID)
	if errors.Is(err, sql.ErrNoRows) {
		return errDAVPreviewSettingsChanged
	}
	if err != nil {
		return err
	}
	records, err := a.davHLSRows(ctx, sourceID, nil)
	if err != nil {
		return err
	}
	pending := 0
	byPath := make(map[string]davHLSRecord, len(records))
	for _, record := range records {
		byPath[record.Path] = record
		if record.Status == "queued" || record.Status == "processing" {
			pending++
		}
	}
	suppressed, protected, err := a.scheduledDAVBatchProtection(ctx, sourceID, hlsRevision)
	if err != nil {
		return err
	}
	if suppressed {
		pending = maxScheduledDAVHLSPending
	}
	queued := 0
	queueVideo := func(entry davEntry) error {
		file, supported := davHLSPath(entry.Path)
		if !supported || protected[file] || pending+queued >= maxScheduledDAVHLSPending || entry.Size > davImportMaxBytes {
			return nil
		}
		current := byPath[file]
		if current.Status == "queued" || current.Status == "processing" {
			return nil
		}
		remote, err := probeDAVHLS(ctx, source, file)
		if err != nil {
			// Individual videos can disappear or be unreadable during a scan.
			return ctx.Err()
		}
		if remote.size > davImportMaxBytes {
			return nil
		}
		if current.fingerprint == remote.fingerprint &&
			(current.Status == "failed" || current.visible().Status == "ready") {
			return nil
		}
		inserted, err := a.enqueueDAVHLS(ctx, sourceID, file, hlsRevision, remote.fingerprint, current.Version, &sourceRevision)
		if inserted {
			queued++
			a.wakeDAVHLSWorker()
		}
		return err
	}
	attempts := 0
	var walk func(string, int) error
	walk = func(folder string, depth int) error {
		if depth > 8 || (attempts >= 500 && pending+queued >= maxScheduledDAVHLSPending) {
			return nil
		}
		entries, err := a.listDAV(ctx, sourceID, folder)
		if err != nil {
			return err
		}
		cached, err := a.cachedDAVPreviews(ctx, sourceID, entries)
		if err != nil {
			return err
		}
		for _, entry := range entries {
			if err := ctx.Err(); err != nil {
				return err
			}
			if attempts >= 500 && pending+queued >= maxScheduledDAVHLSPending {
				break
			}
			if entry.Directory {
				if err := walk(entry.Path, depth+1); err != nil {
					return err
				}
				continue
			}
			mediaType := davMediaTypes[strings.ToLower(path.Ext(entry.Name))]
			if strings.HasPrefix(mediaType, "video/") {
				if err := queueVideo(entry); err != nil {
					return err
				}
			}
			if attempts >= 500 || mediaType == "" || cached[entry.Path] != 0 || entry.Size > maxDAVPreviewSourceBytes {
				continue
			}
			attempts++
			err := a.createWebDAVPreview(ctx, sourceID, sourceRevision, entry, cacheDir, mediaType, false)
			if errors.Is(err, errDAVPreviewSettingsChanged) {
				return err
			}
			if err != nil && !errors.Is(err, errDAVPreviewBusy) {
				log.Printf("WebDAV preview %s %s: %v", sourceID, entry.Path, err)
			}
		}
		return nil
	}
	return walk("", 0)
}

func (a *app) createWebDAVPreview(ctx context.Context, sourceID string, revision int64, entry davEntry, cacheDir, mediaType string, onDemand bool) error {
	key := davPreviewKey{a, sourceID, entry.Path}
	if _, busy := activeDAVPreviews.LoadOrStore(key, struct{}{}); busy {
		return errDAVPreviewBusy
	}
	defer activeDAVPreviews.Delete(key)

	var allowed bool
	if err := a.db.QueryRowContext(ctx, "SELECT EXISTS(SELECT 1 FROM webdav_sources WHERE id=? AND updated_at=? AND enabled=1 AND preview_enabled=1)", sourceID, revision).Scan(&allowed); err != nil {
		return err
	}
	if !allowed {
		return errDAVPreviewSettingsChanged
	}
	in, err := a.davCredentials(sourceID)
	if err != nil {
		return err
	}
	inputName := ""
	formatWhitelist := "image2,jpeg_pipe,png_pipe,webp_pipe,bmp_pipe,tiff_pipe,gif,mov,matroska,webm,avi,mpeg,mpegts"
	if onDemand && strings.HasPrefix(mediaType, "video/") {
		if rows, loadErr := a.davHLSRows(ctx, sourceID, []string{entry.Path}); loadErr == nil &&
			len(rows) == 1 && rows[0].visible().Status == "ready" {
			row := rows[0]
			if remote, probeErr := probeDAVHLS(ctx, in, entry.Path); probeErr == nil && remote.fingerprint == row.fingerprint {
				inputName = filepath.Join(row.output(), "master.m3u8")
				entry.Size, entry.Modified = remote.size, remote.modified
				formatWhitelist = "hls,mov,mpegts"
			}
		}
	}
	if inputName == "" {
		resp, err := a.davRequest(ctx, in, http.MethodGet, entry.Path, "")
		if err != nil {
			return err
		}
		defer resp.Body.Close()
		var limit int64 = maxDAVPreviewSourceBytes
		if onDemand {
			limit = maxDAVPreviewOnDemandBytes
		}
		if resp.ContentLength > limit {
			return errDAVPreviewTooLarge
		}
		input, err := os.CreateTemp(cacheDir, "source-*")
		if err != nil {
			return err
		}
		inputName = input.Name()
		defer os.Remove(inputName)
		size, copyErr := io.Copy(input, io.LimitReader(resp.Body, limit+1))
		_ = resp.Body.Close()
		closeErr := input.Close()
		if copyErr != nil {
			return copyErr
		}
		if size > limit {
			return errDAVPreviewTooLarge
		}
		if closeErr != nil {
			return closeErr
		}
		if onDemand {
			entry.Size = size
			entry.Modified = resp.Header.Get("Last-Modified")
		}
	}
	outputFile, err := os.CreateTemp(cacheDir, "preview-*.jpg")
	if err != nil {
		return err
	}
	previewPath := outputFile.Name()
	published := false
	defer func() {
		if !published {
			_ = os.Remove(previewPath)
		}
	}()
	if err = outputFile.Close(); err != nil {
		return err
	}
	args := []string{"-hide_banner", "-loglevel", "error", "-y"}
	if strings.HasPrefix(mediaType, "video/") {
		args = append(args, "-ss", "0")
	}
	// Restrict demuxers to supported media containers. A remote file with an
	// image extension must not be interpreted as a playlist or concat script.
	args = append(args, "-protocol_whitelist", "file", "-format_whitelist", formatWhitelist, "-i", inputName, "-frames:v", "1", "-vf", "scale=640:640:force_original_aspect_ratio=decrease", "-q:v", "4", previewPath)
	convertCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	output, err := exec.CommandContext(convertCtx, "ffmpeg", args...).CombinedOutput()
	if err != nil {
		return fmt.Errorf("ffmpeg 预览转换失败: %s", strings.TrimSpace(string(output)))
	}
	if info, statErr := os.Stat(previewPath); statErr != nil || info.Size() == 0 {
		return fmt.Errorf("ffmpeg 未生成缩略图")
	}
	var previousPath string
	err = a.db.QueryRowContext(ctx, "SELECT preview_path FROM webdav_previews WHERE source_id=? AND remote_path=?", sourceID, entry.Path).Scan(&previousPath)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	result, err := a.db.ExecContext(ctx, `
INSERT INTO webdav_previews(source_id,remote_path,remote_size,remote_modified,preview_path,updated_at)
SELECT id,?,?,?,?,? FROM webdav_sources WHERE id=? AND updated_at=? AND enabled=1 AND preview_enabled=1
ON CONFLICT(source_id,remote_path) DO UPDATE SET
    remote_size=excluded.remote_size,remote_modified=excluded.remote_modified,
    preview_path=excluded.preview_path,updated_at=excluded.updated_at`, entry.Path, entry.Size, entry.Modified, previewPath, now(), sourceID, revision)
	if err != nil {
		return err
	}
	if count, err := result.RowsAffected(); err != nil || count == 0 {
		if err != nil {
			return err
		}
		return errDAVPreviewSettingsChanged
	}
	published = true
	if previousPath != "" {
		_ = os.Remove(previousPath)
	}
	return nil
}

// Batch lookup against the current listing, so an old thumbnail cannot mask
// newly changed media or trigger one SQLite round trip per grid item.
func (a *app) cachedDAVPreviews(ctx context.Context, sourceID string, entries []davEntry) (map[string]int64, error) {
	cached := make(map[string]int64)
	const batchSize = 200
	for start := 0; start < len(entries); start += batchSize {
		batch := entries[start:min(start+batchSize, len(entries))]
		expected := make(map[string]davEntry)
		args := []any{sourceID}
		for _, entry := range batch {
			if !entry.Directory {
				expected[entry.Path] = entry
				args = append(args, entry.Path)
			}
		}
		if len(args) == 1 {
			continue
		}
		rows, err := a.db.QueryContext(ctx, `
SELECT p.remote_path,p.remote_size,p.remote_modified,p.preview_path,p.updated_at
FROM webdav_previews p JOIN webdav_sources s ON s.id=p.source_id
WHERE s.enabled=1 AND s.preview_enabled=1 AND p.source_id=?
AND p.remote_path IN (?`+strings.Repeat(",?", len(args)-2)+")", args...)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var remotePath, modified, filePath string
			var size, updated int64
			if err = rows.Scan(&remotePath, &size, &modified, &filePath, &updated); err != nil {
				rows.Close()
				return nil, err
			}
			entry := expected[remotePath]
			if entry.Size == size && entry.Modified == modified {
				if info, err := os.Stat(filePath); err == nil && info.Mode().IsRegular() && info.Size() > 0 {
					cached[remotePath] = updated
				}
			}
		}
		err = rows.Err()
		rows.Close()
		if err != nil {
			return nil, err
		}
	}
	return cached, nil
}

func (a *app) attachDAVPreviews(ctx context.Context, sourceID string, entries []davEntry) error {
	cached, err := a.cachedDAVPreviews(ctx, sourceID, entries)
	if err != nil {
		return err
	}
	for i, entry := range entries {
		if version, ok := cached[entry.Path]; ok {
			entries[i].PreviewURL = "/api/v1/media-sources/webdav-preview/" + sourceID + "?path=" + url.QueryEscape(entry.Path) + "&v=" + strconv.FormatInt(version, 10)
		}
	}
	return nil
}

func (a *app) webDAVPreview(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	if r.Method != http.MethodGet {
		jsonOut(w, 405, nil)
		return
	}
	sourceID := strings.TrimPrefix(r.URL.Path, "/api/v1/media-sources/webdav-preview/")
	if sourceID == "" || strings.Contains(sourceID, "/") || !a.canUseDAV(u.ID, sourceID) {
		http.NotFound(w, r)
		return
	}
	rel, ok := cleanDAVRelative(r.URL.Query().Get("path"))
	if !ok || rel == "" {
		http.NotFound(w, r)
		return
	}
	preview, err := a.openDAVPreview(r.Context(), sourceID, rel)
	if errors.Is(err, os.ErrNotExist) && r.URL.Query().Get("generate") == "1" {
		w.Header().Set("Cache-Control", "private, no-store")
		status := a.generateDAVPreviewOnDemand(r.Context(), sourceID, rel)
		if status != http.StatusOK {
			if status == http.StatusTooManyRequests {
				w.Header().Set("Retry-After", "1")
			}
			jsonOut(w, status, nil)
			return
		}
		preview, err = a.openDAVPreview(r.Context(), sourceID, rel)
	}
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			http.NotFound(w, r)
		} else {
			jsonOut(w, 500, nil)
		}
		return
	}
	defer preview.Close()
	info, err := preview.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Cache-Control", "private, no-cache")
	w.Header().Set("Content-Type", "image/jpeg")
	http.ServeContent(w, r, "preview.jpg", info.ModTime(), preview)
}

func (a *app) openDAVPreview(ctx context.Context, sourceID, rel string) (*os.File, error) {
	var filename string
	err := a.db.QueryRowContext(ctx, "SELECT p.preview_path FROM webdav_previews p JOIN webdav_sources s ON s.id=p.source_id WHERE p.source_id=? AND p.remote_path=? AND s.enabled=1 AND s.preview_enabled=1", sourceID, rel).Scan(&filename)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, os.ErrNotExist
	}
	if err != nil {
		return nil, err
	}
	return os.Open(filename)
}

func (a *app) generateDAVPreviewOnDemand(ctx context.Context, sourceID, rel string) int {
	var revision int64
	err := a.db.QueryRowContext(ctx, "SELECT updated_at FROM webdav_sources WHERE id=? AND enabled=1 AND preview_enabled=1", sourceID).Scan(&revision)
	if errors.Is(err, sql.ErrNoRows) {
		return http.StatusNotFound
	}
	if err != nil {
		return http.StatusInternalServerError
	}
	mediaType := davMediaTypes[strings.ToLower(path.Ext(rel))]
	if mediaType == "" {
		return http.StatusUnsupportedMediaType
	}

	select {
	case davPreviewOnDemandSlots <- struct{}{}:
		defer func() { <-davPreviewOnDemandSlots }()
	default:
		return http.StatusTooManyRequests
	}
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	cacheDir := davPreviewCacheDir()
	if err := os.MkdirAll(cacheDir, 0755); err != nil {
		return http.StatusInternalServerError
	}
	entry := davEntry{Path: rel}
	err = a.createWebDAVPreview(ctx, sourceID, revision, entry, cacheDir, mediaType, true)
	switch {
	case err == nil:
		return http.StatusOK
	case errors.Is(err, errDAVPreviewBusy):
		return http.StatusTooManyRequests
	case errors.Is(err, errDAVPreviewSettingsChanged):
		return http.StatusNotFound
	case errors.Is(err, errDAVPreviewTooLarge):
		return http.StatusRequestEntityTooLarge
	case ctx.Err() != nil:
		return http.StatusGatewayTimeout
	default:
		return http.StatusBadGateway
	}
}
