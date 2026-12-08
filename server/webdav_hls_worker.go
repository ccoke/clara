package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type davHLSFileVersion struct {
	fingerprint string
	size        int64
	modified    string
}

func probeDAVHLS(ctx context.Context, source webDAVInput, file string) (davHLSFileVersion, error) {
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	result := davHLSFileVersion{size: -1}
	resp, err := openDAVMedia(ctx, source, http.MethodHead, file, "")
	if err != nil {
		return result, err
	}
	resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusNotFound, http.StatusGone:
		return result, os.ErrNotExist
	case http.StatusOK:
		result.size = resp.ContentLength
		etag, modified := resp.Header.Get("ETag"), resp.Header.Get("Last-Modified")
		result.modified = modified
		if etag != "" || modified != "" {
			result.fingerprint = fingerprintDir(fmt.Sprintf("%q:%q:%d", etag, modified, result.size))
			return result, nil
		}
	case http.StatusMethodNotAllowed, http.StatusNotImplemented:
	default:
		return result, fmt.Errorf("WebDAV 返回 HTTP %d", resp.StatusCode)
	}

	// A few DAV servers omit validators or do not implement HEAD. A bounded
	// prefix gives them a version key without downloading the entire file.
	resp, err = openDAVMedia(ctx, source, http.MethodGet, file, "bytes=0-65535")
	if err != nil {
		return result, err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusNotFound, http.StatusGone:
		return result, os.ErrNotExist
	case http.StatusOK:
		result.size = resp.ContentLength
	case http.StatusPartialContent:
		_, size, found := strings.Cut(resp.Header.Get("Content-Range"), "/")
		if found {
			if parsed, err := strconv.ParseInt(size, 10, 64); err == nil && parsed >= 0 {
				result.size = parsed
			}
		}
	default:
		return result, fmt.Errorf("WebDAV 返回 HTTP %d", resp.StatusCode)
	}
	prefix, err := io.ReadAll(io.LimitReader(resp.Body, 65536))
	if err != nil || len(prefix) == 0 {
		return result, io.ErrUnexpectedEOF
	}
	result.modified = resp.Header.Get("Last-Modified")
	result.fingerprint = fingerprintDir(fmt.Sprintf("%q:%q:%d:", resp.Header.Get("ETag"),
		resp.Header.Get("Last-Modified"), result.size) + string(prefix))
	return result, nil
}

func (a *app) wakeDAVHLSWorker() {
	select {
	case a.davHLSWake <- struct{}{}:
	default:
	}
}

func (a *app) recoverDAVHLSJobs() error {
	_, err := a.db.Exec(`UPDATE webdav_hls SET status='queued',phase='queued',progress=NULL,
		segment_count=0,error_message='',updated_at=? WHERE status='processing'`, now())
	return err
}

func (a *app) runDAVHLSWorker() {
	if err := a.recoverDAVHLSJobs(); err != nil {
		log.Printf("WebDAV HLS recovery failed: %v", err)
	}
	a.pruneDAVHLS()
	nextPrune := time.Now().Add(time.Hour)
	tick := time.NewTicker(15 * time.Second)
	defer tick.Stop()
	for {
		if time.Now().After(nextPrune) {
			a.pruneDAVHLS()
			nextPrune = time.Now().Add(time.Hour)
		}
		job, err := a.claimDAVHLSJob()
		if err == nil {
			a.processDAVHLS(job)
			continue
		}
		if !errors.Is(err, sql.ErrNoRows) {
			log.Printf("WebDAV HLS queue unavailable: %v", err)
		}
		if ran, err := a.runOneDAVBatchVideo(); err != nil {
			log.Printf("WebDAV batch queue unavailable: %v", err)
		} else if ran {
			continue
		}
		select {
		case <-a.davHLSWake:
		case <-tick.C:
		}
	}
}

func (a *app) claimDAVHLSJob() (davHLSRecord, error) {
	row := a.db.QueryRow(`UPDATE webdav_hls AS h
		SET status='processing',phase='downloading',progress=NULL,segment_count=0,updated_at=?
		WHERE h.version=(SELECT version FROM webdav_hls WHERE status='queued' ORDER BY updated_at,version LIMIT 1)
		  AND h.status='queued'
		RETURNING source_id,remote_path,version,status,phase,progress,segment_count,error_message,
			updated_at,source_fingerprint,source_revision`, now())
	return scanDAVHLS(row)
}

func (a *app) processDAVHLS(job davHLSRecord) {
	a.processDAVHLSContext(context.Background(), job)
}

