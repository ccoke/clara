package main

import (
	"context"
	"database/sql"
	"errors"
	"log"
	"net/http"
	"strings"
)

const webDAVHLSBatchMigration = `
CREATE TABLE webdav_hls_batches (
	id TEXT PRIMARY KEY,
	source_id TEXT NOT NULL UNIQUE REFERENCES webdav_sources(id) ON DELETE CASCADE,
	revision INTEGER NOT NULL,
	status TEXT NOT NULL,
	directories INTEGER NOT NULL DEFAULT 0,
	videos INTEGER NOT NULL DEFAULT 0,
	reused INTEGER NOT NULL DEFAULT 0,
	error_message TEXT NOT NULL DEFAULT '',
	updated_at INTEGER NOT NULL
);
CREATE TABLE webdav_hls_batch_items (
	batch_id TEXT NOT NULL REFERENCES webdav_hls_batches(id) ON DELETE CASCADE,
	remote_path TEXT NOT NULL,
	status TEXT NOT NULL,
	version TEXT NOT NULL DEFAULT '',
	message TEXT NOT NULL DEFAULT '',
	PRIMARY KEY(batch_id,remote_path)
);
CREATE INDEX webdav_hls_batch_waiting ON webdav_hls_batch_items(batch_id,status,remote_path);
`

type davHLSBatch struct {
	ID          string            `json:"id"`
	Status      string            `json:"status"`
	Directories int               `json:"directories"`
	Videos      int               `json:"videos"`
	Reused      int               `json:"reused"`
	Total       int               `json:"total"`
	Succeeded   int               `json:"succeeded"`
	Failed      int               `json:"failed"`
	Skipped     int               `json:"skipped"`
	Cancelled   int               `json:"cancelled"`
	SkipReasons []davBatchReason  `json:"skipReasons,omitempty"`
	Failures    []davBatchFailure `json:"failures,omitempty"`
	Current     *davHLSRecord     `json:"current,omitempty"`
	Error       string            `json:"error,omitempty"`
	UpdatedAt   int64             `json:"updatedAt"`
	revision    int64
}

type davBatchReason struct {
	Message string `json:"message"`
	Count   int    `json:"count"`
}

type davBatchFailure struct {
	Path    string `json:"path"`
	Message string `json:"message"`
}

func (a *app) davBatchStatus(ctx context.Context, source string) (*davHLSBatch, error) {
	tx, err := a.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	var batch davHLSBatch
	err = tx.QueryRowContext(ctx, `SELECT id,status,directories,videos,reused,error_message,updated_at
		FROM webdav_hls_batches WHERE source_id=?`, source).Scan(&batch.ID, &batch.Status, &batch.Directories, &batch.Videos, &batch.Reused, &batch.Error, &batch.UpdatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	rows, err := tx.QueryContext(ctx, `SELECT status,CASE WHEN status='skipped' THEN message ELSE '' END,count(*)
		FROM webdav_hls_batch_items WHERE batch_id=? GROUP BY 1,2`, batch.ID)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var status, message string
		var n int
		if err := rows.Scan(&status, &message, &n); err != nil {
			rows.Close()
			return nil, err
		}
		switch status {
		case "skipped":
			batch.Skipped += n
			batch.SkipReasons = append(batch.SkipReasons, davBatchReason{message, n})
		case "ready":
			batch.Succeeded += n
		case "failed":
			batch.Failed += n
		case "cancelled":
			batch.Cancelled += n
		}
		if status != "skipped" {
			batch.Total += n
		}
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return nil, err
	}
	if batch.Failed > 0 {
		failures, err := tx.QueryContext(ctx, `SELECT remote_path,message FROM webdav_hls_batch_items
			WHERE batch_id=? AND status='failed' ORDER BY remote_path LIMIT 20`, batch.ID)
		if err != nil {
			return nil, err
		}
		for failures.Next() {
			var item davBatchFailure
			if err := failures.Scan(&item.Path, &item.Message); err != nil {
				failures.Close()
				return nil, err
			}
			batch.Failures = append(batch.Failures, item)
		}
		err = failures.Err()
		failures.Close()
		if err != nil {
			return nil, err
		}
	}
	var current string
	err = tx.QueryRowContext(ctx, `SELECT remote_path FROM webdav_hls_batch_items WHERE batch_id=? AND status='processing'`, batch.ID).Scan(&current)
	if err == nil {
		record, err := scanDAVHLS(tx.QueryRowContext(ctx, `SELECT `+davHLSColumns+` FROM webdav_hls h
			JOIN webdav_hls_batch_items i ON i.version=h.version WHERE i.batch_id=? AND i.remote_path=?`, batch.ID, current))
		if errors.Is(err, sql.ErrNoRows) {
			record = davHLSRecord{Path: current, Status: "processing", Phase: "checking"}
		} else if err != nil {
			return nil, err
		}
		batch.Current = &record
	} else if !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}
	return &batch, tx.Commit()
}

