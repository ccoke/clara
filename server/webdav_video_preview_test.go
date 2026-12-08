package main

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestDAVImportStreamsAndRemovesIncompleteFile(t *testing.T) {
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/media/too-large.mp4":
			w.Header().Set("Content-Length", "8589934593")
			w.WriteHeader(http.StatusOK)
		case "/media/chunked.mp4":
			w.(http.Flusher).Flush()
			_, _ = w.Write([]byte("0123456789"))
		case "/media/truncated.mp4":
			w.Header().Set("Content-Length", "10")
			_, _ = w.Write([]byte("short"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer nas.Close()
	source := webDAVInput{BaseURL: nas.URL, RootPath: "/media"}
	target := filepath.Join(t.TempDir(), "asset")
	for _, input := range []struct {
		name  string
		limit int64
		err   error
	}{
		{"too-large.mp4", davImportMaxBytes, errDAVImportTooLarge},
		{"chunked.mp4", 5, errDAVImportTooLarge},
		{"truncated.mp4", 12, nil},
		{"missing.mp4", 12, os.ErrNotExist},
	} {
		_, err := downloadDAVImport(context.Background(), source, input.name, target, input.limit)
		if err == nil || (input.err != nil && !errors.Is(err, input.err)) {
			t.Fatalf("%s: got %v", input.name, err)
		}
		if _, err := os.Stat(target); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("%s left a partial file: %v", input.name, err)
		}
	}
	if n, err := downloadDAVImport(context.Background(), source, "chunked.mp4", target, 10); err != nil || n != 10 {
		t.Fatalf("valid chunked download: size=%d error=%v", n, err)
	}
	if body, err := os.ReadFile(target); err != nil || string(body) != "0123456789" {
		t.Fatalf("saved bytes: %q, %v", body, err)
	}
}

func TestDAVCompatibilityPreviewTranscodesAuthenticatedHEVC(t *testing.T) {
	for _, tool := range []string{"ffmpeg", "ffprobe"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skip(tool + " unavailable")
		}
	}
	dir := t.TempDir()
	input := filepath.Join(dir, "hevc.mp4")
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	log, err := exec.CommandContext(ctx, "ffmpeg", "-v", "error", "-f", "lavfi",
		"-i", "color=blue:s=160x90:r=10", "-t", "1", "-vf", "format=yuv420p10le",
		"-filter_threads", "1", "-c:v", "libx265", "-x265-params", "pools=none:frame-threads=1", input).CombinedOutput()
	if err != nil {
		if strings.Contains(string(log), "Unknown encoder") {
			t.Skip("libx265 unavailable")
		}
		t.Fatalf("generate HEVC sample: %v: %s", err, log)
	}
	data, err := os.ReadFile(input)
	if err != nil {
		t.Fatal(err)
	}
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		user, password, ok := r.BasicAuth()
		if !ok || user != "nas-user" || password != "nas-password" || r.URL.Path != "/photos/clip.mp4" {
			t.Error("unexpected WebDAV request")
			http.Error(w, "", 400)
			return
		}
		http.ServeContent(w, r, "clip.mp4", time.Time{}, bytes.NewReader(data))
	}))
	defer nas.Close()

	a, mux := testApp(t)
	sourceID, _ := addDAVPickerSource(t, a, nas.URL, "/photos", false)
	token := davPickerSession(t, mux)
	route := webDAVVideoPreviewRoute + sourceID + "?path=" + url.QueryEscape("clip.mp4")
	unauthenticated := httptest.NewRecorder()
	mux.ServeHTTP(unauthenticated, httptest.NewRequest("GET", route, nil))
	if unauthenticated.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated status: %d", unauthenticated.Code)
	}
	request := httptest.NewRequest("GET", route, nil)
	request.Header.Set("Authorization", "Bearer "+token)
	response := httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	if response.Code != 200 || response.Header().Get("Content-Type") != "video/mp4" {
		t.Fatalf("compatible preview: %d %s", response.Code, response.Body)
	}
	output := filepath.Join(dir, "h264.mp4")
	if err := os.WriteFile(output, response.Body.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	codecs, err := exec.Command("ffprobe", "-v", "error", "-select_streams", "v:0",
		"-show_entries", "stream=codec_name,pix_fmt", "-of", "csv=p=0", output).Output()
	if err != nil || strings.TrimSpace(string(codecs)) != "h264,yuv420p" {
		t.Fatalf("compatible preview format: %s, %v", codecs, err)
	}
}
