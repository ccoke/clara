package main

import (
	"context"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"time"
)

const webDAVVideoPreviewRoute = "/api/v1/media-sources/webdav-video-preview/"

var davVideoPreviewSlots = make(chan struct{}, 2)

func (a *app) webDAVVideoPreview(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		jsonOut(w, 405, nil)
		return
	}
	sourceID := strings.TrimPrefix(r.URL.Path, webDAVVideoPreviewRoute)
	rel, valid := cleanDAVRelative(r.URL.Query().Get("path"))
	if !valid || rel == "" || !a.canUseDAV(u.ID, sourceID) {
		http.NotFound(w, r)
		return
	}
	mediaType := davMediaTypes[strings.ToLower(path.Ext(rel))]
	if !strings.HasPrefix(mediaType, "video/") {
		jsonOut(w, 415, map[string]string{"error": "此格式暂不支持兼容预览"})
		return
	}
	source, err := a.davCredentials(sourceID)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	select {
	case davVideoPreviewSlots <- struct{}{}:
		defer func() { <-davVideoPreviewSlots }()
	default:
		w.Header().Set("Retry-After", "3")
		jsonOut(w, 503, map[string]string{"error": "其他视频正在转换，请稍后重试"})
		return
	}

	dir, err := os.MkdirTemp("", "clara-dav-video-")
	if err != nil {
		jsonOut(w, 500, map[string]string{"error": "无法创建临时预览"})
		return
	}
	defer os.RemoveAll(dir)
	output := filepath.Join(dir, "preview.mp4")

	ctx, cancel := context.WithTimeout(r.Context(), 90*time.Second)
	defer cancel()
	if err := encodeDAVVideoPreview(ctx, source, rel, mediaType, output); err != nil {
		if r.Context().Err() != nil {
			return
		}
		log.Printf("WebDAV compatibility preview %s: %v", sourceID, err)
		jsonOut(w, 502, map[string]string{"error": "无法生成兼容预览"})
		return
	}
	video, err := os.Open(output)
	if err != nil {
		jsonOut(w, 502, map[string]string{"error": "无法读取兼容预览"})
		return
	}
	defer video.Close()
	w.Header().Set("Content-Type", "video/mp4")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	http.ServeContent(w, r, "preview.mp4", time.Time{}, video)
}

func encodeDAVVideoPreview(ctx context.Context, source webDAVInput, rel, mediaType, output string) error {
	// The local relay keeps NAS credentials out of ffmpeg and allows seeking
	// through the same single-file byte-range transport as original playback.
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	tokenPath := "/" + id("preview")
	relay := &http.Server{
		ReadHeaderTimeout: 5 * time.Second,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != tokenPath || (r.Method != http.MethodGet && r.Method != http.MethodHead) {
				http.NotFound(w, r)
				return
			}
			streamDAVMedia(w, r, r.Context(), source, rel, mediaType)
		}),
	}
	go func() { _ = relay.Serve(listener) }()
	defer relay.Close()

	return exec.CommandContext(ctx, "ffmpeg",
		"-nostdin", "-hide_banner", "-loglevel", "error",
		"-protocol_whitelist", "http,tcp",
		"-format_whitelist", "mov,matroska,webm,avi,mpeg,mpegts",
		"-i", "http://"+listener.Addr().String()+tokenPath,
		"-t", "30", "-map", "0:v:0", "-map", "0:a:0?",
		"-vf", "scale=w='min(854,iw)':h='min(854,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2,format=yuv420p",
		"-threads", "2", "-c:v", "libx264", "-preset", "veryfast",
		"-maxrate", "1800k", "-bufsize", "3600k",
		"-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart", output,
	).Run()
}