func (a *app) davHLSAdminBatch(w http.ResponseWriter, r *http.Request, source string) {
	ctx := r.Context()
	var exists int
	if err := a.db.QueryRowContext(ctx, "SELECT 1 FROM webdav_sources WHERE id=?", source).Scan(&exists); err != nil {
		http.NotFound(w, r)
		return
	}
	if r.Method == http.MethodGet {
		batch, err := a.davBatchStatus(ctx, source)
		if err != nil {
			jsonOut(w, 500, map[string]string{"error": "无法读取全量任务"})
			return
		}
		jsonOut(w, 200, map[string]any{"batch": batch})
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "GET, POST")
		jsonOut(w, 405, nil)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	var command struct {
		Action  string `json:"action"`
		BatchID string `json:"batchId"`
	}
	if !body(r, &command) {
		jsonOut(w, 400, map[string]string{"error": "无效操作"})
		return
	}
	var updated bool
	var err error
	switch command.Action {
	case "scan":
		command.BatchID = id("davscan")
		updated, err = a.createDAVBatch(ctx, source, command.BatchID)
	case "start", "pause", "resume", "cancel":
		updated, err = a.changeDAVBatch(ctx, source, command.BatchID, command.Action)
	default:
		jsonOut(w, 400, map[string]string{"error": "无效操作"})
		return
	}
	if err != nil {
		log.Printf("WebDAV batch %s: %v", command.Action, err)
		jsonOut(w, 500, map[string]string{"error": "无法更新全量任务"})
		return
	}
	if !updated {
		jsonOut(w, 409, map[string]string{"error": "来源已关闭或任务状态已变化，请刷新后重试"})
		return
	}
	switch command.Action {
	case "scan":
		go a.runDAVBatchScan(command.BatchID)
	case "cancel":
		a.cancelDAVBatch(command.BatchID)
	}
	a.wakeDAVHLSWorker()
	batch, err := a.davBatchStatus(ctx, source)
	if err != nil {
		jsonOut(w, 500, map[string]string{"error": "无法读取全量任务"})
		return
	}
	jsonOut(w, 200, map[string]any{"batch": batch})
}

func (a *app) createDAVBatch(ctx context.Context, source, id string) (bool, error) {
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	if _, err = tx.ExecContext(ctx, `DELETE FROM webdav_hls_batches WHERE source_id=? AND status IN ('completed','cancelled','failed')`, source); err != nil {
		return false, err
	}
	res, err := tx.ExecContext(ctx, `INSERT INTO webdav_hls_batches(id,source_id,revision,status,updated_at)
		SELECT ?,s.id,COALESCE(r.revision,0),'scanning',? FROM webdav_sources s
		LEFT JOIN webdav_hls_source_revisions r ON r.source_id=s.id WHERE s.id=? AND s.enabled=1
		ON CONFLICT(source_id) DO NOTHING`, id, now(), source)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	if err != nil || n == 0 {
		return false, err
	}
	return true, tx.Commit()
}

