package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const webDAVSearchMigration = `
CREATE TABLE webdav_search_state (
    source_id TEXT PRIMARY KEY REFERENCES webdav_sources(id) ON DELETE CASCADE,
    source_revision INTEGER NOT NULL,
    last_attempt INTEGER NOT NULL,
    last_success INTEGER NOT NULL
);
CREATE TABLE webdav_search_entries (
    source_id TEXT NOT NULL REFERENCES webdav_sources(id) ON DELETE CASCADE,
    path TEXT NOT NULL,
    search_path TEXT NOT NULL,
    name TEXT NOT NULL,
    directory INTEGER NOT NULL,
    size INTEGER NOT NULL,
    modified TEXT NOT NULL,
    content_type TEXT NOT NULL,
    PRIMARY KEY(source_id, path)
);
`

const webDAVSearchInterval = 6 * time.Hour
const webDAVSearchRetry = 5 * time.Minute

func (a *app) webDAVSearchWorker() {
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		a.refreshDueDAVIndexes()
		<-ticker.C
	}
}

func (a *app) refreshDueDAVIndexes() {
	currentTime := now()
	rows, err := a.db.Query(`
SELECT s.id, s.updated_at
FROM webdav_sources s
LEFT JOIN webdav_search_state st ON st.source_id=s.id AND st.source_revision=s.updated_at
WHERE s.enabled=1 AND (
    st.source_id IS NULL OR
    (st.last_attempt > st.last_success AND st.last_attempt <= ?) OR
    (st.last_attempt = st.last_success AND st.last_success <= ?)
)
ORDER BY COALESCE(st.last_attempt, 0), s.id`, currentTime-webDAVSearchRetry.Milliseconds(), currentTime-webDAVSearchInterval.Milliseconds())
	if err != nil {
		log.Printf("WebDAV search scheduler: %v", err)
		return
	}
	type source struct {
		id       string
		revision int64
	}
	var sources []source
	for rows.Next() {
		var src source
		if err = rows.Scan(&src.id, &src.revision); err != nil {
			break
		}
		sources = append(sources, src)
	}
	if err == nil {
		err = rows.Err()
	}
	rows.Close()
	if err != nil {
		log.Printf("WebDAV search scheduler: %v", err)
		return
	}
	for _, src := range sources {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Minute)
		err = a.refreshDAVIndex(ctx, src.id, src.revision)
		cancel()
		if err != nil {
			log.Printf("WebDAV search index %s: %v", src.id, err)
			a.recordDAVIndexFailure(src.id, src.revision)
		}
	}
}

func (a *app) recordDAVIndexFailure(sourceID string, revision int64) {
	_, err := a.db.Exec(`
INSERT INTO webdav_search_state(source_id, source_revision, last_attempt, last_success)
SELECT id, updated_at, ?, 0 FROM webdav_sources WHERE id=? AND updated_at=? AND enabled=1
ON CONFLICT(source_id) DO UPDATE SET
    last_attempt=excluded.last_attempt,
    last_success=CASE WHEN source_revision=excluded.source_revision THEN last_success ELSE 0 END,
    source_revision=excluded.source_revision`, now(), sourceID, revision)
	if err != nil {
		log.Printf("WebDAV search state %s: %v", sourceID, err)
	}
}

func (a *app) refreshDAVIndex(ctx context.Context, sourceID string, revision int64) error {
	in, err := a.davCredentials(sourceID)
	if err != nil {
		return err
	}

	// Build the snapshot outside the transaction. Slow or interrupted NAS
	// reads leave the last complete snapshot queryable.
	entries := make(map[string]davEntry)
	folders := []string{""}
	for len(folders) > 0 {
		folder := folders[len(folders)-1]
		folders = folders[:len(folders)-1]
		children, err := a.listDAVDirectory(ctx, in, folder)
		if err != nil {
			return err
		}
		for _, item := range children {
			if _, exists := entries[item.Path]; exists {
				continue
			}
			entries[item.Path] = item
			if item.Directory {
				folders = append(folders, item.Path)
			}
		}
	}
	return a.publishDAVIndex(ctx, sourceID, revision, entries)
}

