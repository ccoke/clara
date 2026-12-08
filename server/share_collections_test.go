package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestShareCollectionLifecycle(t *testing.T) {
	t.Setenv("CLARA_PUBLIC_ORIGIN", "https://family.example.com")
	a, mux := testApp(t)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{
		"login": "owner", "password": "secret12", "name": "Owner",
	}); code != http.StatusCreated {
		t.Fatalf("setup status=%d", code)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{
		"login": "owner", "password": "secret12", "client": "app",
	})
	session := login["token"].(string)
	userID := login["user"].(map[string]any)["id"].(string)
	newTimeline := func(name string) string {
		t.Helper()
		code, line := call(t, mux, "POST", "/api/v1/timelines", session, map[string]string{"name": name})
		if code != http.StatusCreated {
			t.Fatalf("create timeline %q status=%d", name, code)
		}
		return line["id"].(string)
	}
	newCapsule := func(tid, title, visibility string) string {
		t.Helper()
		code, c := call(t, mux, "POST", "/api/v1/capsules", session, map[string]string{
			"timelineId": tid, "title": title, "eventDate": "2026-11-30", "visibility": visibility,
		})
		if code != http.StatusCreated {
			t.Fatalf("create capsule %q status=%d", title, code)
		}
		return c["id"].(string)
	}
	first, second := newTimeline("Family"), newTimeline("Travel")
	memory := newCapsule(first, "Family dinner", "timeline")
	trip := newCapsule(second, "A trip", "timeline")
	private := newCapsule(second, "Personal note", "private")
	create := func(name, cid string) map[string]any {
		t.Helper()
		code, result := call(t, mux, "POST", "/api/v1/shares", session, map[string]any{
			"name": name, "capsuleIds": []string{cid}, "expiresInDays": 7,
		})
		if code != http.StatusCreated {
			t.Fatalf("create collection status=%d data=%v", code, result)
		}
		return result
	}
	family, sibling := create("Family highlights", memory), create("Another link", memory)
	path := "/api/v1/shares/" + family["id"].(string)
	guest := "/s/" + family["token"].(string)
	code, updated := call(t, mux, "PATCH", path, session, map[string]any{"addCapsuleIds": []string{trip, trip}})
	if code != 200 || updated["url"] != "https://family.example.com"+guest ||
		updated["originScope"] != "public" || updated["capsuleCount"] != float64(2) ||
		len(updated["sourceTimelines"].([]any)) != 2 {
		t.Fatalf("cross-timeline append status=%d data=%v", code, updated)
	}
	code, siblingDetail := call(t, mux, "GET", "/api/v1/shares/"+sibling["id"].(string), session, nil)
	if code != 200 || siblingDetail["capsuleCount"] != float64(1) {
		t.Fatalf("wrong collection was changed: status=%d data=%v", code, siblingDetail)
	}
	future := newCapsule(first, "Future capsule", "timeline")
	siblingPath := "/api/v1/shares/" + sibling["id"].(string)
	if _, err := a.db.Exec("UPDATE shares SET expires_at=? WHERE id=?", now()-1000, sibling["id"]); err != nil {
		t.Fatal(err)
	}
	appendActive := map[string]any{"addCapsuleIds": []string{future}, "requireActive": true}
	if code, _ := call(t, mux, "PATCH", siblingPath, session, appendActive); code != http.StatusConflict {
		t.Fatalf("append to expired share status=%d", code)
	}
	if code, _ := call(t, mux, "POST", siblingPath+"/renew", session, map[string]int{"expiresInDays": 30}); code != http.StatusOK {
		t.Fatalf("renew expired share status=%d", code)
	}
	if code, data := call(t, mux, "PATCH", siblingPath, session, appendActive); code != http.StatusOK || data["capsuleCount"] != float64(2) {
		t.Fatalf("append to renewed share status=%d data=%v", code, data)
	}
	if code, _ := call(t, mux, "PATCH", path, session, map[string]any{"addCapsuleIds": []string{future, private}}); code != http.StatusForbidden {
		t.Fatalf("private capsule accepted: status=%d", code)
	}
	code, data := call(t, mux, "GET", guest+"?data=1", "", nil)
	if code != 200 || len(data["capsules"].([]any)) != 2 {
		t.Fatalf("unexpected guest contents: status=%d data=%v", code, data)
	}
	if _, err := a.db.Exec("INSERT INTO media_files(id,owner_id,name,path,size,created_at) VALUES(?,?,?,?,?,?)",
		"test-media", userID, "clip.mp4", "/test/clip.mp4", 1, now()); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO capsule_media VALUES(?,?,0)", trip, "test-media"); err != nil {
		t.Fatal(err)
	}
	if _, _, err := a.authorizedSharedMediaPath("test-media", family["id"].(string)); err != nil {
		t.Fatalf("guest media should be authorized: %v", err)
	}
	if _, err := a.db.Exec("DELETE FROM members WHERE timeline_id=? AND user_id=?", second, userID); err != nil {
		t.Fatal(err)
	}
	if _, _, err := a.authorizedSharedMediaPath("test-media", family["id"].(string)); err == nil {
		t.Fatal("media remained authorized after loss of timeline access")
	}
	if code, data = call(t, mux, "GET", guest+"?data=1", "", nil); code != 200 || len(data["capsules"].([]any)) != 1 {
		t.Fatalf("lost source permission did not update guest page: status=%d data=%v", code, data)
	}
	code, renamed := call(t, mux, "PATCH", path, session, map[string]any{"name": "Renamed", "removeCapsuleIds": []string{trip}})
	if code != 200 || renamed["name"] != "Renamed" || renamed["url"] != updated["url"] {
		t.Fatalf("rename changed link: status=%d data=%v", code, renamed)
	}
	code, revoked := call(t, mux, "DELETE", path, session, nil)
	if code != 200 || revoked["status"] != "revoked" {
		t.Fatalf("revoke status=%d data=%v", code, revoked)
	}
	if code, data = call(t, mux, "GET", guest+"?data=1", "", nil); code != http.StatusGone || data["status"] != "revoked" {
		t.Fatalf("revoked guest link status=%d data=%v", code, data)
	}
	if code, _ = call(t, mux, "POST", path+"/renew", session, map[string]int{"expiresInDays": 30}); code != http.StatusConflict {
		t.Fatalf("revoked share renewal status=%d", code)
	}
	req := httptest.NewRequest("GET", "/api/v1/shares", nil)
	req.Header.Set("Authorization", "Bearer "+session)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)
	var list []shareCollection
	if err := json.Unmarshal(rec.Body.Bytes(), &list); err != nil || len(list) != 2 {
		t.Fatalf("list status=%d got %d err=%v", rec.Code, len(list), err)
	}
}

func TestSharingOriginUsesConfiguredAddressOrCurrentHost(t *testing.T) {
	a, _ := testApp(t)
	req := httptest.NewRequest("GET", "http://192.168.31.8:18573/api/v1/shares", nil)
	t.Setenv("CLARA_PUBLIC_ORIGIN", "")
	if got, scope := a.sharingOrigin(req); got != "http://192.168.31.8:18573" || scope != "lan" {
		t.Fatalf("local origin=%q scope=%q", got, scope)
	}
	req = httptest.NewRequest("GET", "https://proxy.example.com/api/v1/shares", nil)
	req.Header.Set("X-Forwarded-Host", "other.example.com")
	if got, scope := a.sharingOrigin(req); got != "https://proxy.example.com" || scope != "unconfigured" {
		t.Fatalf("fallback origin=%q scope=%q", got, scope)
	}
	t.Setenv("CLARA_PUBLIC_ORIGIN", "https://family.example.com")
	if got, scope := a.sharingOrigin(req); got != "https://family.example.com" || scope != "public" {
		t.Fatalf("public origin=%q scope=%q", got, scope)
	}
}
