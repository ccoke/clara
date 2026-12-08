package main

import (
	"context"
	"database/sql"
	"errors"
	"log"
	"os"
	"strings"
)

func (a *app) runDAVBatchScan(id string) {
	ctx, release := a.trackDAVBatch(id)
	defer release()
	if err := a.scanDAVHLSBatch(ctx, id); err != nil && ctx.Err() == nil && !errors.Is(err, sql.ErrNoRows) {
		log.Printf("WebDAV full scan %s: %v", id, err)
		_, _ = a.db.Exec(`UPDATE webdav_hls_batches SET status='failed',error_message=?,updated_at=?
			WHERE id=? AND status='scanning'`, "无法完成来源扫描，请检查连接或来源设置", now(), id)
	}
}

func (a *app) scanDAVHLSBatch(ctx context.Context, id string) error {
	var sourceID string
	var revision int64
	if err := a.db.QueryRowContext(ctx, `SELECT source_id,revision FROM webdav_hls_batches WHERE id=? AND status='scanning'`, id).Scan(&sourceID, &revision); err != nil {
		return err
	}
	source, actual, err := a.davHLSSource(ctx, sourceID)
	if err != nil || actual != revision {
		return errors.New("source changed during scan")
	}
	records, err := a.davHLSRows(ctx, sourceID, nil)
	if err != nil {
		return err
	}
	ready := map[string]davHLSRecord{}
	for _, record := range records {
		if record.visible().Status == "ready" {
			ready[record.Path] = record
		}
	}
	directories, videos, reused := 0, 0, 0
	seenDirs, seenVideos := map[string]bool{"": true}, map[string]bool{}
	folders := []string{""}
	type candidate struct{ path, status, message string }
	items := make([]candidate, 0, 64)
	flush := func() error {
		tx, err := a.db.BeginTx(ctx, nil)
		if err != nil {
			return err
		}
		defer tx.Rollback()
		result, err := tx.ExecContext(ctx, `UPDATE webdav_hls_batches SET directories=?,videos=?,reused=?,updated_at=?
			WHERE id=? AND status='scanning' AND EXISTS (
			  SELECT 1 FROM webdav_sources s LEFT JOIN webdav_hls_source_revisions r ON r.source_id=s.id
			  WHERE s.id=webdav_hls_batches.source_id AND s.enabled=1 AND COALESCE(r.revision,0)=webdav_hls_batches.revision
			)`, directories, videos, reused, now(), id)
		if err != nil {
			return err
		}
		if count, _ := result.RowsAffected(); count == 0 {
			return errors.New("source or scan state changed")
		}
		for _, item := range items {
			if _, err = tx.ExecContext(ctx, `INSERT INTO webdav_hls_batch_items(batch_id,remote_path,status,message) VALUES(?,?,?,?)`, id, item.path, item.status, item.message); err != nil {
				return err
			}
		}
		if err = tx.Commit(); err != nil {
			return err
		}
		items = items[:0]
		return nil
	}
	for len(folders) > 0 {
		folder := folders[len(folders)-1]
		folders = folders[:len(folders)-1]
		entries, err := a.listDAVDirectory(ctx, source, folder)
		if err != nil {
			return err
		}
		directories++
		for _, entry := range entries {
			if err := ctx.Err(); err != nil {
				return err
			}
			if entry.Directory {
				if !seenDirs[entry.Path] {
					seenDirs[entry.Path] = true
					folders = append(folders, entry.Path)
				}
				continue
			}
			file, supported := davHLSPath(entry.Path)
			if !supported && !strings.HasPrefix(strings.ToLower(entry.ContentType), "video/") {
				continue
			}
			if file == "" || seenVideos[file] {
				continue
			}
			seenVideos[file] = true
			videos++
			item := candidate{path: file, status: "waiting"}
			switch {
			case !supported:
				item.status, item.message = "skipped", "格式暂不支持 HLS"
			case entry.Size > davImportMaxBytes:
				item.status, item.message = "skipped", "原始视频超过 8 GiB"
			default:
				if record, ok := ready[file]; ok {
					remote, err := probeDAVHLS(ctx, source, file)
					if err != nil && !errors.Is(err, os.ErrNotExist) {
						return err
					}
					if err == nil && remote.fingerprint == record.fingerprint {
						reused++
						continue
					}
				}
			}
			items = append(items, item)
			if len(items) == cap(items) {
				if err := flush(); err != nil {
					return err
				}
			}
		}
		if err := flush(); err != nil {
			return err
		}
	}
	_, err = a.db.ExecContext(ctx, `UPDATE webdav_hls_batches SET status=CASE WHEN EXISTS (
		SELECT 1 FROM webdav_hls_batch_items WHERE batch_id=webdav_hls_batches.id AND status='waiting'
	) THEN 'ready' ELSE 'completed' END,updated_at=? WHERE id=? AND status='scanning'`, now(), id)
	return err
}

