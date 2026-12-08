package main

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const hlsSourceCacheLimit = 1024

const hlsSourceHashCacheMigration = `
CREATE TABLE hls_source_hash_cache (
	path TEXT PRIMARY KEY,
	file_revision TEXT NOT NULL,
	digest TEXT NOT NULL
);
`

type hlsSource struct {
	fingerprint string
	digest      string
	info        os.FileInfo
}

type hlsSourceHash struct {
	info  os.FileInfo
	ready chan struct{}
	hash  string
	err   error
}

func (a *app) hlsSource(path string) (hlsSource, error) {
	info, err := os.Stat(path)
	if err != nil {
		return hlsSource{}, err
	}
	if !info.Mode().IsRegular() {
		return hlsSource{}, errors.New("video source is not a regular file")
	}

	a.hlsSourceMu.Lock()
	entry := a.hlsSourceHashes[path]
	if entry != nil && sameHLSSourceState(info, entry.info) {
		a.hlsSourceMu.Unlock()
		<-entry.ready
	} else {
		entry = &hlsSourceHash{info: info, ready: make(chan struct{})}
		if a.hlsSourceHashes == nil {
			a.hlsSourceHashes = make(map[string]*hlsSourceHash)
		}
		if len(a.hlsSourceHashes) >= hlsSourceCacheLimit {
			for key := range a.hlsSourceHashes {
				delete(a.hlsSourceHashes, key)
				break
			}
		}
		a.hlsSourceHashes[path] = entry
		a.hlsSourceMu.Unlock()

		entry.hash, entry.err = a.loadHLSSourceHash(path, info)
		close(entry.ready)
		if entry.err != nil {
			a.hlsSourceMu.Lock()
			if a.hlsSourceHashes[path] == entry {
				delete(a.hlsSourceHashes, path)
			}
			a.hlsSourceMu.Unlock()
		}
	}
	if entry.err != nil {
		return hlsSource{}, entry.err
	}
	return hlsSource{
		fingerprint: hlsPresetVersion + ":sha256:" + entry.hash,
		digest:      entry.hash,
		info:        info,
	}, nil
}

func (a *app) loadHLSSourceHash(path string, info os.FileInfo) (string, error) {
	revision := hlsSourceRevision(info)
	if revision == "" || a.db == nil {
		return hashHLSSource(path, info)
	}

	var digest string
	if err := a.db.QueryRow(`SELECT digest FROM hls_source_hash_cache WHERE path=? AND file_revision=?`,
		path, revision).Scan(&digest); err == nil {
		return digest, nil
	}
	digest, err := hashHLSSource(path, info)
	if err != nil {
		return "", err
	}
	// The cache is optional. A failed write must not block verified playback.
	_, _ = a.db.Exec(`INSERT INTO hls_source_hash_cache(path,file_revision,digest) VALUES(?,?,?)
		ON CONFLICT(path) DO UPDATE SET file_revision=excluded.file_revision,digest=excluded.digest`,
		path, revision, digest)
	return digest, nil
}

func sameHLSSourceState(a, b os.FileInfo) bool {
	return os.SameFile(a, b) && a.Size() == b.Size() &&
		a.ModTime().Equal(b.ModTime()) && sameHLSSourceChangeTime(a, b)
}

func hashHLSSource(path string, info os.FileInfo) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	opened, err := file.Stat()
	if err != nil {
		return "", err
	}
	if !sameHLSSourceState(opened, info) {
		return "", errors.New("video source changed before reading")
	}
	hasher := sha256.New()
	if _, err := io.Copy(hasher, file); err != nil {
		return "", err
	}
	after, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	if !sameHLSSourceState(after, info) {
		return "", errors.New("video source changed while reading")
	}
	return hex.EncodeToString(hasher.Sum(nil)), nil
}

func (a *app) adoptLegacyHLS(mediaID string, source hlsSource, legacy hlsRecord) error {
	parts := strings.Split(legacy.fingerprint, ":")
	if legacy.status != "ready" || len(parts) != 3 || parts[0] != hlsPresetVersion ||
		legacy.version == "" || !hasHLSMaster(legacy.output) {
		return nil
	}
	length, lengthErr := strconv.ParseInt(parts[1], 10, 64)
	modified, modifiedErr := strconv.ParseInt(parts[2], 10, 64)
	if lengthErr != nil || modifiedErr != nil || length != source.info.Size() {
		return nil
	}
	actualModified := source.info.ModTime()
	exact := actualModified.UnixNano() == modified
	// Some copies truncate fractional seconds and tar can round them.
	legacyModified := time.Unix(0, modified)
	lessPrecise := actualModified.Nanosecond() == 0 &&
		(actualModified.Unix() == legacyModified.Unix() || actualModified.Unix() == legacyModified.Round(time.Second).Unix())
	if !exact && !lessPrecise {
		return nil
	}
	// Adopt only when the current bytes match the original immutable upload.
	var originalHash string
	err := a.db.QueryRow(`SELECT content_sha256 FROM media_upload_keys
		WHERE media_id=? AND length(content_sha256)=64 LIMIT 1`, mediaID).Scan(&originalHash)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	if originalHash != source.digest {
		return nil
	}
	_, err = a.db.Exec(`UPDATE video_hls SET source_fingerprint=?
		WHERE media_id=? AND source_fingerprint=? AND status='ready'`,
		source.fingerprint, mediaID, legacy.fingerprint)
	return err
}

func hasHLSMaster(output string) bool {
	if output == "" {
		return false
	}
	master, err := os.Stat(filepath.Join(output, "master.m3u8"))
	return err == nil && master.Mode().IsRegular() && master.Size() > 0
}
