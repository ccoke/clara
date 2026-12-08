package main

import (
	"bytes"
	"encoding/json"
	"image"
	"image/png"
	"mime"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestShareGuestLikesAndDownload(t *testing.T) {
	a, mux := testApp(t)
	var pngBytes bytes.Buffer
	if err := png.Encode(&pngBytes, image.NewRGBA(image.Rect(0, 0, 4, 4))); err != nil {
		t.Fatal(err)
	}
	photo := filepath.Join(t.TempDir(), "photo.png")
	if err := os.WriteFile(photo, pngBytes.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	setup := []struct {
		query string
		args  []any
	}{
		{"INSERT INTO users VALUES('owner','owner','Owner','','member',0)", nil},
		{"INSERT INTO timelines VALUES('family','Family','2025-01-01',0,0)", nil},
		{"INSERT INTO members VALUES('family','owner','owner')", nil},
		{"INSERT INTO capsules VALUES('selected','family','owner','Selected','','2026-01-01',1,'timeline',0),('private','family','owner','Private','','2026-01-01',0,'private',0)", nil},
		{"INSERT INTO capsule_sync_state(capsule_id) VALUES('selected'),('private')", nil},
		{"INSERT INTO capsule_locations VALUES('selected','{\"label\":\"Park\",\"latitude\":10,\"longitude\":20}')", nil},
		{"INSERT INTO shares(id,timeline_id,token,created_at,creator_id) VALUES('share-1','family','token-1',0,'owner'),('share-2','family','token-2',0,'owner')", nil},
		{"INSERT INTO share_items VALUES('share-1','selected'),('share-1','private'),('share-2','selected')", nil},
		{"INSERT INTO media_files VALUES('photo','owner','旅行.png',?,100,0),('private-photo','owner','private.png',?,100,0)", []any{photo, photo}},
		{"INSERT INTO capsule_media VALUES('selected','photo',0),('private','private-photo',0)", nil},
	}
	for _, fixture := range setup {
		if _, err := a.db.Exec(fixture.query, fixture.args...); err != nil {
			t.Fatal(err)
		}
	}
	request := func(method, path string, cookie *http.Cookie) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, path, nil)
		if cookie != nil {
			req.AddCookie(cookie)
		}
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, req)
		return rec
	}
	decode := func(res *httptest.ResponseRecorder) map[string]any {
		t.Helper()
		var got map[string]any
		if res.Code != http.StatusOK || json.Unmarshal(res.Body.Bytes(), &got) != nil {
			t.Fatalf("request failed: %d %s", res.Code, res.Body)
		}
		return got
	}
	const share = "/s/token-1"
	const like = share + "/capsules/selected/like"
	preview := request(http.MethodGet, share+"?data=1&preview=1", nil)
	if len(preview.Result().Cookies()) != 0 {
		t.Fatal("owner preview set a guest cookie")
	}
	data := decode(preview)
	items := data["capsules"].([]any)
	if len(items) != 1 {
		t.Fatalf("unexpected guest items: %v", items)
	}
	item := items[0].(map[string]any)
	location := item["location"].(map[string]any)
	if item["timelineName"] != "Family" || item["timelineStartDate"] != "2025-01-01" ||
		location["label"] != "Park" || location["latitude"] != nil {
		t.Fatalf("unexpected public metadata: %v", item)
	}
	if res := request(http.MethodPut, like+"?preview=1", nil); res.Code != http.StatusForbidden {
		t.Fatalf("preview write returned %d", res.Code)
	}
	guest := request(http.MethodGet, share+"?data=1", nil).Result().Cookies()[0]
	if !guest.HttpOnly || guest.SameSite != http.SameSiteStrictMode {
		t.Fatalf("unexpected share identity cookie: %v", guest)
	}
	for index := 0; index < 2; index++ {
		if got := decode(request(http.MethodPut, like, guest)); got["likes"] != float64(1) || got["likedByMe"] != true {
			t.Fatalf("like wasn't idempotent: %v", got)
		}
	}
	item = decode(request(http.MethodGet, share+"?data=1", guest))["capsules"].([]any)[0].(map[string]any)
	if item["likes"] != float64(1) || item["likedByMe"] != true {
		t.Fatalf("own like state missing from share data: %v", item)
	}
	sibling := decode(request(http.MethodGet, "/s/token-2?data=1", guest))["capsules"].([]any)[0].(map[string]any)
	if sibling["likes"] != float64(0) || sibling["likedByMe"] != false {
		t.Fatalf("like leaked into another share: %v", sibling)
	}
	if got := decode(request(http.MethodDelete, like, guest)); got["likes"] != float64(0) || got["likedByMe"] != false {
		t.Fatalf("deleting like failed: %v", got)
	}
	for _, endpoint := range []string{share + "/capsules/private/like", "/s/wrong/capsules/selected/like"} {
		if res := request(http.MethodPut, endpoint, guest); res.Code != http.StatusNotFound {
			t.Fatalf("unavailable like returned %d", res.Code)
		}
	}

	download := request(http.MethodGet, share+"/media/photo/download", nil)
	kind, params, err := mime.ParseMediaType(download.Header().Get("Content-Disposition"))
	if download.Code != http.StatusOK || err != nil || kind != "attachment" || params["filename"] != "旅行.png" ||
		download.Header().Get("Content-Type") != "image/png" || !bytes.Equal(download.Body.Bytes(), pngBytes.Bytes()) {
		t.Fatalf("unexpected photo download status=%d headers=%v", download.Code, download.Header())
	}
	head := request(http.MethodHead, share+"/media/photo/download", nil)
	if head.Code != http.StatusOK || head.Body.Len() != 0 ||
		head.Header().Get("Content-Disposition") != download.Header().Get("Content-Disposition") {
		t.Fatalf("unexpected original HEAD response: status=%d headers=%v body=%d", head.Code, head.Header(), head.Body.Len())
	}
	if res := request(http.MethodGet, share+"/media/private-photo/download", nil); res.Code != http.StatusNotFound {
		t.Fatalf("private media download returned %d", res.Code)
	}
	if _, err = a.db.Exec("UPDATE shares SET revoked_at=1 WHERE token='token-1'"); err != nil {
		t.Fatal(err)
	}
	if res := request(http.MethodPut, like, guest); res.Code != http.StatusNotFound {
		t.Fatalf("revoked like returned %d", res.Code)
	}
	if res := request(http.MethodGet, share+"/media/photo/download", nil); res.Code != http.StatusNotFound {
		t.Fatalf("revoked download returned %d", res.Code)
	}
}
