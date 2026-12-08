package main

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	webDAVHLSRoute      = "/api/v1/media-sources/webdav-hls/"
	webDAVHLSAdminRoute = "/api/v1/admin/integrations/webdav-hls/"
	webDAVHLSMigration  = `
CREATE TABLE IF NOT EXISTS webdav_hls_source_revisions (
	source_id TEXT PRIMARY KEY REFERENCES webdav_sources(id) ON DELETE CASCADE,
	revision INTEGER NOT NULL
);
CREATE TRIGGER IF NOT EXISTS webdav_hls_source_revisions_update
AFTER UPDATE OF base_url,root_path,username,password_cipher ON webdav_sources
WHEN OLD.base_url<>NEW.base_url OR OLD.root_path<>NEW.root_path
	OR OLD.username<>NEW.username OR OLD.password_cipher<>NEW.password_cipher
BEGIN
	INSERT INTO webdav_hls_source_revisions(source_id,revision) VALUES(NEW.id,1)
	ON CONFLICT(source_id) DO UPDATE SET revision=revision+1;
END;
CREATE TABLE IF NOT EXISTS webdav_hls (
	source_id TEXT NOT NULL REFERENCES webdav_sources(id) ON DELETE CASCADE,
	remote_path TEXT NOT NULL,
	source_revision INTEGER NOT NULL,
	source_fingerprint TEXT NOT NULL,
	version TEXT NOT NULL UNIQUE,
	status TEXT NOT NULL,
	phase TEXT NOT NULL,
	progress REAL,
	segment_count INTEGER NOT NULL DEFAULT 0,
	error_message TEXT NOT NULL DEFAULT '',
	updated_at INTEGER NOT NULL,
	PRIMARY KEY (source_id, remote_path)
);
CREATE INDEX IF NOT EXISTS webdav_hls_pending ON webdav_hls(status, updated_at);
`
)

type davHLSRecord struct {
	SourceID     string   `json:"sourceId"`
	Path         string   `json:"path"`
	Version      string   `json:"version,omitempty"`
	Status       string   `json:"status"`
	Phase        string   `json:"phase,omitempty"`
	Progress     *float64 `json:"progress,omitempty"`
	SegmentCount int      `json:"segmentCount"`
	Error        string   `json:"error,omitempty"`
	UpdatedAt    int64    `json:"updatedAt,omitempty"`
	PlaylistURL  string   `json:"playlistUrl,omitempty"`
	fingerprint  string
	revision     int64
}

func originalDAVHLS(sourceID, file string) davHLSRecord {
	return davHLSRecord{SourceID: sourceID, Path: file, Status: "original"}
}

const davHLSColumns = `h.source_id,h.remote_path,h.version,h.status,h.phase,h.progress,
	h.segment_count,h.error_message,h.updated_at,h.source_fingerprint,h.source_revision`

func scanDAVHLS(scanner interface{ Scan(...any) error }) (davHLSRecord, error) {
	var r davHLSRecord
	err := scanner.Scan(&r.SourceID, &r.Path, &r.Version, &r.Status, &r.Phase, &r.Progress,
		&r.SegmentCount, &r.Error, &r.UpdatedAt, &r.fingerprint, &r.revision)
	return r, err
}

func davHLSRoot() string {
	data := os.Getenv("CLARA_DATA")
	if data == "" {
		data = "/data"
	}
	return filepath.Join(data, "derivatives", "webdav-hls")
}

func (r davHLSRecord) output() string {
	return filepath.Join(davHLSRoot(), r.Version)
}

func (r davHLSRecord) visible() davHLSRecord {
	if r.Status == "ready" {
		if !validDAVHLSVersion(r.Version) || !hasHLSMaster(r.output()) {
			return originalDAVHLS(r.SourceID, r.Path)
		}
		r.PlaylistURL = webDAVHLSRoute + url.PathEscape(r.SourceID) + "/assets/" + r.Version + "/master.m3u8"
	}
	return r
}

