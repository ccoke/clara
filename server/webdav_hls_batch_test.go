package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestWebDAVBatchCountsPausesAndCancelsActiveTransfer(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	started := make(chan string, 2)
	releaseFirst := make(chan struct{})
	stopped := make(chan struct{}, 1)
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case "PROPFIND":
			w.WriteHeader(207)
			if r.URL.Path == "/photos" {
				_, _ = io.WriteString(w, `<multistatus xmlns="DAV:">
				<response><href>/photos/2026/</href><propstat><prop><resourcetype><collection/></resourcetype></prop></propstat></response>
				<response><href>/photos/a.mp4</href><propstat><prop><getcontentlength>10</getcontentlength></prop></propstat></response>
				<response><href>/photos/ready.mp4</href><propstat><prop><getcontentlength>10</getcontentlength></prop></propstat></response>
				</multistatus>`)
			} else if r.URL.Path == "/photos/2026" {
				_, _ = io.WriteString(w, `<multistatus xmlns="DAV:">
				<response><href>/photos/2026/b.mp4</href><propstat><prop><getcontentlength>10</getcontentlength></prop></propstat></response>
				<response><href>/photos/2026/huge.mov</href><propstat><prop><getcontentlength>9000000000</getcontentlength></prop></propstat></response>
				</multistatus>`)
			} else {
				t.Errorf("unexpected directory %s", r.URL.Path)
			}
		case "HEAD":
			w.Header().Set("ETag", `"original"`)
			w.Header().Set("Content-Length", "10")
		case "GET":
			w.Header().Set("Content-Length", "10")
			_, _ = io.WriteString(w, "first")
			w.(http.Flusher).Flush()
			started <- r.URL.Path
			if r.URL.Path == "/photos/2026/b.mp4" {
				select {
				case <-releaseFirst:
					// Truncated original. The task should count the failure and pause.
				case <-r.Context().Done():
				case <-time.After(5 * time.Second):
				}
			} else {
				select {
				case <-r.Context().Done():
					stopped <- struct{}{}
				case <-time.After(5 * time.Second):
				}
			}
		}
	}))
	defer nas.Close()

	a, mux := testApp(t)
	source, _ := addDAVPickerSource(t, a, nas.URL, "/photos", true)
	token := davPickerSession(t, mux)
	route := webDAVHLSAdminRoute + source + "/batch"
	ctx := context.Background()
	config, revision, err := a.davHLSSource(ctx, source)
	if err != nil {
		t.Fatal(err)
	}
	fingerprint, err := probeDAVHLS(ctx, config, "ready.mp4")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.enqueueDAVHLS(ctx, source, "ready.mp4", revision, fingerprint.fingerprint, "", nil); err != nil {
		t.Fatal(err)
	}
	ready, err := a.claimDAVHLSJob()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(ready.output(), 0750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ready.output(), "master.m3u8"), []byte("#EXTM3U\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("UPDATE webdav_hls SET status='ready' WHERE version=?", ready.Version); err != nil {
		t.Fatal(err)
	}
	if code, _ := call(t, mux, "POST", route, "", map[string]string{"action": "scan"}); code != 401 {
		t.Fatalf("unauthorized: %d", code)
	}
	code, result := call(t, mux, "POST", route, token, map[string]string{"action": "scan"})
	if code != 200 {
		t.Fatalf("scan: %d %v", code, result)
	}
	batchID := result["batch"].(map[string]any)["id"].(string)
	read := func() *davHLSBatch {
		t.Helper()
		batch, err := a.davBatchStatus(ctx, source)
		if err != nil || batch == nil {
			t.Fatalf("status: %+v %v", batch, err)
		}
		return batch
	}
	command := func(action string) {
		t.Helper()
		if code, result := call(t, mux, "POST", route, token, map[string]string{"action": action, "batchId": batchID}); code != 200 {
			t.Fatalf("%s: %d %v", action, code, result)
		}
	}
	deadline := time.Now().Add(4 * time.Second)
	for read().Status == "scanning" && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	batch := read()
	if batch.Status != "ready" || batch.Directories != 2 || batch.Videos != 4 || batch.Reused != 1 || batch.Total != 2 || batch.Skipped != 1 {
		t.Fatalf("scan summary: %+v", batch)
	}
	if code, _ := call(t, mux, "POST", route, token, map[string]string{"action": "scan"}); code != 409 {
		t.Fatalf("duplicate scan: %d", code)
	}
	command("start")
	runVideo := func() <-chan error {
		ch := make(chan error, 1)
		go func() { _, err := a.runOneDAVBatchVideo(); ch <- err }()
		return ch
	}
	waitPath := func(path string) {
		t.Helper()
		select {
		case got := <-started:
			if got != path {
				t.Fatalf("current file: %s", got)
			}
		case <-time.After(4 * time.Second):
			t.Fatalf("video never started: %s", path)
		}
	}
	finish := func(done <-chan error) {
		t.Helper()
		select {
		case err := <-done:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(4 * time.Second):
			t.Fatal("worker did not finish")
		}
	}

	done := runVideo()
	waitPath("/photos/2026/b.mp4")
	command("pause")
	if batch = read(); batch.Status != "pausing" || batch.Current.Phase != "downloading" {
		t.Fatalf("pausing: %+v", batch)
	}
	command("resume")
	if batch = read(); batch.Status != "running" || batch.Current == nil || batch.Current.Phase != "downloading" {
		t.Fatalf("resume while pausing: %+v", batch)
	}
	command("pause")
	close(releaseFirst)
	finish(done)
	if batch = read(); batch.Status != "paused" || batch.Failed != 1 || len(batch.Failures) != 1 {
		t.Fatalf("paused: %+v", batch)
	}
	if ran, err := a.runOneDAVBatchVideo(); err != nil || ran {
		t.Fatalf("paused worker: %v %v", ran, err)
	}
	command("resume")
	done = runVideo()
	waitPath("/photos/a.mp4")
	command("cancel")
	finish(done)
	select {
	case <-stopped:
	case <-time.After(4 * time.Second):
		t.Fatal("NAS request stayed alive after cancellation")
	}
	if batch = read(); batch.Status != "cancelled" || batch.Cancelled != 1 || batch.Failed != 1 || batch.Current != nil {
		t.Fatalf("cancelled: %+v", batch)
	}
	if !hasHLSMaster(ready.output()) {
		t.Fatal("cancel removed a completed HLS")
	}
	if work, _ := filepath.Glob(filepath.Join(davHLSRoot(), ".work-*")); len(work) != 0 {
		t.Fatalf("temporary work was retained: %v", work)
	}
}