// An unfinished conversion can be retried after a restart. The renderer's
// completed version remains authoritative if it committed before shutdown.
func (a *app) recoverDAVBatches() error {
	tx, err := a.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, statement := range []string{
		`UPDATE webdav_hls_batch_items AS i SET status='ready'
			WHERE status='processing' AND EXISTS(SELECT 1 FROM webdav_hls h WHERE h.version=i.version AND h.status='ready')`,
		`DELETE FROM webdav_hls WHERE status IN ('processing','queued')
			AND version IN (SELECT version FROM webdav_hls_batch_items WHERE status='processing')`,
		`UPDATE webdav_hls_batch_items SET status='waiting',version='' WHERE status='processing'`,
		`UPDATE webdav_hls_batches SET status='paused' WHERE status='pausing'`,
		`DELETE FROM webdav_hls_batch_items WHERE batch_id IN (SELECT id FROM webdav_hls_batches WHERE status='scanning')`,
		`UPDATE webdav_hls_batches SET directories=0,videos=0,reused=0 WHERE status='scanning'`,
	} {
		if _, err = tx.Exec(statement); err != nil {
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	rows, err := a.db.Query("SELECT id FROM webdav_hls_batches WHERE status='scanning'")
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return err
		}
		go a.runDAVBatchScan(id)
	}
	return rows.Err()
}

type davBatchWork struct {
	id, path, source string
	revision         int64
}

func (a *app) runOneDAVBatchVideo() (bool, error) {
	var work davBatchWork
	err := a.db.QueryRow(`UPDATE webdav_hls_batch_items SET status='processing'
		WHERE rowid = (SELECT i.rowid FROM webdav_hls_batch_items i JOIN webdav_hls_batches b ON b.id=i.batch_id
			WHERE i.status='waiting' AND b.status='running' ORDER BY b.updated_at,i.remote_path LIMIT 1)
		RETURNING batch_id,remote_path,(SELECT source_id FROM webdav_hls_batches WHERE id=batch_id),
		(SELECT revision FROM webdav_hls_batches WHERE id=batch_id)`).Scan(&work.id, &work.path, &work.source, &work.revision)
	if errors.Is(err, sql.ErrNoRows) {
		_, err = a.db.Exec(`UPDATE webdav_hls_batches SET status='completed',updated_at=? WHERE status='running'
			AND NOT EXISTS (SELECT 1 FROM webdav_hls_batch_items i WHERE i.batch_id=webdav_hls_batches.id
				AND i.status IN ('waiting','processing'))`, now())
		return false, err
	}
	if err != nil {
		return false, err
	}
	ctx, release := a.trackDAVBatch(work.id)
	defer release()
	status, message := a.convertDAVBatchVideo(ctx, work)
	if ctx.Err() == nil {
		if _, err := a.db.Exec(`UPDATE webdav_hls_batch_items SET status=?,message=?,version=CASE WHEN ?='waiting' THEN '' ELSE version END
			WHERE batch_id=? AND remote_path=? AND status='processing'`, status, message, status, work.id, work.path); err != nil {
			return false, err
		}
	}
	_, err = a.db.Exec(`UPDATE webdav_hls_batches SET status=CASE
		WHEN NOT EXISTS(SELECT 1 FROM webdav_hls_batch_items i WHERE i.batch_id=webdav_hls_batches.id AND i.status IN ('waiting','processing')) THEN 'completed'
		WHEN status='pausing' THEN 'paused' ELSE status END,updated_at=?
		WHERE id=? AND status IN ('running','pausing')`, now(), work.id)
	return true, err
}