func validDAVHLSVersion(version string) bool {
	if len(version) != 32 || version != strings.ToLower(version) {
		return false
	}
	_, err := hex.DecodeString(version)
	return err == nil
}

func davHLSPath(raw string) (string, bool) {
	file, valid := cleanDAVRelative(raw)
	return file, valid && videoExtensions[strings.ToLower(path.Ext(file))]
}

func (a *app) webDAVHLS(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	sourceID, action, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, webDAVHLSRoute), "/")
	if sourceID == "" || !a.canUseDAV(u.ID, sourceID) {
		http.NotFound(w, r)
		return
	}
	switch {
	case action == "status":
		a.davHLSBatchStatus(w, r, sourceID)
	case strings.HasPrefix(action, "assets/"):
		a.davHLSAsset(w, r, sourceID, strings.TrimPrefix(action, "assets/"))
	case action == "":
		a.davHLSFile(w, r, sourceID)
	default:
		http.NotFound(w, r)
	}
}

func (a *app) davHLSRows(ctx context.Context, sourceID string, paths []string) ([]davHLSRecord, error) {
	query := `SELECT ` + davHLSColumns + ` FROM webdav_hls h JOIN webdav_sources s ON s.id=h.source_id
		LEFT JOIN webdav_hls_source_revisions sr ON sr.source_id=s.id
		WHERE h.source_id=? AND h.source_revision=COALESCE(sr.revision,0)`
	args := []any{sourceID}
	if len(paths) > 0 {
		query += " AND h.remote_path IN (?" + strings.Repeat(",?", len(paths)-1) + ")"
		for _, file := range paths {
			args = append(args, file)
		}
	}
	query += " ORDER BY CASE WHEN h.status IN ('processing','queued') THEN 0 ELSE 1 END,h.updated_at DESC"
	rows, err := a.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := []davHLSRecord{}
	for rows.Next() {
		item, err := scanDAVHLS(rows)
		if err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}

func (a *app) davHLSBatchStatus(w http.ResponseWriter, r *http.Request, sourceID string) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		jsonOut(w, 405, nil)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4<<20)
	var request struct {
		Paths []string `json:"paths"`
	}
	if !body(r, &request) || len(request.Paths) == 0 || len(request.Paths) > 500 {
		jsonOut(w, 400, map[string]string{"error": "请选择 1 至 500 个视频"})
		return
	}
	paths := make([]string, 0, len(request.Paths))
	seen := map[string]bool{}
	for _, raw := range request.Paths {
		file, ok := cleanDAVRelative(raw)
		if !ok || file == "" {
			jsonOut(w, 400, map[string]string{"error": "无效的素材路径"})
			return
		}
		if !seen[file] {
			paths = append(paths, file)
			seen[file] = true
		}
	}
	records, err := a.davHLSRows(r.Context(), sourceID, paths)
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	byPath := make(map[string]davHLSRecord, len(records))
	for _, record := range records {
		byPath[record.Path] = record.visible()
	}
	items := make([]davHLSRecord, 0, len(paths))
	for _, file := range paths {
		if record, ok := byPath[file]; ok {
			items = append(items, record)
		} else {
			items = append(items, originalDAVHLS(sourceID, file))
		}
	}
	jsonOut(w, 200, map[string]any{"items": items})
}

func (a *app) webDAVHLSAdmin(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	if u.Role != "administrator" {
		jsonOut(w, 403, map[string]string{"error": "仅实例管理员可查看转码记录"})
		return
	}
	if source, batch := davBatchSourceSuffix(r.URL.Path); batch {
		a.davHLSAdminBatch(w, r, source)
		return
	}
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		jsonOut(w, 405, nil)
		return
	}
	sourceID := strings.TrimPrefix(r.URL.Path, webDAVHLSAdminRoute)
	var enabled bool
	if err := a.db.QueryRowContext(r.Context(), "SELECT enabled FROM webdav_sources WHERE id=?", sourceID).Scan(&enabled); err != nil {
		http.NotFound(w, r)
		return
	}
	items, err := a.davHLSRows(r.Context(), sourceID, nil)
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	for i, item := range items {
		items[i] = item.visible()
		if !enabled {
			items[i].PlaylistURL = ""
		}
	}
	jsonOut(w, 200, map[string]any{"items": items})
}

