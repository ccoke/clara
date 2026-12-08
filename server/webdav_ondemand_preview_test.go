package main

import (
	"bytes"
	"image"
	"image/jpeg"
	"image/png"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os/exec"
	"strconv"
	"sync/atomic"
	"testing"
	"time"
)

func TestWebDAVOnDemandPreviewUsesEnabledCacheAndBoundsOriginal(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("ffmpeg is installed in the server image, not this test runner")
	}
	var original bytes.Buffer
	if err := png.Encode(&original, image.NewRGBA(image.Rect(0, 0, 48, 32))); err != nil {
		t.Fatal(err)
	}
	var requests atomic.Int32
	lastModified := time.Date(2026, 12, 1, 1, 0, 0, 0, time.UTC)
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		user, password, _ := r.BasicAuth()
		if r.Method != http.MethodGet || user != "nas-user" || password != "nas-password" {
			t.Error("thumbnail used unexpected NAS request")
			http.NotFound(w, r)
			return
		}
		switch r.URL.Path {
		case "/photos/one.png":
			w.Header().Set("Last-Modified", lastModified.Format(http.TimeFormat))
			_, _ = w.Write(original.Bytes())
		case "/photos/large.mp4":
			w.Header().Set("Content-Length", strconv.Itoa(maxDAVPreviewOnDemandBytes+1))
			w.WriteHeader(http.StatusOK)
		default:
			t.Errorf("unexpected request for %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}))
	defer nas.Close()
	t.Setenv("CLARA_DATA", t.TempDir())
	a, mux := testApp(t)
	enabled, _ := addDAVPickerSource(t, a, nas.URL, "/photos", true)
	disabled, _ := addDAVPickerSource(t, a, nas.URL, "/photos", false)
	token := davPickerSession(t, mux)

	request := func(source, path, auth string, generate bool) *httptest.ResponseRecorder {
		query := url.Values{"path": {path}}
		if generate {
			query.Set("generate", "1")
		}
		req := httptest.NewRequest(http.MethodGet, "/api/v1/media-sources/webdav-preview/"+source+"?"+query.Encode(), nil)
		if auth != "" {
			req.Header.Set("Authorization", "Bearer "+auth)
		}
		result := httptest.NewRecorder()
		mux.ServeHTTP(result, req)
		return result
	}
	for _, tc := range []struct {
		source, path, auth string
		generate           bool
		status             int
	}{
		{enabled, "one.png", "", true, http.StatusUnauthorized},
		{enabled, "%2e%2e/one.png", token, true, http.StatusNotFound},
		{enabled, "one.png", token, false, http.StatusNotFound},
		{disabled, "one.png", token, true, http.StatusNotFound},
		{enabled, "script.html", token, true, http.StatusUnsupportedMediaType},
	} {
		if got := request(tc.source, tc.path, tc.auth, tc.generate).Code; got != tc.status {
			t.Fatalf("response %d, want %d", got, tc.status)
		}
	}
	if got := requests.Load(); got != 0 {
		t.Fatalf("rejected requests reached NAS %d times", got)
	}
	if result := request(enabled, "large.mp4", token, true); result.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversize response %d", result.Code)
	}
	first := request(enabled, "one.png", token, true)
	if first.Code != http.StatusOK || first.Header().Get("Content-Type") != "image/jpeg" {
		t.Fatalf("thumbnail response %d %v", first.Code, first.Header())
	}
	config, err := jpeg.DecodeConfig(bytes.NewReader(first.Body.Bytes()))
	if err != nil || config.Width > 640 || config.Height > 640 {
		t.Fatalf("bad JPEG thumbnail %#v: %v", config, err)
	}
	second := request(enabled, "one.png", token, false)
	if second.Code != http.StatusOK || !bytes.Equal(first.Body.Bytes(), second.Body.Bytes()) || requests.Load() != 2 {
		t.Fatalf("cache read response %d NAS requests=%d", second.Code, requests.Load())
	}
	var size int
	var modified string
	if err := a.db.QueryRow("SELECT remote_size,remote_modified FROM webdav_previews WHERE source_id=? AND remote_path='one.png'", enabled).Scan(&size, &modified); err != nil || size != original.Len() || modified != lastModified.Format(http.TimeFormat) {
		t.Fatalf("preview metadata %d %q %v", size, modified, err)
	}
}

func TestWebDAVOnDemandPreviewExcessRequestsDoNotQueue(t *testing.T) {
	started := make(chan struct{}, 3)
	finish := make(chan struct{})
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		started <- struct{}{}
		select {
		case <-finish:
		case <-r.Context().Done():
		}
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer nas.Close()

	t.Setenv("CLARA_DATA", t.TempDir())
	a, mux := testApp(t)
	source, _ := addDAVPickerSource(t, a, nas.URL, "/photos", true)
	token := davPickerSession(t, mux)
	request := func(path string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodGet, "/api/v1/media-sources/webdav-preview/"+source+"?generate=1&path="+path, nil)
		req.Header.Set("Authorization", "Bearer "+token)
		response := httptest.NewRecorder()
		mux.ServeHTTP(response, req)
		return response
	}
	finished := make(chan int, 2)
	defer func() {
		close(finish)
		for i := 0; i < 2; i++ {
			<-finished
		}
	}()
	for _, path := range []string{"first.jpg", "second.jpg"} {
		go func() { finished <- request(path).Code }()
	}
	for i := 0; i < 2; i++ {
		select {
		case <-started:
		case <-time.After(3 * time.Second):
			t.Fatal("generator never reached NAS")
		}
	}
	result := request("third.jpg")
	if result.Code != http.StatusTooManyRequests || result.Header().Get("Retry-After") != "1" {
		t.Fatalf("busy status=%d headers=%v", result.Code, result.Header())
	}
}
