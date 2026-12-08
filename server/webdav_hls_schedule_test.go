package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

func TestWebDAVAdminScanSchedule(t *testing.T) {
	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	owner := login["token"].(string)
	path := "/api/v1/admin/integrations/webdav"
	input := map[string]any{
		"name": "NAS", "baseUrl": "https://nas.example", "rootPath": "/photos",
		"username": "clara", "password": "nas-password", "previewEnabled": true, "scanHours": 6,
	}
	code, created := call(t, mux, "POST", path, owner, input)
	if code != http.StatusCreated || created["nextScanAt"] != float64(0) {
		t.Fatalf("new source: status=%d nextScanAt=%v", code, created["nextScanAt"])
	}
	sourceID := created["id"].(string)
	lastScan := time.Date(2026, 12, 5, 0, 0, 0, 0, time.UTC)
	if _, err := a.db.Exec("INSERT INTO webdav_preview_state(source_id,last_scan,status) VALUES(?,?,'error')", sourceID, lastScan.UnixMilli()); err != nil {
		t.Fatal(err)
	}
	checkList := func(want any) {
		t.Helper()
		code, settings := call(t, mux, "GET", "/api/v1/admin/integrations", owner, nil)
		if code != http.StatusOK {
			t.Fatalf("read settings: status=%d", code)
		}
		source := settings["webdav"].([]any)[0].(map[string]any)
		if got := source["nextScanAt"]; got != want {
			t.Fatalf("list nextScanAt=%v, want %v", got, want)
		}
	}
	checkList(float64(lastScan.Add(6 * time.Hour).UnixMilli()))

	delete(input, "password")
	checkUpdate := func(want any) {
		t.Helper()
		code, updated := call(t, mux, "PUT", path+"/"+sourceID, owner, input)
		if code != http.StatusOK || updated["nextScanAt"] != want {
			t.Fatalf("update: status=%d nextScanAt=%v, want %v", code, updated["nextScanAt"], want)
		}
		checkList(want)
	}
	input["enabled"] = false
	checkUpdate(nil)
	input["enabled"] = true
	input["scanHours"] = 24
	checkUpdate(float64(lastScan.Add(24 * time.Hour).UnixMilli()))
	input["previewEnabled"] = false
	checkUpdate(nil)
}

func TestWebDAVScheduledPreviewQueuesMissingAndChangedHLS(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	var changed atomic.Bool
	var probes atomic.Int32
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == "PROPFIND":
			w.WriteHeader(207)
			_, _ = fmt.Fprint(w, `<multistatus xmlns="DAV:">
				<response><href>/photos/clip.mp4</href><propstat><prop><getcontentlength>300000000</getcontentlength></prop></propstat></response>
				<response><href>/photos/too-large.mp4</href><propstat><prop><getcontentlength>9000000000</getcontentlength></prop></propstat></response>
			</multistatus>`)
		case r.Method == "HEAD" && r.URL.Path == "/photos/clip.mp4":
			probes.Add(1)
			w.Header().Set("Content-Length", "300000000")
			if changed.Load() {
				w.Header().Set("ETag", `"new"`)
			} else {
				w.Header().Set("ETag", `"original"`)
			}
		default:
			t.Errorf("unexpected scan request %s %s", r.Method, r.URL.Path)
			http.NotFound(w, r)
		}
	}))
	defer nas.Close()
	a, _ := testApp(t)
	source, _ := addDAVPickerSource(t, a, nas.URL, "/photos", true)
	changeLastScan := func(hours int) {
		t.Helper()
		_, err := a.db.Exec(`INSERT INTO webdav_preview_state(source_id,last_scan,status,message)
		VALUES(?,?,'ok','') ON CONFLICT(source_id) DO UPDATE SET last_scan=excluded.last_scan`,
			source, time.Now().Add(-time.Duration(hours)*time.Hour).UnixMilli())
		if err != nil {
			t.Fatal(err)
		}
	}
	read := func() (string, string) {
		t.Helper()
		var status, version string
		if err := a.db.QueryRow("SELECT status,version FROM webdav_hls WHERE source_id=? AND remote_path='clip.mp4'", source).Scan(&status, &version); err != nil {
			t.Fatal(err)
		}
		return status, version
	}

	changeLastScan(3)
	a.scanDueWebDAVPreviews()
	if probes.Load() != 0 {
		t.Fatal("source scanned before the configured interval")
	}
	changeLastScan(7)
	a.scanDueWebDAVPreviews()
	status, original := read()
	if status != "queued" || probes.Load() != 1 {
		t.Fatalf("first scan: status=%s probes=%d", status, probes.Load())
	}
	changeLastScan(7)
	a.scanDueWebDAVPreviews()
	if status, version := read(); status != "queued" || version != original || probes.Load() != 1 {
		t.Fatalf("queued job was checked or replaced: %s %s probes=%d", status, version, probes.Load())
	}
	dir := filepath.Join(davHLSRoot(), original)
	if err := os.MkdirAll(dir, 0750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "master.m3u8"), []byte("#EXTM3U\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("UPDATE webdav_hls SET status='ready',phase='ready' WHERE version=?", original); err != nil {
		t.Fatal(err)
	}
	changeLastScan(7)
	a.scanDueWebDAVPreviews()
	if status, version := read(); status != "ready" || version != original {
		t.Fatalf("unchanged rendition was replaced: %s %s", status, version)
	}
	changed.Store(true)
	changeLastScan(7)
	a.scanDueWebDAVPreviews()
	if status, version := read(); status != "queued" || version == original {
		t.Fatalf("changed rendition not replaced: %s %s", status, version)
	}
	if _, err := a.db.Exec("UPDATE webdav_sources SET preview_enabled=0 WHERE id=?", source); err != nil {
		t.Fatal(err)
	}
	changeLastScan(7)
	a.scanDueWebDAVPreviews()
	if probes.Load() != 3 {
		t.Fatalf("unexpected scan probes: %d", probes.Load())
	}
	var count int
	if err := a.db.QueryRow("SELECT count(*) FROM webdav_hls WHERE source_id=?", source).Scan(&count); err != nil || count != 1 {
		t.Fatalf("oversized source must not get a job: %d, %v", count, err)
	}
}
