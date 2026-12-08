package main

import (
	"database/sql"
	"fmt"
	"net/http"
	"path/filepath"
	"testing"
)

func TestAIAlbumMediaFiltersCatalogDateAndPagesSelectableAssets(t *testing.T) {
	a, mux := testApp(t)
	token := davPickerSession(t, mux)
	sourceID, _ := addDAVPickerSource(t, a, "http://example.test", "/photos", false)
	_, tl := call(t, mux, "POST", "/api/v1/timelines", token, map[string]string{
		"Name": "Family", "StartDate": "2026-01-01",
	})
	timelineID := tl["id"].(string)
	photoDB := filepath.Join(t.TempDir(), "photo.db")
	db, err := sql.Open("sqlite", photoDB)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	_, err = db.Exec(`
CREATE TABLE user(id INTEGER,nas_uid TEXT);
INSERT INTO user VALUES (1,'uid-1');
CREATE TABLE person(id INTEGER,user_id INTEGER,name TEXT,status INTEGER);
INSERT INTO person VALUES (7,1,'Family',0);
CREATE TABLE face(id INTEGER,person_id INTEGER,user_id INTEGER,user_photo_id INTEGER);
INSERT INTO face VALUES (1,7,1,11),(2,7,1,12),(3,7,1,12),(4,7,1,13),(5,7,1,14),(6,7,1,15);
CREATE TABLE user_photo(id INTEGER,photo_id INTEGER,user_id INTEGER,date_time TEXT,year INTEGER,month INTEGER,day INTEGER);
INSERT INTO user_photo VALUES
  (11,21,1,'2026:01:01 18:00:00',2026,1,2),
  (12,22,1,'2026:01:02 11:00:00',2026,1,2),
  (13,23,1,'2026:01:02 18:00:00',2026,1,3),
  (14,24,1,'2026:01:02 12:00:00',NULL,NULL,NULL),
  (15,25,1,'2026:01:02 13:00:00',2026,1,2);
CREATE TABLE photo(id INTEGER,file_path TEXT,file_name TEXT,file_type TEXT);
INSERT INTO photo VALUES
  (21,'/mnt/fn/video.mp4','video.mp4','mp4'),
  (22,'/mnt/fn/photo.jpg','photo.jpg','jpeg'),
  (23,'/mnt/fn/tomorrow.mp4','tomorrow.mp4','mp4'),
  (24,'/mnt/fn/fallback.jpg','fallback.jpg','jpeg'),
  (25,'/mnt/other/outside.jpg','outside.jpg','jpeg');
WITH RECURSIVE nums(i) AS (SELECT 1000 UNION ALL SELECT i+1 FROM nums WHERE i<1520)
INSERT INTO photo SELECT i,'/mnt/fn/'||i||'.jpg',i||'.jpg','jpeg' FROM nums;
INSERT INTO user_photo SELECT id,id,1,'2026:02:01 00:00:00',2026,2,1 FROM photo WHERE id>=1000;
INSERT INTO face SELECT id,7,1,id FROM user_photo WHERE id>=1000;
`)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec(`INSERT INTO integration_configs(kind,enabled,config_json,updated_at)
		VALUES('ai-album',1,json_object('databasePath',?,'nasUid','uid-1','mediaRoot','/mnt/fn','webdavSourceId',?),?)`,
		photoDB, sourceID, now()); err != nil {
		t.Fatal(err)
	}
	if status, _ := call(t, mux, "PUT", "/api/v1/timelines/"+timelineID+"/ai-people", token, map[string]any{"personIds": []int{7}}); status != http.StatusOK {
		t.Fatalf("bind person returned %d", status)
	}
	route := "/api/v1/media-sources/ai-album/media?timelineId=" + timelineID + "&personId=7&date=2026-01-02"
	page := func(query string, want ...string) map[string]any {
		t.Helper()
		status, data := call(t, mux, "GET", route+query, token, nil)
		if status != http.StatusOK {
			t.Fatalf("list returned %d: %v", status, data)
		}
		items := data["items"].([]any)
		if len(items) != len(want) {
			t.Fatalf("got %d items, want %v: %v", len(items), want, data)
		}
		for i, name := range want {
			if got := items[i].(map[string]any)["name"]; got != name {
				t.Fatalf("item %d is %v, want %s", i, got, name)
			}
		}
		return data
	}
	first := page("&limit=1", "fallback.jpg")
	next := first["nextOffset"].(float64)
	if second := page(fmt.Sprintf("&limit=2&offset=%.0f", next), "photo.jpg", "video.mp4"); second["nextOffset"] != nil {
		t.Fatalf("unexpected third page: %v", second["nextOffset"])
	}
	page("&kind=video&limit=1", "video.mp4")
	page("&kind=image", "fallback.jpg", "photo.jpg")
	if status, _ := call(t, mux, "GET", route+"&offset=-1", token, nil); status != http.StatusBadRequest {
		t.Fatalf("negative offset returned %d", status)
	}
}
