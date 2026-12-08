package main

import (
	"context"
	"crypto/sha256"
	"fmt"
	"image/jpeg"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	imageThumbnailPreset   = "image-thumbnail-vaapi-v1"
	imageThumbnailWorkers  = 2
	imageThumbnailTimeout  = 45 * time.Second
	imageThumbnailMaxSize  = 512 << 10
	imageThumbnailMaxInput = 256 << 20
)

var imageThumbnailExtensions = map[string]bool{
	".jpg": true, ".jpeg": true, ".png": true,
}

func (a *app) serveImageThumbnail(w http.ResponseWriter, r *http.Request, mediaID, source, name string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if !imageThumbnailExtensions[strings.ToLower(filepath.Ext(name))] {
		http.NotFound(w, r)
		return
	}
	info, err := os.Stat(source)
	if err != nil || !info.Mode().IsRegular() || info.Size() > imageThumbnailMaxInput {
		http.NotFound(w, r)
		return
	}
	revision := fmt.Sprintf("%s\x00%s\x00%s\x00%d\x00%d\x00%s",
		imageThumbnailPreset, mediaID, source, info.Size(), info.ModTime().UnixNano(), posterFileIdentity(info))
	key := fmt.Sprintf("%x", sha256.Sum256([]byte(revision)))
	root := os.Getenv("CLARA_DATA")
	if root == "" {
		root = "/data"
	}
	dir := filepath.Join(root, "previews", "image-thumbnails")
	target := filepath.Join(dir, key+".jpg")
	file := openImageThumbnail(target)
	if file == nil {
		if !a.startImageThumbnail(mediaID) {
			videoPosterBusy(w)
			return
		}
		defer a.finishImageThumbnail(mediaID)
		file = openImageThumbnail(target)
		if file == nil {
			ctx, cancel := context.WithTimeout(r.Context(), imageThumbnailTimeout)
			defer cancel()
			if err := createImageThumbnail(ctx, dir, target, source, info); err != nil {
				if ctx.Err() != nil {
					videoPosterBusy(w)
				} else {
					http.NotFound(w, r)
				}
				return
			}
			file = openImageThumbnail(target)
			if file == nil {
				http.NotFound(w, r)
				return
			}
		}
	}
	defer file.Close()
	w.Header().Set("Content-Type", "image/jpeg")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Clara-Thumbnail", "1")
	w.Header().Set("Cache-Control", "private, no-cache")
	w.Header().Set("ETag", strconv.Quote(key))
	http.ServeContent(w, r, "thumbnail.jpg", time.Time{}, file)
}

func (a *app) startImageThumbnail(mediaID string) bool {
	a.thumbnailMu.Lock()
	defer a.thumbnailMu.Unlock()
	if _, active := a.thumbnailActive[mediaID]; active || len(a.thumbnailActive) >= imageThumbnailWorkers {
		return false
	}
	if a.thumbnailActive == nil {
		a.thumbnailActive = make(map[string]struct{})
	}
	a.thumbnailActive[mediaID] = struct{}{}
	return true
}

func (a *app) finishImageThumbnail(mediaID string) {
	a.thumbnailMu.Lock()
	delete(a.thumbnailActive, mediaID)
	a.thumbnailMu.Unlock()
}

func openImageThumbnail(path string) *os.File {
	file, err := os.Open(path)
	if err != nil {
		return nil
	}
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 || info.Size() > imageThumbnailMaxSize {
		_ = file.Close()
		return nil
	}
	if _, err = jpeg.DecodeConfig(file); err != nil {
		_ = file.Close()
		return nil
	}
	if _, err = file.Seek(0, 0); err != nil {
		_ = file.Close()
		return nil
	}
	return file
}

func createImageThumbnail(ctx context.Context, dir, target, source string, before os.FileInfo) error {
	if err := os.MkdirAll(dir, 0755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".thumbnail-*.jpg")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)
	if err = tmp.Close(); err != nil {
		return err
	}
	device := strings.TrimSpace(os.Getenv("CLARA_THUMBNAIL_VAAPI_DEVICE"))
	if device == "" {
		device = strings.TrimSpace(os.Getenv("CLARA_HLS_VAAPI_DEVICE"))
	}
	if device == "" {
		device = "/dev/dri/renderD128"
	}
	cmd := exec.CommandContext(ctx, "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error",
		"-init_hw_device", "vaapi=va:"+device, "-protocol_whitelist", "file",
		"-format_whitelist", "image2,jpeg_pipe,png_pipe", "-threads", "1", "-i", source,
		"-map", "0:v:0", "-frames:v", "1",
		"-vf", "format=nv12,hwupload,scale_vaapi=w=480:h=480:force_original_aspect_ratio=decrease,hwdownload,format=nv12",
		"-threads", "1", "-q:v", "4", "-f", "image2", "-update", "1", "-y", tmpPath)
	if output, runErr := cmd.CombinedOutput(); runErr != nil {
		return fmt.Errorf("GPU thumbnail generation failed: %w: %s", runErr, strings.TrimSpace(string(output)))
	}
	if out := openImageThumbnail(tmpPath); out != nil {
		_ = out.Close()
	} else {
		return fmt.Errorf("FFmpeg did not produce a usable JPEG thumbnail")
	}
	after, err := os.Stat(source)
	if err != nil || !sameHLSSourceState(before, after) {
		return fmt.Errorf("image source changed while creating thumbnail")
	}
	return os.Rename(tmpPath, target)
}
