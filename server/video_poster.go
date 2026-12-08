package main

import (
	"context"
	"crypto/sha256"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	videoPosterWorkers   = 2
	videoPosterTimeout   = 6 * time.Second
	videoPosterMaxBytes  = 512 << 10
	videoPosterCacheSize = 128 << 20
	videoPosterMaxFiles  = 4096
	videoPosterPreset    = "first-frame-jpeg-v1"
)

func (a *app) serveVideoPoster(w http.ResponseWriter, r *http.Request, mediaID, source, name string, stillAuthorized func() bool) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if !videoExtensions[strings.ToLower(filepath.Ext(name))] {
		http.NotFound(w, r)
		return
	}
	info, err := os.Stat(source)
	if err != nil || !info.Mode().IsRegular() {
		http.NotFound(w, r)
		return
	}
	// Avoid reading the original file to validate a potentially cached poster.
	// Use sub-second timestamps and file identity to detect source replacement.
	revision := fmt.Sprintf("%s\x00%s\x00%s\x00%d\x00%d\x00%s",
		videoPosterPreset, mediaID, source, info.Size(), info.ModTime().UnixNano(), posterFileIdentity(info))
	key := fmt.Sprintf("%x", sha256.Sum256([]byte(revision)))
	root := os.Getenv("CLARA_DATA")
	if root == "" {
		root = "/data"
	}
	dir := filepath.Join(root, "previews", "video-posters")
	target := filepath.Join(dir, key+".jpg")
	file := openVideoPoster(target)
	if file == nil {
		if !a.startVideoPoster(mediaID) {
			videoPosterBusy(w)
			return
		}
		defer a.finishVideoPoster(mediaID)
		file = openVideoPoster(target)
		if file == nil {
			ctx, cancel := context.WithTimeout(r.Context(), videoPosterTimeout)
			defer cancel()
			if err := createVideoPoster(ctx, dir, target, source, info); err != nil {
				if ctx.Err() != nil {
					videoPosterBusy(w)
				} else {
					http.NotFound(w, r)
				}
				return
			}
			file = openVideoPoster(target)
			if file == nil {
				http.NotFound(w, r)
				return
			}
			a.maybeSweepVideoPosters(dir)
		}
	}
	defer file.Close()
	if stillAuthorized != nil && !stillAuthorized() {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "image/jpeg")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "private, no-cache")
	w.Header().Set("ETag", strconv.Quote(key))
	http.ServeContent(w, r, "poster.jpg", time.Time{}, file)
}

func videoPosterBusy(w http.ResponseWriter) {
	w.Header().Set("Retry-After", "1")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusServiceUnavailable)
}

func (a *app) startVideoPoster(mediaID string) bool {
	a.posterMu.Lock()
	defer a.posterMu.Unlock()
	if _, active := a.posterActive[mediaID]; active || len(a.posterActive) >= videoPosterWorkers {
		return false
	}
	if a.posterActive == nil {
		a.posterActive = make(map[string]struct{})
	}
	a.posterActive[mediaID] = struct{}{}
	return true
}

func (a *app) finishVideoPoster(mediaID string) {
	a.posterMu.Lock()
	delete(a.posterActive, mediaID)
	a.posterMu.Unlock()
}

func openVideoPoster(path string) *os.File {
	file, err := os.Open(path)
	if err != nil {
		return nil
	}
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 || info.Size() > videoPosterMaxBytes {
		_ = file.Close()
		return nil
	}
	return file
}

func createVideoPoster(ctx context.Context, dir, target, source string, before os.FileInfo) error {
	if err := os.MkdirAll(dir, 0755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".frame-*.jpg")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if err = tmp.Close(); err != nil {
		return err
	}
	cmd := exec.CommandContext(ctx, "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error",
		"-protocol_whitelist", "file", "-format_whitelist", "mov,matroska,webm,avi,mpeg,mpegts,mpegvideo",
		"-threads", "1", "-i", source, "-map", "0:V:0", "-frames:v", "1",
		"-vf", "scale=480:480:force_original_aspect_ratio=decrease",
		"-threads", "1", "-q:v", "4", "-f", "image2", "-update", "1", "-y", tmp.Name())
	if err = cmd.Run(); err != nil {
		return err
	}
	if out := openVideoPoster(tmp.Name()); out != nil {
		_ = out.Close()
	} else {
		return fmt.Errorf("FFmpeg did not produce a usable video poster")
	}
	after, err := os.Stat(source)
	if err != nil || !sameHLSSourceState(before, after) {
		return fmt.Errorf("video source changed while creating poster")
	}
	return os.Rename(tmp.Name(), target)
}

func (a *app) maybeSweepVideoPosters(dir string) {
	a.posterMu.Lock()
	if time.Since(a.posterSweepAt) < 15*time.Minute {
		a.posterMu.Unlock()
		return
	}
	a.posterSweepAt = time.Now()
	a.posterMu.Unlock()

	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	type cachedPoster struct {
		name string
		size int64
		time time.Time
	}
	cached := make([]cachedPoster, 0, len(entries))
	var size int64
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, ".frame-") {
			if info, err := entry.Info(); err == nil && time.Since(info.ModTime()) > time.Hour {
				_ = os.Remove(filepath.Join(dir, name))
			}
			continue
		}
		if len(name) != 68 || !strings.HasSuffix(name, ".jpg") {
			continue
		}
		if info, err := entry.Info(); err == nil && info.Mode().IsRegular() {
			size += info.Size()
			cached = append(cached, cachedPoster{name, info.Size(), info.ModTime()})
		}
	}
	if size <= videoPosterCacheSize && len(cached) <= videoPosterMaxFiles {
		return
	}
	sort.Slice(cached, func(i, j int) bool { return cached[i].time.Before(cached[j].time) })
	count := len(cached)
	for _, entry := range cached {
		if size <= videoPosterCacheSize && count <= videoPosterMaxFiles {
			return
		}
		if err := os.Remove(filepath.Join(dir, entry.name)); err == nil {
			size -= entry.size
			count--
		}
	}
}