func TestWebDAVBatchRecoversPausedWorkAndPreservesReadyHLS(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	a, _ := testApp(t)
	source, _ := addDAVPickerSource(t, a, "http://127.0.0.1:1", "/photos", true)
	ctx := context.Background()
	batchID := "full-recovery"
	if updated, err := a.createDAVBatch(ctx, source, batchID); !updated || err != nil {
		t.Fatalf("create batch: %v %v", updated, err)
	}
	if _, err := a.db.Exec("UPDATE webdav_hls_batches SET status='pausing' WHERE id=?", batchID); err != nil {
		t.Fatal(err)
	}
	var readyVersion string
	for name, status := range map[string]string{"ready.mp4": "ready", "interrupted.mp4": "processing"} {
		version := ""
		if err := a.db.QueryRow(`INSERT INTO webdav_hls(source_id,remote_path,source_revision,
			source_fingerprint,version,status,phase,updated_at)
			VALUES(?,?,0,'source',lower(hex(randomblob(16))),?,?,?) RETURNING version`, source, name, status, status, now()).Scan(&version); err != nil {
			t.Fatal(err)
		}
		if _, err := a.db.Exec(`INSERT INTO webdav_hls_batch_items(batch_id,remote_path,status,version)
			VALUES(?,?,'processing',?)`, batchID, name, version); err != nil {
			t.Fatal(err)
		}
		if status == "ready" {
			readyVersion = version
		}
	}
	if err := a.recoverDAVBatches(); err != nil {
		t.Fatal(err)
	}
	batch, err := a.davBatchStatus(ctx, source)
	if err != nil || batch.Status != "paused" || batch.Total != 2 || batch.Succeeded != 1 || batch.Current != nil {
		t.Fatalf("recovered snapshot: %+v %v", batch, err)
	}
	var n int
	if err := a.db.QueryRow("SELECT count(*) FROM webdav_hls WHERE source_id=? AND version=? AND status='ready'", source, readyVersion).Scan(&n); err != nil || n != 1 {
		t.Fatalf("ready version preserved: %d %v", n, err)
	}
	_, revision, err := a.davHLSSource(ctx, source)
	if err != nil {
		t.Fatal(err)
	}
	var edit int64
	if err := a.db.QueryRow("SELECT updated_at FROM webdav_sources WHERE id=?", source).Scan(&edit); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]bool{"interrupted.mp4": false, "new-after-scan.mp4": true} {
		inserted, err := a.enqueueDAVHLS(ctx, source, path, revision, "source", "", &edit)
		if err != nil || inserted != want {
			t.Fatalf("scheduled queue %s: %v %v", path, inserted, err)
		}
	}
}
