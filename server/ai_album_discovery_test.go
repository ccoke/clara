package main

import (
	"database/sql"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
)

func TestAIAlbumDiscoverChecksAuthenticatedWebDAVAndReturnsChoices(t *testing.T) {
	photoDB := filepath.Join(t.TempDir(), "photo.db")
	db, err := sql.Open("sqlite", photoDB)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`
		CREATE TABLE db_version(version_code INTEGER);
		INSERT INTO db_version VALUES(1008);
		CREATE TABLE user(id INTEGER,nas_uid INTEGER);
		INSERT INTO user VALUES(1,1000),(2,1001),(3,1002);
		CREATE TABLE person(id INTEGER,user_id INTEGER,status INTEGER);
		INSERT INTO person VALUES(10,1,0),(11,2,0),(12,3,1);
		CREATE TABLE face(person_id INTEGER,user_id INTEGER,user_photo_id INTEGER);
		INSERT INTO face VALUES(10,1,21),(10,1,22),(11,2,23),(12,3,24);
		CREATE TABLE user_photo(id INTEGER,photo_id INTEGER,user_id INTEGER);
		INSERT INTO user_photo VALUES(21,31,1),(22,32,1),(23,33,2),(24,34,3);
		CREATE TABLE photo(id INTEGER,file_path TEXT,file_name TEXT,file_type TEXT);
		INSERT INTO photo VALUES
			(31,'/vol1/user/Photos/archive/2024/中文 1.jpg','中文 1.jpg','image'),
			(32,'/vol1/user/Photos/archive/2025/second.jpg','second.jpg','image'),
			(33,'/other/user/Photos/archive/2026/third.mp4','third.mp4','video'),
			(34,'/other/user/Photos/archive/archived.jpg','archived.jpg','image');
	`)
	_ = db.Close()
	if err != nil {
		t.Fatal(err)
	}

	dav := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		name, password, ok := r.BasicAuth()
		if !ok || name != "dav" || password != "secret" || r.Method != http.MethodGet || r.Header.Get("Range") != "bytes=0-0" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/Photos/archive/2024/中文 1.jpg", "/Photos/archive/2025/second.jpg":
			w.Header().Set("Content-Type", "image/jpeg")
		case "/Photos/archive/2026/third.mp4":
			w.Header().Set("Content-Type", "video/mp4")
		default:
			w.Header().Set("Content-Type", "text/html")
			_, _ = w.Write([]byte("<html>login</html>"))
			return
		}
		w.WriteHeader(http.StatusPartialContent)
		_, _ = w.Write([]byte{0xff})
	}))
	defer dav.Close()
	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	token := login["token"].(string)
	password, err := a.seal("secret")
	if err != nil {
		t.Fatal(err)
	}
	for _, source := range []struct {
		id      string
		root    string
		enabled int
	}{{"good", "/Photos/archive", 1}, {"wrong", "/wrong/archive", 1}, {"disabled", "/Photos/archive", 0}} {
		if _, err := a.db.Exec("INSERT INTO webdav_sources VALUES(?,?,?,?,?,?,?,?,?,?)", source.id, "NAS", dav.URL, source.root, "dav", password, source.enabled, 0, 6, now()); err != nil {
			t.Fatal(err)
		}
	}

	endpoint := "/api/v1/admin/integrations/ai-album/discover"
	if code, _ := call(t, mux, http.MethodPost, endpoint, "", map[string]string{"databasePath": photoDB}); code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated discovery returned %d", code)
	}
	code, body := call(t, mux, http.MethodPost, endpoint, token, map[string]string{"databasePath": photoDB})
	if code != http.StatusOK {
		t.Fatalf("discovery %d: %v", code, body)
	}
	candidates := body["candidates"].([]any)
	if len(candidates) != 2 {
		t.Fatalf("expected two usable account choices, got %v", candidates)
	}
	for i, want := range []struct{ uid, root string }{{"1000", "/vol1/user/Photos/archive"}, {"1001", "/other/user/Photos/archive"}} {
		candidate := candidates[i].(map[string]any)
		if candidate["nasUid"] != want.uid || candidate["mediaRoot"] != want.root || candidate["webdavSourceId"] != "good" || candidate["webdavSourceName"] != "NAS" || candidate["databasePath"] != photoDB {
			t.Fatalf("unexpected candidate: %v", candidate)
		}
	}
	code, body = call(t, mux, http.MethodPost, endpoint, token, map[string]string{
		"databasePath": photoDB, "nasUid": "1001", "webdavSourceId": "good", "mediaRoot": "/other/user/Photos/archive",
	})
	if code != http.StatusOK || len(body["candidates"].([]any)) != 1 {
		t.Fatalf("filtered discovery %d: %v", code, body)
	}
	code, _ = call(t, mux, http.MethodPost, endpoint, token, map[string]string{"databasePath": photoDB, "webdavSourceId": "wrong"})
	if code != http.StatusBadRequest {
		t.Fatalf("invalid source returned %d", code)
	}
	var saved int
	if err := a.db.QueryRow("SELECT COUNT(*) FROM integration_configs WHERE kind='ai-album'").Scan(&saved); err != nil || saved != 0 {
		t.Fatalf("discovery modified configuration: saved=%d err=%v", saved, err)
	}
}