func (a *app) convertDAVBatchVideo(ctx context.Context, work davBatchWork) (string, string) {
	var active bool
	if err := a.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM webdav_hls_batches WHERE id=? AND status IN ('running','pausing'))`, work.id).Scan(&active); err != nil || !active {
		return "cancelled", ""
	}
	source, revision, err := a.davHLSSource(ctx, work.source)
	if err != nil || revision != work.revision {
		_, _ = a.db.ExecContext(ctx, `UPDATE webdav_hls_batches SET status='failed',error_message='来源已停用或配置已修改，请重新扫描',updated_at=?
			WHERE id=? AND status IN ('running','pausing')`, now(), work.id)
		return "failed", "来源已停用或配置已修改"
	}
	remote, err := probeDAVHLS(ctx, source, work.path)
	if err != nil {
		return "failed", "原始视频不可读取"
	}
	if remote.size > davImportMaxBytes {
		return "failed", "原始视频超过 8 GiB"
	}
	records, err := a.davHLSRows(ctx, work.source, []string{work.path})
	if err != nil {
		return "failed", "无法读取转码记录"
	}
	if len(records) > 0 && records[0].fingerprint == remote.fingerprint && records[0].visible().Status == "ready" {
		return "ready", ""
	}
	job, err := a.beginDAVBatchConversion(ctx, work, remote)
	if errors.Is(err, sql.ErrNoRows) {
		return "waiting", ""
	}
	if err != nil {
		return "failed", "无法创建转码记录"
	}
	a.processDAVHLSContext(ctx, job)
	var status, message string
	err = a.db.QueryRowContext(ctx, `SELECT status,error_message FROM webdav_hls WHERE version=?`, job.Version).Scan(&status, &message)
	if err != nil {
		return "failed", "无法读取转码结果"
	}
	if status != "ready" && status != "failed" {
		return "failed", "转换未完成"
	}
	return status, message
}

func (a *app) beginDAVBatchConversion(ctx context.Context, work davBatchWork, remote davHLSFileVersion) (davHLSRecord, error) {
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return davHLSRecord{}, err
	}
	defer tx.Rollback()
	row := tx.QueryRowContext(ctx, `INSERT INTO webdav_hls(source_id,remote_path,source_revision,source_fingerprint,version,status,phase,updated_at)
		SELECT b.source_id,?,b.revision,?,lower(hex(randomblob(16))),'processing','downloading',? FROM webdav_hls_batches b
		JOIN webdav_sources s ON s.id=b.source_id
		LEFT JOIN webdav_hls_source_revisions r ON r.source_id=s.id
		WHERE b.id=? AND b.status IN ('running','pausing') AND s.enabled=1 AND b.revision=COALESCE(r.revision,0)
		ON CONFLICT(source_id,remote_path) DO UPDATE SET source_revision=excluded.source_revision,
			source_fingerprint=excluded.source_fingerprint,version=excluded.version,status='processing',phase='downloading',
			progress=NULL,segment_count=0,error_message='',updated_at=excluded.updated_at
		WHERE webdav_hls.status NOT IN ('queued','processing') OR webdav_hls.source_revision<>excluded.source_revision
		RETURNING source_id,remote_path,version,status,phase,progress,segment_count,error_message,updated_at,source_fingerprint,source_revision`,
		work.path, remote.fingerprint, now(), work.id)
	job, err := scanDAVHLS(row)
	if err != nil {
		return job, err
	}
	result, err := tx.ExecContext(ctx, `UPDATE webdav_hls_batch_items SET version=? WHERE batch_id=? AND remote_path=? AND status='processing'`,
		job.Version, work.id, work.path)
	if err != nil {
		return job, err
	}
	if count, _ := result.RowsAffected(); count == 0 {
		return job, sql.ErrNoRows
	}
	return job, tx.Commit()
}
