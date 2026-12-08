package main

import (
	"context"
	"io"
	"net/http"
	"path"
	"strings"
	"time"
)

const webDAVOriginalRoute = "/api/v1/media-sources/webdav-original/"

var davMediaTypes = map[string]string{
	".jpg": "image/jpeg", ".jpeg": "image/jpeg",
	".png": "image/png", ".webp": "image/webp", ".gif": "image/gif",
	".bmp": "image/bmp", ".tif": "image/tiff", ".tiff": "image/tiff",
	".avif": "image/avif", ".heic": "image/heic", ".heif": "image/heif",
	".mp4": "video/mp4", ".m4v": "video/mp4", ".mov": "video/quicktime",
	".webm": "video/webm", ".mkv": "video/x-matroska", ".avi": "video/x-msvideo",
	".mpeg": "video/mpeg", ".mpg": "video/mpeg", ".3gp": "video/3gpp",
	".mts": "video/mp2t", ".m2ts": "video/mp2t",
}

var davStreamingClient = func() *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ResponseHeaderTimeout = 20 * time.Second
	return &http.Client{
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}()

func (a *app) webDAVOriginal(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, map[string]string{"error": "未登录"})
		return
	}
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}

	sourceID := strings.TrimPrefix(r.URL.Path, webDAVOriginalRoute)
	rel, valid := cleanDAVRelative(r.URL.Query().Get("path"))
	if !valid || rel == "" || sourceID == "" || strings.Contains(sourceID, "/") || !a.canUseDAV(u.ID, sourceID) {
		http.NotFound(w, r)
		return
	}
	mediaType, supported := davMediaTypes[strings.ToLower(path.Ext(rel))]
	if !supported {
		jsonOut(w, http.StatusUnsupportedMediaType, map[string]string{"error": "此文件格式暂不支持预览"})
		return
	}
	in, err := a.davCredentials(sourceID)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 15*time.Minute)
	defer cancel()
	streamDAVMedia(w, r, ctx, in, rel, mediaType)
}

func streamDAVMedia(w http.ResponseWriter, r *http.Request, ctx context.Context, in webDAVInput, rel, mediaType string) {
	rangeValue := r.Header.Get("Range")
	if value := rangeValue; value != "" {
		// The player only needs one byte range at a time. A multipart response
		// would require passing through an upstream-provided MIME boundary.
		start, end, valid := strings.Cut(strings.TrimPrefix(value, "bytes="), "-")
		if !strings.HasPrefix(value, "bytes=") || !valid || (start == "" && end == "") || len(value) > 50 || strings.Trim(start+end, "0123456789") != "" {
			jsonOut(w, http.StatusRequestedRangeNotSatisfiable, nil)
			return
		}
	}
	resp, err := openDAVMedia(ctx, in, r.Method, rel, rangeValue)
	if err != nil {
		jsonOut(w, http.StatusBadGateway, map[string]string{"error": "无法读取 WebDAV 素材"})
		return
	}
	defer resp.Body.Close()

	switch resp.StatusCode {
	case http.StatusOK, http.StatusPartialContent:
		if encoding := resp.Header.Get("Content-Encoding"); encoding != "" && !strings.EqualFold(encoding, "identity") {
			jsonOut(w, http.StatusBadGateway, map[string]string{"error": "WebDAV 返回了不支持的媒体编码"})
			return
		}
		for _, key := range []string{"Accept-Ranges", "Content-Length", "Content-Range"} {
			if value := resp.Header.Get(key); value != "" {
				w.Header().Set(key, value)
			}
		}
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Content-Type", mediaType)
		w.WriteHeader(resp.StatusCode)
		if r.Method != http.MethodHead {
			_, _ = io.Copy(w, resp.Body)
		}
	case http.StatusNotFound, http.StatusGone:
		http.NotFound(w, r)
	case http.StatusRequestedRangeNotSatisfiable:
		if value := resp.Header.Get("Content-Range"); value != "" {
			w.Header().Set("Content-Range", value)
		}
		jsonOut(w, http.StatusRequestedRangeNotSatisfiable, nil)
	default:
		// Keep redirects and upstream credentials within the configured source.
		jsonOut(w, http.StatusBadGateway, map[string]string{"error": "WebDAV 未返回可播放的素材"})
	}
}

func openDAVMedia(ctx context.Context, source webDAVInput, method, rel, byteRange string) (*http.Response, error) {
	endpoint, err := davURL(source, rel)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, method, endpoint, nil)
	if err != nil {
		return nil, err
	}
	req.SetBasicAuth(source.Username, source.Password)
	req.Header.Set("Accept-Encoding", "identity")
	if byteRange != "" {
		req.Header.Set("Range", byteRange)
	}
	return davStreamingClient.Do(req)
}