func (a *app) changeDAVBatch(ctx context.Context, source, id, action string) (bool, error) {
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	stateSQL, allowed := "", ""
	switch action {
	case "start":
		stateSQL = `CASE WHEN EXISTS(SELECT 1 FROM webdav_hls_batch_items WHERE batch_id=webdav_hls_batches.id AND status='waiting') THEN 'running' ELSE 'completed' END`
		allowed = "'ready'"
	case "pause":
		stateSQL = `CASE WHEN EXISTS(SELECT 1 FROM webdav_hls_batch_items WHERE batch_id=webdav_hls_batches.id AND status='processing') THEN 'pausing' ELSE 'paused' END`
		allowed = "'running'"
	case "resume":
		stateSQL = "'running'"
		allowed = "'pausing','paused'"
	case "cancel":
		stateSQL = "'cancelled'"
		allowed = "'scanning','ready','running','pausing','paused'"
	}
	res, err := tx.ExecContext(ctx, `UPDATE webdav_hls_batches SET status=`+stateSQL+
		`,updated_at=? WHERE id=? AND source_id=? AND status IN (`+allowed+`)`, now(), id, source)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	if err != nil || n == 0 {
		return false, err
	}
	if action == "cancel" {
		// The renderer can have committed its final segments just before cancel.
		if _, err = tx.ExecContext(ctx, `UPDATE webdav_hls_batch_items AS i SET status='ready'
			WHERE batch_id=? AND status='processing'
			AND EXISTS(SELECT 1 FROM webdav_hls h WHERE h.version=i.version AND h.status='ready')`, id); err != nil {
			return false, err
		}
		if _, err = tx.ExecContext(ctx, `DELETE FROM webdav_hls WHERE status IN ('queued','processing')
			AND version IN (SELECT version FROM webdav_hls_batch_items WHERE batch_id=? AND status='processing')`, id); err != nil {
			return false, err
		}
		if _, err = tx.ExecContext(ctx, `UPDATE webdav_hls_batch_items SET status='cancelled'
			WHERE batch_id=? AND status IN ('waiting','processing')`, id); err != nil {
			return false, err
		}
	}
	return true, tx.Commit()
}

type davBatchControl struct {
	cancel context.CancelFunc
}

func (a *app) trackDAVBatch(id string) (context.Context, func()) {
	ctx, cancel := context.WithCancel(context.Background())
	control := &davBatchControl{cancel: cancel}
	a.davBatchMu.Lock()
	if a.davBatchCancels == nil {
		a.davBatchCancels = map[string]*davBatchControl{}
	}
	a.davBatchCancels[id] = control
	a.davBatchMu.Unlock()
	return ctx, func() {
		cancel()
		a.davBatchMu.Lock()
		if a.davBatchCancels[id] == control {
			delete(a.davBatchCancels, id)
		}
		a.davBatchMu.Unlock()
	}
}

func (a *app) cancelDAVBatch(id string) {
	a.davBatchMu.Lock()
	defer a.davBatchMu.Unlock()
	if control := a.davBatchCancels[id]; control != nil {
		control.cancel()
	}
}

func (a *app) scheduledDAVBatchProtection(ctx context.Context, source string, revision int64) (bool, map[string]bool, error) {
	rows, err := a.db.QueryContext(ctx, `SELECT b.status,COALESCE(i.remote_path,'') FROM webdav_hls_batches b
		LEFT JOIN webdav_hls_batch_items i ON b.status<>'scanning' AND i.batch_id=b.id AND i.status IN ('waiting','processing')
		WHERE b.source_id=? AND b.revision=? AND b.status IN ('scanning','ready','running','pausing','paused')`, source, revision)
	if err != nil {
		return false, nil, err
	}
	defer rows.Close()
	protected := map[string]bool{}
	for rows.Next() {
		var status, path string
		if err := rows.Scan(&status, &path); err != nil {
			return false, nil, err
		}
		if status == "scanning" {
			return true, nil, nil
		}
		if path != "" {
			protected[path] = true
		}
	}
	return false, protected, rows.Err()
}

func davBatchSourceSuffix(path string) (string, bool) {
	suffix := strings.TrimPrefix(path, webDAVHLSAdminRoute)
	return strings.CutSuffix(suffix, "/batch")
}