func (a *app) davHLSFile(w http.ResponseWriter, r *http.Request, sourceID string) {
	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		w.Header().Set("Allow", "GET, POST")
		jsonOut(w, 405, nil)
		return
	}
	file, ok := davHLSPath(r.URL.Query().Get("path"))
	if !ok {
		jsonOut(w, 415, map[string]string{"error": "此素材格式暂不支持 HLS"})
		return
	}
	ctx := r.Context()
	records, err := a.davHLSRows(ctx, sourceID, []string{file})
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	current := originalDAVHLS(sourceID, file)
	if len(records) != 0 {
		current = records[0]
	}
	if current.Status == "queued" || current.Status == "processing" ||
		(r.Method == http.MethodGet && current.Status != "ready") {
		jsonOut(w, 200, current)
		return
	}
	source, revision, err := a.davHLSSource(ctx, sourceID)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	remote, err := probeDAVHLS(ctx, source, file)
	switch {
	case errors.Is(err, os.ErrNotExist):
		a.invalidateDAVHLS(current)
		if r.Method == http.MethodGet {
			jsonOut(w, 200, originalDAVHLS(sourceID, file))
		} else {
			jsonOut(w, 404, map[string]string{"error": "原始视频已移动或删除"})
		}
		return
	case err != nil:
		if r.Method == http.MethodGet && current.revision == revision {
			// A transient NAS outage should not interrupt a completed rendition.
			jsonOut(w, 200, current.visible())
		} else {
			jsonOut(w, 502, map[string]string{"error": "无法读取原始视频信息"})
		}
		return
	}
	if current.Status == "ready" && current.revision == revision &&
		current.fingerprint == remote.fingerprint && current.visible().Status == "ready" {
		jsonOut(w, 200, current.visible())
		return
	}
	if r.Method == http.MethodGet {
		a.invalidateDAVHLS(current)
		jsonOut(w, 200, originalDAVHLS(sourceID, file))
		return
	}
	if remote.size > davImportMaxBytes {
		jsonOut(w, 413, map[string]string{"error": "原始视频超过 8 GiB"})
		return
	}
	_, err = a.enqueueDAVHLS(ctx, sourceID, file, revision, remote.fingerprint, current.Version, nil)
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	records, err = a.davHLSRows(ctx, sourceID, []string{file})
	if err != nil || len(records) == 0 {
		jsonOut(w, 409, map[string]string{"error": "WebDAV 来源已变更，请重新选择视频"})
		return
	}
	a.wakeDAVHLSWorker()
	jsonOut(w, 202, records[0].visible())
}

// scanRevision is set by the scheduled scanner to prevent a stale scan from
// queuing more work after the administrator changes or disables the schedule.
func (a *app) enqueueDAVHLS(ctx context.Context, sourceID, file string, revision int64, fingerprint, oldVersion string, scanRevision *int64) (bool, error) {
	result, err := a.db.ExecContext(ctx, `INSERT INTO webdav_hls
		(source_id,remote_path,source_revision,source_fingerprint,version,status,phase,updated_at)
		SELECT s.id,?,COALESCE(sr.revision,0),?,lower(hex(randomblob(16))),'queued','queued',?
		FROM webdav_sources s LEFT JOIN webdav_hls_source_revisions sr ON sr.source_id=s.id
		WHERE s.id=? AND s.enabled=1 AND COALESCE(sr.revision,0)=?
		AND (? IS NULL OR (s.preview_enabled=1 AND s.updated_at=? AND NOT EXISTS (
			SELECT 1 FROM webdav_hls_batches b
			LEFT JOIN webdav_hls_batch_items i ON i.batch_id=b.id AND i.remote_path=? AND i.status IN ('waiting','processing')
			WHERE b.source_id=s.id AND b.revision=COALESCE(sr.revision,0)
			AND (b.status='scanning' OR (b.status IN ('ready','running','pausing','paused') AND i.remote_path IS NOT NULL))
		)))
		ON CONFLICT(source_id,remote_path) DO UPDATE SET
			source_revision=excluded.source_revision,source_fingerprint=excluded.source_fingerprint,
			version=excluded.version,status='queued',phase='queued',progress=NULL,
			segment_count=0,error_message='',updated_at=excluded.updated_at
		WHERE webdav_hls.source_revision<>excluded.source_revision
			OR (webdav_hls.version=? AND webdav_hls.status IN ('ready','failed'))`,
		file, fingerprint, now(), sourceID, revision, scanRevision, scanRevision, file, oldVersion)
	if err != nil {
		return false, err
	}
	count, err := result.RowsAffected()
	return count > 0, err
}