func (a *app) publishDAVIndex(ctx context.Context, sourceID string, revision int64, entries map[string]davEntry) error {
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	stamp := now()
	result, err := tx.ExecContext(ctx, `
INSERT INTO webdav_search_state(source_id, source_revision, last_attempt, last_success)
SELECT id, updated_at, ?, ? FROM webdav_sources WHERE id=? AND updated_at=? AND enabled=1
ON CONFLICT(source_id) DO UPDATE SET
    source_revision=excluded.source_revision, last_attempt=excluded.last_attempt, last_success=excluded.last_success`, stamp, stamp, sourceID, revision)
	if err != nil {
		return err
	}
	count, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if count == 0 {
		return nil // The source was changed or removed during the scan.
	}

	if _, err = tx.ExecContext(ctx, "DELETE FROM webdav_search_entries WHERE source_id=?", sourceID); err != nil {
		return err
	}
	stmt, err := tx.PrepareContext(ctx, `
INSERT INTO webdav_search_entries(source_id, path, search_path, name, directory, size, modified, content_type, filename_day, media_timestamp)
VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if err != nil {
		return err
	}
	defer stmt.Close()
	for _, entry := range entries {
		var filenameDay string
		var timestamp sql.NullInt64
		if !entry.Directory {
			filenameDay, timestamp = davMediaDate(entry.Name, entry.Modified)
		}
		if _, err = stmt.ExecContext(ctx, sourceID, entry.Path, strings.ToLower(entry.Path), entry.Name, entry.Directory, entry.Size, entry.Modified, entry.ContentType, filenameDay, timestamp); err != nil {
			return err
		}
	}
	return tx.Commit()
}

type davSearchResult struct {
	Items      []davEntry `json:"items"`
	NextOffset *int       `json:"nextOffset,omitempty"`
	Indexing   bool       `json:"indexing"`
	IndexError bool       `json:"indexError,omitempty"`
}

func (a *app) webDAVSearch(w http.ResponseWriter, r *http.Request, userID, sourceID string) {
	if !a.canUseDAV(userID, sourceID) {
		jsonOut(w, http.StatusForbidden, map[string]string{"error": "无权访问此 WebDAV 来源"})
		return
	}
	query := r.URL.Query()
	keyword := strings.ToLower(strings.TrimSpace(query.Get("q")))
	day, err := parseDAVSearchDay(query.Get("date"), query.Get("tzOffset"))
	if err != nil {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	pageValue := func(key string, fallback int) (int, error) {
		if query.Get(key) == "" {
			return fallback, nil
		}
		return strconv.Atoi(query.Get(key))
	}
	offset, offsetErr := pageValue("offset", 0)
	limit, limitErr := pageValue("limit", 60)
	if (keyword == "" && day == nil) || len(keyword) > 256 || offsetErr != nil || offset < 0 || limitErr != nil || limit < 1 || limit > 100 {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "搜索参数无效"})
		return
	}
	result, err := a.searchDAVIndex(r.Context(), sourceID, keyword, day, offset, limit)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, map[string]string{"error": "读取 WebDAV 搜索索引失败"})
		return
	}
	jsonOut(w, http.StatusOK, result)
}

func (a *app) searchDAVIndex(ctx context.Context, sourceID, keyword string, day *time.Time, offset, limit int) (davSearchResult, error) {
	result := davSearchResult{Items: []davEntry{}}
	tx, err := a.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return result, err
	}
	defer tx.Rollback()
	var lastAttempt, lastSuccess int64
	err = tx.QueryRowContext(ctx, `
SELECT COALESCE(st.last_attempt, 0), COALESCE(st.last_success, 0)
FROM webdav_sources s LEFT JOIN webdav_search_state st ON st.source_id=s.id AND st.source_revision=s.updated_at
WHERE s.id=? AND s.enabled=1`, sourceID).Scan(&lastAttempt, &lastSuccess)
	if errors.Is(err, sql.ErrNoRows) {
		return result, fmt.Errorf("WebDAV 来源不可用")
	}
	if err != nil {
		return result, err
	}
	if lastSuccess == 0 {
		result.Indexing = true
		result.IndexError = lastAttempt > 0
		return result, nil
	}

	query := `SELECT name, path, directory, size, modified, content_type FROM webdav_search_entries WHERE source_id=?`
	args := []any{sourceID}
	if keyword != "" {
		query += " AND instr(search_path, ?) > 0"
		args = append(args, keyword)
	}
	if day != nil {
		// Each branch can use its own date index. A file belongs to one branch.
		query = query + " AND directory=0 AND filename_day<>'' AND filename_day=? UNION ALL " +
			query + " AND directory=0 AND filename_day='' AND media_timestamp>=? AND media_timestamp<?"
		byFilename := append(append([]any(nil), args...), day.Format(time.DateOnly))
		args = append(append(byFilename, args...), day.Unix(), day.AddDate(0, 0, 1).Unix())
	}
	rows, err := tx.QueryContext(ctx, query+" ORDER BY path LIMIT ? OFFSET ?", append(args, limit+1, offset)...)
	if err != nil {
		return result, err
	}
	for rows.Next() {
		var item davEntry
		if err = rows.Scan(&item.Name, &item.Path, &item.Directory, &item.Size, &item.Modified, &item.ContentType); err != nil {
			rows.Close()
			return result, err
		}
		result.Items = append(result.Items, item)
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return result, err
	}
	if err = tx.Commit(); err != nil {
		return result, err
	}
	if len(result.Items) > limit {
		next := offset + limit
		result.NextOffset = &next
		result.Items = result.Items[:limit]
	}
	err = a.attachDAVPreviews(ctx, sourceID, result.Items)
	return result, err
}
