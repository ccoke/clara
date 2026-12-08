package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/png"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestShareMediaSelectionsControlEveryGuestSurface(t *testing.T) {
	t.Setenv("CLARA_PUBLIC_ORIGIN", "https://family.example.com")
	a, mux := testApp(t)
	var pngBytes bytes.Buffer
	if err := png.Encode(&pngBytes, image.NewRGBA(image.Rect(0, 0, 4, 4))); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	photo := filepath.Join(dir, "photo.png")
	video := filepath.Join(dir, "video.mp4")
	for file, data := range map[string][]byte{photo: pngBytes.Bytes(), video: []byte("video"),
		filepath.Join(dir, "init.mp4"): []byte("hls-init")} {
		if err := os.WriteFile(file, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	for _, fixture := range []struct {
		query string
		args  []any
	}{
		{"INSERT INTO users VALUES('owner','owner','Owner','','member',0),('viewer','viewer','Viewer','','member',0)", nil},
		{"INSERT INTO sessions VALUES('owner-session','owner',?),('viewer-session','viewer',?)", []any{now() + 3600000, now() + 3600000}},
		{"INSERT INTO timelines VALUES('line','Family','2025-01-01',0,0)", nil},
		{"INSERT INTO members VALUES('line','owner','owner'),('line','viewer','viewer')", nil},
		{"INSERT INTO capsules VALUES('cap','line','owner','Selected','','2026-01-01',1,'timeline',0),('extra','line','owner','Extra','','2026-01-02',0,'timeline',0)", nil},
		{"INSERT INTO capsule_sync_state(capsule_id) VALUES('cap'),('extra')", nil},
		{"INSERT INTO shares(id,timeline_id,token,created_at,creator_id) VALUES('legacy','line','legacy-token',0,'owner'),('expired','line','expired-token',0,'owner')", nil},
		{"UPDATE shares SET expires_at=1 WHERE id='expired'", nil},
		{"INSERT INTO share_items VALUES('legacy','cap'),('expired','cap')", nil},
		{"INSERT INTO media_files VALUES('photo','owner','旅行.png',?,100,0),('still','owner','另一个角度.png',?,100,0),('video','owner','video.mp4',?,5,0)", []any{photo, photo, video}},
		{"INSERT INTO capsule_media VALUES('cap','photo',0),('cap','still',1),('cap','video',2),('extra','photo',0)", nil},
	} {
		if _, err := a.db.Exec(fixture.query, fixture.args...); err != nil {
			t.Fatal(err)
		}
	}
	get := func(path, session string) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(http.MethodGet, path, nil)
		if session != "" {
			req.Header.Set("Authorization", "Bearer "+session)
		}
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, req)
		return rec
	}
	const owner = "owner-session"
	if code, data := call(t, mux, "GET", "/api/v1/shares/options", owner, nil); code != http.StatusOK || data["permanent"] != true || data["generatePassword"] != true {
		t.Fatalf("share options returned %d %v", code, data)
	}
	if code, _ := call(t, mux, "GET", "/api/v1/shares/options", "", nil); code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated share options returned %d", code)
	}
	eligible := get("/api/v1/shares/eligible", owner)
	var options []shareCapsule
	if eligible.Code != http.StatusOK || json.Unmarshal(eligible.Body.Bytes(), &options) != nil ||
		len(options) != 2 || options[1].ID != "cap" || !reflect.DeepEqual(options[1].MediaIDs, []string{"photo", "still", "video"}) {
		t.Fatalf("eligible ordering/status = %d %s", eligible.Code, eligible.Body)
	}
	checkPublic := func(token string, want []any) {
		t.Helper()
		code, data := call(t, mux, "GET", "/s/"+token+"?data=1&limit=10", "", nil)
		if code != http.StatusOK {
			t.Fatalf("guest listing returned %d %v", code, data)
		}
		shown := data["capsules"].([]any)[0].(map[string]any)
		summary := data["summary"].(map[string]any)
		if got := shown["mediaIds"].([]any); !reflect.DeepEqual(got, want) || summary["mediaCount"] != float64(len(want)) {
			t.Fatalf("guest list = %v, summary = %v, want %v", got, summary, want)
		}
	}
	checkPublic("legacy-token", []any{"photo", "still", "video"})
	code, created := call(t, mux, "POST", "/api/v1/shares", owner, map[string]any{
		"name": "Guest highlights", "capsuleIds": []string{"cap"}, "expiresInDays": 0, "generatePassword": true,
		"mediaSelections": map[string][]string{"cap": {"still", "photo"}},
	})
	if code != http.StatusCreated {
		t.Fatalf("create = %d %v", code, created)
	}
	if rules := created["mediaSelections"].(map[string]any); !reflect.DeepEqual(rules["cap"], []any{"still", "photo"}) {
		t.Fatalf("explicit selection detail = %v", rules)
	}
	newToken := created["token"].(string)
	newID := created["id"].(string)
	link, err := url.Parse(created["url"].(string))
	prefix, suffix, _ := strings.Cut(newToken, ".")
	password, decodeErr := base64.RawURLEncoding.DecodeString(suffix)
	if err != nil || link.Path != "/s/"+newToken || link.RawQuery != "" || link.Fragment != "" ||
		decodeErr != nil || len(password) != 16 || created["expiresAt"] != nil {
		t.Fatal("expected a permanent link with a random password in the path")
	}
	checkPublic(newToken, []any{"still", "photo"})
	for _, incomplete := range []string{prefix, prefix + ".incorrect-password"} {
		for _, resource := range []string{"?data=1", "/media/photo", "/media/photo/download"} {
			if rec := get("/s/"+incomplete+resource, ""); rec.Code != http.StatusNotFound {
				t.Fatalf("incomplete link returned %d for %s", rec.Code, resource)
			}
		}
	}
	if rec := get(link.Path+"/media/photo", ""); rec.Code != http.StatusOK {
		t.Fatalf("password-protected image returned %d: %s", rec.Code, rec.Body)
	}
	managedPath := "/api/v1/shares/" + newID
	if code, detail := call(t, mux, "GET", managedPath, owner, nil); code != http.StatusOK || detail["url"] != link.String() {
		t.Fatalf("management did not return the complete URL: %d %v", code, detail)
	}
	if code, renewed := call(t, mux, "POST", managedPath+"/renew", owner, map[string]int{"expiresInDays": 7}); code != http.StatusOK || renewed["expiresAt"] == nil || renewed["url"] != link.String() {
		t.Fatalf("temporary renewal failed: %d %v", code, renewed)
	}
	if code, renewed := call(t, mux, "POST", managedPath+"/renew", owner, map[string]int{"expiresInDays": 0}); code != http.StatusOK || renewed["expiresAt"] != nil || renewed["url"] != link.String() {
		t.Fatalf("permanent renewal failed: %d %v", code, renewed)
	}

	source, err := a.hlsSource(video)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec(`INSERT INTO video_hls(media_id,source_fingerprint,status,output_path,updated_at,rendition_version)
		VALUES('video',?,'ready',?,0,'old-version')`, source.fingerprint, dir); err != nil {
		t.Fatal(err)
	}
	signed, _, err := a.newSharePlaybackToken("video", "legacy", "old-version")
	if err != nil {
		t.Fatal(err)
	}
	const legacyShare = "/s/legacy-token"
	asset := legacyShare + "/media/video/hls/init.mp4?token=" + signed
	if rec := get("/s/"+prefix+"/media/video/hls/init.mp4?token="+signed, ""); rec.Code != http.StatusNotFound {
		t.Fatalf("legacy HLS route accepted a different link: %d", rec.Code)
	}
	for _, path := range []string{asset, legacyShare + "/media/photo", legacyShare + "/media/photo/download"} {
		if rec := get(path, ""); rec.Code != http.StatusOK {
			t.Fatalf("legacy request %s returned %d: %s", path, rec.Code, rec.Body)
		}
	}
	edit := "/api/v1/shares/legacy"
	code, modified := call(t, mux, "PATCH", edit, owner, map[string]any{
		"mediaSelections": map[string][]string{"cap": {}},
	})
	if code != http.StatusOK || len(modified["mediaSelections"].(map[string]any)["cap"].([]any)) != 0 {
		t.Fatalf("explicit empty update = %d %v", code, modified)
	}
	checkPublic("legacy-token", []any{})
	for _, path := range []string{asset, legacyShare + "/media/video/playback", legacyShare + "/media/video/poster", legacyShare + "/media/video/download", legacyShare + "/media/photo", legacyShare + "/media/photo/download"} {
		if rec := get(path, ""); rec.Code != http.StatusNotFound {
			t.Fatalf("excluded request %s returned %d", path, rec.Code)
		}
	}
	if code, _ = call(t, mux, "PATCH", edit, owner, map[string]any{"capsuleIds": []string{"cap"}}); code != http.StatusOK {
		t.Fatalf("legacy capsule set update failed: %d", code)
	}
	checkPublic("legacy-token", []any{})
	if code, _ = call(t, mux, "PATCH", "/api/v1/shares/"+newID, owner, map[string]any{
		"addCapsuleIds": []string{"extra"}, "mediaSelections": map[string][]string{"extra": {"video"}},
	}); code != http.StatusBadRequest {
		t.Fatalf("media assigned to a wrong capsule: %d", code)
	}
	code, data := call(t, mux, "GET", "/api/v1/capsules/cap/shared-media", owner, nil)
	if code != http.StatusOK {
		t.Fatalf("status lookup returned %d %v", code, data)
	}
	collections := data["collections"].([]any)
	if len(collections) != 2 {
		t.Fatalf("expected only two active collections, got %v", collections)
	}
	if values := collections[0].(map[string]any); values["id"] != newID ||
		!reflect.DeepEqual(values["mediaIds"], []any{"still", "photo"}) {
		t.Fatalf("wrong shared status: %v", values)
	}
	if rec := get("/api/v1/capsules/cap/shared-media", "viewer-session"); rec.Code != http.StatusOK ||
		rec.Body.String() != "{\"collections\":[]}\n" {
		t.Fatalf("viewer received collection names: %d %s", rec.Code, rec.Body)
	}
}