func (a *app) invalidateDAVHLS(current davHLSRecord) {
	if !validDAVHLSVersion(current.Version) {
		return
	}
	result, err := a.db.Exec("DELETE FROM webdav_hls WHERE version=? AND status IN ('ready','failed')", current.Version)
	if err != nil {
		return
	}
	if count, _ := result.RowsAffected(); count > 0 {
		_ = os.RemoveAll(current.output())
	}
}

var davHLSRelativeAsset = regexp.MustCompile(`^(?:master\.m3u8|(?:v[01]/)?(?:media\.m3u8|init(?:_[01])?\.mp4|segment-[0-9]+\.m4s))$`)

func (a *app) davHLSAsset(w http.ResponseWriter, r *http.Request, sourceID, asset string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		jsonOut(w, 405, nil)
		return
	}
	version, relative, ok := strings.Cut(asset, "/")
	if !ok || !validDAVHLSVersion(version) || !davHLSRelativeAsset.MatchString(relative) {
		http.NotFound(w, r)
		return
	}
	var status string
	err := a.db.QueryRowContext(r.Context(), `SELECT h.status FROM webdav_hls h
		JOIN webdav_sources s ON h.source_id=s.id
		LEFT JOIN webdav_hls_source_revisions sr ON sr.source_id=s.id
		WHERE h.version=? AND s.id=? AND COALESCE(sr.revision,0)=h.source_revision AND s.enabled=1`,
		version, sourceID).Scan(&status)
	if err != nil || status != "ready" {
		http.NotFound(w, r)
		return
	}
	filename := filepath.Join(davHLSRoot(), version, filepath.FromSlash(relative))
	info, err := os.Lstat(filename)
	if err != nil || !info.Mode().IsRegular() {
		http.NotFound(w, r)
		return
	}
	file, err := os.Open(filename)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer file.Close()
	contentType := map[string]string{
		".m3u8": "application/vnd.apple.mpegurl",
		".m4s":  "video/iso.segment",
		".mp4":  "video/mp4",
	}[path.Ext(relative)]
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	http.ServeContent(w, r, filepath.Base(filename), time.Time{}, file)
}

func (a *app) davHLSSource(ctx context.Context, sourceID string) (webDAVInput, int64, error) {
	var source webDAVInput
	var revision int64
	var secret string
	err := a.db.QueryRowContext(ctx, `SELECT s.name,s.base_url,s.root_path,s.username,s.password_cipher,COALESCE(sr.revision,0)
		FROM webdav_sources s LEFT JOIN webdav_hls_source_revisions sr ON sr.source_id=s.id
		WHERE s.id=? AND s.enabled=1`, sourceID).
		Scan(&source.Name, &source.BaseURL, &source.RootPath, &source.Username, &secret, &revision)
	if err != nil {
		return source, 0, err
	}
	if source.Password, err = a.open(secret); err != nil {
		return source, 0, fmt.Errorf("无法解密来源凭证")
	}
	return source, revision, nil
}
