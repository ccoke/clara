package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestDAVImportReportsTransferBeforeCompletion(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	received := make(chan struct{})
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/photos/clip.mp4" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Length", "10")
		_, _ = w.Write([]byte("12345"))
		w.(http.Flusher).Flush()
		select {
		case <-received:
			_, _ = w.Write([]byte("67890"))
		case <-r.Context().Done():
		}
	}))
	defer nas.Close()

	a, mux := testApp(t)
	source, _ := addDAVPickerSource(t, a, nas.URL, "/photos", false)
	token := davPickerSession(t, mux)
	_, timeline := call(t, mux, "POST", "/api/v1/timelines", token, map[string]string{"Name": "Home"})
	server := httptest.NewServer(mux)
	defer server.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	send := func(path string) *http.Response {
		t.Helper()
		body, _ := json.Marshal(map[string]any{"timelineId": timeline["id"], "paths": []string{path}})
		req, _ := http.NewRequestWithContext(ctx, "POST", server.URL+"/api/v1/media-sources/webdav/"+source+"/import", bytes.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Accept", "application/x-ndjson, application/json")
		resp, err := server.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}
	resp := send("clip.mp4")
	defer resp.Body.Close()
	if resp.StatusCode != 200 || resp.Header.Get("Content-Type") != "application/x-ndjson" {
		t.Fatalf("stream status=%d headers=%v", resp.StatusCode, resp.Header)
	}
	decoder := json.NewDecoder(resp.Body)
	read := func(d *json.Decoder) map[string]any {
		t.Helper()
		var event map[string]any
		if err := d.Decode(&event); err != nil {
			t.Fatal(err)
		}
		return event
	}
	if event := read(decoder); event["phase"] != "waiting" {
		t.Fatalf("first event=%v", event)
	}
	if event := read(decoder); event["phase"] != "transferring" || event["totalBytes"] != float64(10) {
		t.Fatalf("transfer event=%v", event)
	}
	close(received)
	if event := read(decoder); event["receivedBytes"] != float64(10) || event["bytesPerSecond"].(float64) <= 0 {
		t.Fatalf("measured transfer=%v", event)
	}
	if event := read(decoder); event["phase"] != "saving" {
		t.Fatalf("saving event=%v", event)
	}
	event := read(decoder)
	if event["phase"] != "finished" || event["status"] != float64(201) || len(event["items"].([]any)) != 1 {
		t.Fatalf("completion=%v", event)
	}
	bad := send("missing.mp4")
	defer bad.Body.Close()
	decoder = json.NewDecoder(bad.Body)
	_ = read(decoder)
	event = read(decoder)
	if event["phase"] != "finished" || event["status"] != float64(404) || event["error"] != "来源文件已移动或删除" {
		t.Fatalf("failure=%v", event)
	}
}