func (a *app) processDAVHLSContext(parent context.Context, job davHLSRecord) {
	if !validDAVHLSVersion(job.Version) {
		a.failDAVHLS(job, "无效的转码任务")
		return
	}
	ctx, cancel := context.WithTimeout(parent, 40*time.Minute)
	defer cancel()
	source, revision, err := a.davHLSSource(ctx, job.SourceID)
	if err != nil || revision != job.revision {
		a.failDAVHLS(job, "WebDAV 来源已变更或停用")
		return
	}
	before, err := probeDAVHLS(ctx, source, job.Path)
	if err != nil || before.fingerprint != job.fingerprint {
		a.failDAVHLS(job, "原始视频已变更或不可读取")
		return
	}
	if err := os.MkdirAll(davHLSRoot(), 0750); err != nil {
		a.failDAVHLS(job, "无法创建 HLS 缓存目录")
		return
	}
	stage, err := os.MkdirTemp(davHLSRoot(), ".work-")
	if err != nil {
		a.failDAVHLS(job, "无法创建视频临时目录")
		return
	}
	defer os.RemoveAll(stage)
	stagedFile := filepath.Join(stage, "source"+filepath.Ext(job.Path))

	downloadCtx, stopDownload := context.WithTimeout(ctx, 15*time.Minute)
	var lastUpdate time.Time
	received, err := downloadDAVImportProgress(downloadCtx, source, job.Path, stagedFile, davImportMaxBytes,
		func(received, total int64) {
			if time.Since(lastUpdate) < time.Second {
				return
			}
			lastUpdate = time.Now()
			if total < 0 {
				total = before.size
			}
			var progress *float64
			if total > 0 {
				ratio := min(float64(received)/float64(total), 1)
				progress = &ratio
			}
			a.setDAVHLSProgress(job, "downloading", progress, 0)
		})
	stopDownload()
	if err != nil {
		if errors.Is(err, errDAVImportTooLarge) {
			a.failDAVHLS(job, "原始视频超过 8 GiB")
		} else {
			a.failDAVHLS(job, "下载原始视频失败")
		}
		return
	}
	if before.size > 0 && received != before.size {
		a.failDAVHLS(job, "原始视频在下载期间发生变化")
		return
	}

	zero := 0.0
	a.setDAVHLSProgress(job, "transcoding", &zero, 0)
	ready := false
	defer func() {
		if !ready {
			_ = os.RemoveAll(job.output())
		}
	}()
	inputArgs := []string{"-protocol_whitelist", "file", "-format_whitelist", "mov,matroska,webm,avi,mpeg,mpegts"}
	err = transcodeVideoHLS(ctx, "webdav-"+job.Version, job.output(), stagedFile, inputArgs,
		func(progress *float64, segments int) {
			a.setDAVHLSProgress(job, "transcoding", progress, segments)
		})
	if err != nil {
		log.Printf("WebDAV HLS transcode %s: %v", job.Version, err)
		a.failDAVHLS(job, "视频转码失败，请检查原片格式或重试")
		return
	}
	after, err := probeDAVHLS(ctx, source, job.Path)
	if err != nil || after.fingerprint != job.fingerprint {
		a.failDAVHLS(job, "原始视频在转码期间发生变化")
		return
	}
	res, err := a.db.Exec(`UPDATE webdav_hls SET status='ready',phase='ready',progress=1,
		segment_count=?,updated_at=? WHERE version=? AND status='processing' AND EXISTS (
			SELECT 1 FROM webdav_sources s LEFT JOIN webdav_hls_source_revisions sr ON sr.source_id=s.id
			WHERE s.id=? AND s.enabled=1 AND COALESCE(sr.revision,0)=?
		)`, countHLSSegments(job.output()), now(), job.Version, job.SourceID, job.revision)
	if err == nil {
		count, _ := res.RowsAffected()
		ready = count > 0
	}
	if !ready {
		a.failDAVHLS(job, "无法保存转码结果，来源可能已变更")
	}
}

func (a *app) setDAVHLSProgress(job davHLSRecord, phase string, progress *float64, segmentCount int) {
	_, _ = a.db.Exec(`UPDATE webdav_hls SET phase=?,progress=?,segment_count=?,updated_at=?
		WHERE version=? AND status='processing'`, phase, progress, segmentCount, now(), job.Version)
}

func (a *app) failDAVHLS(job davHLSRecord, message string) {
	if _, err := a.db.Exec(`UPDATE webdav_hls SET status='failed',phase='failed',progress=NULL,
		segment_count=0,error_message=?,updated_at=? WHERE version=? AND status='processing'`,
		message, now(), job.Version); err != nil {
		log.Printf("WebDAV HLS %s could not record failure: %v", job.Version, err)
	}
}

func (a *app) pruneDAVHLS() {
	if _, err := a.db.Exec(`DELETE FROM webdav_hls WHERE NOT EXISTS (
		SELECT 1 FROM webdav_sources s LEFT JOIN webdav_hls_source_revisions sr ON sr.source_id=s.id
		WHERE s.id=webdav_hls.source_id AND COALESCE(sr.revision,0)=webdav_hls.source_revision
	)`); err != nil {
		return
	}
	rows, err := a.db.Query("SELECT version FROM webdav_hls WHERE status='ready'")
	if err != nil {
		return
	}
	keep := map[string]bool{}
	for rows.Next() {
		var version string
		if rows.Scan(&version) == nil {
			keep[version] = true
		}
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return
	}

	entries, err := os.ReadDir(davHLSRoot())
	if err != nil {
		return
	}
	for _, entry := range entries {
		name := entry.Name()
		if !keep[name] && (validDAVHLSVersion(name) || strings.HasPrefix(name, ".work-") ||
			strings.HasPrefix(name, ".processing-")) {
			_ = os.RemoveAll(filepath.Join(davHLSRoot(), name))
		}
	}
}
