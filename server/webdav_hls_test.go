package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestWebDAVHLSQueuesReportsAndServesVersionedSegments(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	t.Setenv("CLARA_HLS_ENCODER", "")
	for _, tool := range []string{"ffmpeg", "ffprobe"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skip(tool + " unavailable")
		}
	}
	sourceFile := filepath.Join(t.TempDir(), "source.mp4")
	output, err := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:s=640x480:r=10",
		"-t", "1", "-vf", "format=yuv420p10le", "-filter_threads", "1", "-c:v", "libx265",
		"-x265-params", "pools=none:frame-threads=1", sourceFile).CombinedOutput()
	if err != nil {
		if strings.Contains(string(output), "Unknown encoder") {
			t.Skip("libx265 unavailable")
		}
		t.Fatalf("create HEVC sample: %s, %v", output, err)
	}
	video, err := os.ReadFile(sourceFile)
	if err != nil {
		t.Fatal(err)
	}
	const remotePath = "2024/含 空格%+.mp4"
	var etag atomic.Int32
	etag.Store(1)
	var downloads atomic.Int32
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		username, password, authenticated := r.BasicAuth()
		if !authenticated || username != "nas-user" || password != "nas-password" || r.URL.Path != "/photos/"+remotePath {
			t.Error("unexpected remote request")
			http.NotFound(w, r)
			return
		}
		if r.Method == http.MethodGet {
			downloads.Add(1)
		}
		w.Header().Set("ETag", fmt.Sprintf("\"v%d\"", etag.Load()))
		http.ServeContent(w, r, remotePath, time.Time{}, bytes.NewReader(video))
	}))
	defer nas.Close()

	a, mux := testApp(t)
	source, _ := addDAVPickerSource(t, a, nas.URL, "/photos", false)
	token := davPickerSession(t, mux)
	route := webDAVHLSRoute + source + "?path=" + url.QueryEscape(remotePath)
	call := func(method, route, session, payload string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, route, strings.NewReader(payload))
		if session != "" {
			req.Header.Set("Authorization", "Bearer "+session)
		}
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, req)
		return w
	}
	status := func(method string, wantCode int) davHLSRecord {
		t.Helper()
		w := call(method, route, token, "")
		var got davHLSRecord
		if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil || w.Code != wantCode {
			t.Fatalf("%s status=%d body=%s err=%v", method, w.Code, w.Body, err)
		}
		return got
	}

	if got := status("GET", 200); got.Status != "original" || downloads.Load() != 0 {
		t.Fatalf("untouched original = %+v", got)
	}
	queued := status("POST", 202)
	if queued.Status != "queued" || queued.Phase != "queued" || queued.Version == "" {
		t.Fatalf("queued = %+v", queued)
	}
	if repeated := status("POST", 200); repeated.Version != queued.Version || repeated.Status != "queued" {
		t.Fatalf("duplicate request = %+v", repeated)
	}
	claimed, err := a.claimDAVHLSJob()
	if err != nil || claimed.Status != "processing" || claimed.Phase != "downloading" || claimed.Version != queued.Version {
		t.Fatalf("claim = %+v err=%v", claimed, err)
	}
	progress := .25
	a.setDAVHLSProgress(claimed, "transcoding", &progress, 3)
	admin := call("GET", webDAVHLSAdminRoute+source, token, "")
	var items struct {
		Items []davHLSRecord `json:"items"`
	}
	if err := json.Unmarshal(admin.Body.Bytes(), &items); err != nil || admin.Code != 200 || len(items.Items) != 1 ||
		items.Items[0].Progress == nil || *items.Items[0].Progress != progress ||
		items.Items[0].Phase != "transcoding" || items.Items[0].SegmentCount != 3 {
		t.Fatalf("admin %d = %s, err=%v", admin.Code, admin.Body, err)
	}
	if err := a.recoverDAVHLSJobs(); err != nil {
		t.Fatal(err)
	}
	if recovered := status("GET", 200); recovered.Status != "queued" || recovered.Progress != nil || recovered.SegmentCount != 0 {
		t.Fatalf("recover = %+v", recovered)
	}
	claimed, err = a.claimDAVHLSJob()
	if err != nil {
		t.Fatal(err)
	}
	a.processDAVHLS(claimed)
	ready := status("GET", 200)
	if ready.Status != "ready" || ready.Progress == nil || *ready.Progress != 1 || ready.SegmentCount != 2 ||
		ready.PlaylistURL == "" || downloads.Load() != 1 {
		t.Fatalf("ready = %+v downloads=%d", ready, downloads.Load())
	}
	if auth := call("GET", ready.PlaylistURL, "", ""); auth.Code != 401 {
		t.Fatalf("unauthenticated master: %d", auth.Code)
	}
	master := call("GET", ready.PlaylistURL, token, "")
	if master.Code != 200 || !strings.Contains(master.Body.String(), "v0/media.m3u8") ||
		!strings.Contains(master.Body.String(), "v1/media.m3u8") {
		t.Fatalf("master %d = %s", master.Code, master.Body)
	}
	first := strings.TrimSuffix(ready.PlaylistURL, "master.m3u8") + "v0/"
	media := call("GET", first+"media.m3u8", token, "")
	if media.Code != 200 || !strings.Contains(media.Body.String(), "#EXT-X-ENDLIST") {
		t.Fatalf("media %d = %s", media.Code, media.Body)
	}
	seg := call("GET", first+"segment-00000.m4s", token, "")
	if seg.Code != 200 || seg.Body.Len() == 0 || seg.Header().Get("Content-Type") != "video/iso.segment" {
		t.Fatalf("segment %d bytes=%d", seg.Code, seg.Body.Len())
	}
	if unknown := call("GET", first+"unsupported.mp4", token, ""); unknown.Code != 404 {
		t.Fatalf("unsupported asset %d", unknown.Code)
	}

	batchBody, _ := json.Marshal(map[string][]string{"paths": {remotePath, "elsewhere.mp4"}})
	batch := call("POST", webDAVHLSRoute+source+"/status", token, string(batchBody))
	if err := json.Unmarshal(batch.Body.Bytes(), &items); err != nil || batch.Code != 200 || len(items.Items) != 2 ||
		items.Items[0].Status != "ready" || items.Items[1].Status != "original" {
		t.Fatalf("batch %d = %s, err=%v", batch.Code, batch.Body, err)
	}

	etag.Store(2)
	if got := status("GET", 200); got.Status != "original" {
		t.Fatalf("changed origin = %+v", got)
	}
	if stale := call("GET", ready.PlaylistURL, token, ""); stale.Code != 404 {
		t.Fatalf("stale rendition: %d", stale.Code)
	}
	firstRetry := status("POST", 202)
	if firstRetry.Version == ready.Version || firstRetry.Status != "queued" {
		t.Fatalf("new version = %+v", firstRetry)
	}
	if _, err := a.db.Exec("UPDATE webdav_sources SET preview_enabled=1,updated_at=updated_at+1 WHERE id=?", source); err != nil {
		t.Fatal(err)
	}
	if unchanged := status("POST", 200); unchanged.Version != firstRetry.Version {
		t.Fatalf("thumbnail setting affected HLS = %+v", unchanged)
	}
	newCipher, err := a.seal("nas-password")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("UPDATE webdav_sources SET password_cipher=?,updated_at=updated_at+1 WHERE id=?", newCipher, source); err != nil {
		t.Fatal(err)
	}
	if afterRev := status("POST", 202); afterRev.Status != "queued" || afterRev.Version == firstRetry.Version {
		t.Fatalf("source update = %+v", afterRev)
	}
}

func TestWebDAVHLSWithoutHEADUsesBoundedVersionProbe(t *testing.T) {
	data := []byte("0123456789")
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodHead {
			w.WriteHeader(405)
			return
		}
		if r.Header.Get("Range") != "bytes=0-65535" {
			t.Error("probe should use a bounded range")
		}
		http.ServeContent(w, r, "sample.mp4", time.Time{}, bytes.NewReader(data))
	}))
	defer nas.Close()
	in := webDAVInput{BaseURL: nas.URL, RootPath: "/"}
	one, err := probeDAVHLS(context.Background(), in, "sample.mp4")
	if err != nil || one.size != int64(len(data)) {
		t.Fatalf("first check = %+v, err=%v", one, err)
	}
}
