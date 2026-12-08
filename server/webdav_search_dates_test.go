package main

import (
	"context"
	"fmt"
	"net/http"
	"testing"
	"time"
)

func TestWebDAVSearchByDayAndName(t *testing.T) {
	a, mux := testApp(t)
	sourceID, revision := addDAVPickerSource(t, a, "http://example.test", "/photos", false)
	token := davPickerSession(t, mux)
	entries := make(map[string]davEntry)
	add := func(name, modified string, directory bool) {
		rel := "2026/2026-11/" + name
		entries[rel] = davEntry{Name: name, Path: rel, Modified: modified, Directory: directory}
	}
	add("IMG_20261130_072435.jpg", "Tue, 01 Dec 2026 00:05:00 GMT", false)
	add("TG-2026-11-30-0921.mp4", "", false)
	add("VID_20261129_100900.mp4", "Mon, 30 Nov 2026 00:00:00 GMT", false)
	add("DSC_3932.JPG", "Sun, 29 Nov 2026 16:00:00 GMT", false)
	add("comment_boundary.jpg", "Mon, 30 Nov 2026 16:00:00 GMT", false)
	add("IMG_20261130", "", true)
	epochName := fmt.Sprintf("%d-196.mp4", time.Date(2026, 11, 29, 16, 45, 0, 0, time.UTC).UnixMilli())
	add(epochName, "Tue, 01 Dec 2026 00:05:00 GMT", false)
	if err := a.publishDAVIndex(context.Background(), sourceID, revision, entries); err != nil {
		t.Fatal(err)
	}

	path := "/api/v1/media-sources/webdav/" + sourceID + "/search?"
	search := func(query string, wantNext bool, names ...string) {
		t.Helper()
		status, result := call(t, mux, "GET", path+query, token, nil)
		if status != http.StatusOK || result["indexing"] != false {
			t.Fatalf("search %q status=%d result=%v", query, status, result)
		}
		items := result["items"].([]any)
		if len(items) != len(names) {
			t.Fatalf("search %q items=%v, want %v", query, items, names)
		}
		for i, name := range names {
			if item := items[i].(map[string]any); item["name"] != name || item["directory"] != false {
				t.Fatalf("search %q item[%d]=%v, want file %q", query, i, item, name)
			}
		}
		if next := result["nextOffset"]; (wantNext && next != float64(2)) || (!wantNext && next != nil) {
			t.Fatalf("search %q nextOffset=%v", query, next)
		}
	}
	search("date=2026-11-30&tzOffset=480&limit=2", true, epochName, "DSC_3932.JPG")
	search("date=2026-11-30&tzOffset=480&limit=2&offset=2", false, "IMG_20261130_072435.jpg", "TG-2026-11-30-0921.mp4")
	search("date=2026-11-30&tzOffset=480&q=dsc", false, "DSC_3932.JPG")
	search("date=2026-11-30", false, "IMG_20261130_072435.jpg", "TG-2026-11-30-0921.mp4", "comment_boundary.jpg")
	search("date=2026-11-29&tzOffset=-120&q=3932", false, "DSC_3932.JPG")
	search("date=2026-12-01&tzOffset=480&q=IMG_", false)
	for _, query := range []string{"", "date=2026-02-30", "date=2026-1-01", "date=2026-11-30&tzOffset=841", "date=2026-11-30&tzOffset=bad"} {
		if status, result := call(t, mux, "GET", path+query, token, nil); status != http.StatusBadRequest {
			t.Fatalf("invalid search %q status=%d result=%v", query, status, result)
		}
	}
}

func TestWebDAVDateSearchBackfillsPriorIndex(t *testing.T) {
	a, _ := testApp(t)
	sourceID, revision := addDAVPickerSource(t, a, "http://example.test", "/photos", false)
	_, err := a.db.Exec(`
DROP INDEX webdav_search_entries_filename_day;
DROP INDEX webdav_search_entries_media_timestamp;
ALTER TABLE webdav_search_entries DROP COLUMN filename_day;
ALTER TABLE webdav_search_entries DROP COLUMN media_timestamp;
DELETE FROM schema_migrations WHERE version=24;
`)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec(`INSERT INTO webdav_search_entries(source_id,path,search_path,name,directory,size,modified,content_type)
VALUES(?, 'photo.JPG', 'photo.jpg', 'photo.JPG', 0, 500, 'Sun, 29 Nov 2026 16:00:00 GMT', 'image/jpeg')`, sourceID); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec(`INSERT INTO webdav_search_state(source_id,source_revision,last_attempt,last_success) VALUES(?,?,1,1)`, sourceID, revision); err != nil {
		t.Fatal(err)
	}
	if err := a.migrate(); err != nil {
		t.Fatal(err)
	}
	if err := a.migrate(); err != nil {
		t.Fatal(err)
	}
	day, _ := parseDAVSearchDay("2026-11-30", "480")
	result, err := a.searchDAVIndex(context.Background(), sourceID, "", day, 0, 60)
	if err != nil || result.Indexing || len(result.Items) != 1 || result.Items[0].Name != "photo.JPG" {
		t.Fatalf("backfilled result=%+v error=%v", result, err)
	}
}
