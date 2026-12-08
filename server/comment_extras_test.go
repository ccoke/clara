package main

import (
	"bytes"
	"image"
	"image/png"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestCommentImageCanBePostedAloneAndMentionsRequireMembership(t *testing.T) {
	a, mux := testApp(t)
	path := filepath.Join(t.TempDir(), "photo.png")
	file, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(file, image.NewRGBA(image.Rect(0, 0, 2, 2))); err != nil {
		t.Fatal(err)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	fixtures := []struct {
		query string
		args  []any
	}{
		{"INSERT INTO users VALUES('guest','guest','Guest','','member',0),('owner','owner','Owner','','member',0),('removed','removed','Removed','','member',0)", nil},
		{"INSERT INTO sessions VALUES('guest-session','guest',?),('owner-session','owner',?),('removed-session','removed',?)", []any{now() + 3600000, now() + 3600000, now() + 3600000}},
		{"INSERT INTO timelines VALUES('family','Family','',0,0)", nil},
		{"INSERT INTO members VALUES('family','guest','viewer'),('family','owner','owner')", nil},
		{"INSERT INTO capsules VALUES('cap','family','owner','Memory','','2026-11-30',0,'timeline',0),('secret','family','owner','Private','','2026-11-30',0,'private',0)", nil},
		{"INSERT INTO capsule_sync_state(capsule_id,version) VALUES('cap',1),('secret',1)", nil},
		{"INSERT INTO media_files VALUES('photo','guest','photo.png',?,100,0),('owner-photo','owner','photo.png',?,100,0)", []any{path, path}},
	}
	for _, fixture := range fixtures {
		if _, err := a.db.Exec(fixture.query, fixture.args...); err != nil {
			t.Fatal(err)
		}
	}
	avatar, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO profile_avatars VALUES('guest','fresh','image/png',?)", avatar); err != nil {
		t.Fatal(err)
	}
	const commentPath = "/api/v1/capsules/cap/comments"
	const mentionPath = "/api/v1/capsules/cap/mention-members"
	code, mentions := call(t, mux, "GET", mentionPath, "guest-session", nil)
	items := mentions["items"].([]any)
	if code != http.StatusOK || len(items) != 1 || items[0].(map[string]any)["id"] != "owner" {
		t.Fatalf("viewer mention list=%d %v", code, mentions)
	}
	if code, _ := call(t, mux, "GET", mentionPath, "removed-session", nil); code != http.StatusNotFound {
		t.Fatalf("outsider mention list=%d", code)
	}
	if code, _ := call(t, mux, "POST", commentPath, "guest-session", map[string]any{"mediaIds": []string{"photo"}}); code != http.StatusCreated {
		t.Fatalf("image-only post=%d", code)
	}
	if code, _ := call(t, mux, "POST", commentPath, "guest-session", map[string]any{"mediaIds": []string{"owner-photo"}}); code != http.StatusForbidden {
		t.Fatalf("foreign image post=%d", code)
	}
	if code, _ := call(t, mux, "POST", commentPath, "guest-session", map[string]any{"body": "@Removed", "mentionIds": []string{"removed"}}); code != http.StatusBadRequest {
		t.Fatalf("foreign mention post=%d", code)
	}
	if code, _ := call(t, mux, "POST", "/api/v1/capsules/secret/comments", "owner-session", map[string]any{"body": "@Guest", "mentionIds": []string{"guest"}}); code != http.StatusBadRequest {
		t.Fatalf("private mention post=%d", code)
	}
	if code, _ := call(t, mux, "POST", commentPath, "guest-session", map[string]any{"body": "@Owner", "mentionIds": []string{"owner", "owner"}}); code != http.StatusCreated {
		t.Fatalf("member mention post=%d", code)
	}
	var count int
	if err := a.db.QueryRow("SELECT count(*) FROM notifications WHERE kind='comment_mention' AND user_id='owner'").Scan(&count); err != nil || count != 1 {
		t.Fatalf("unique mention notification count=%d err=%v", count, err)
	}
	_, listed := call(t, mux, "GET", commentPath, "owner-session", nil)
	comments := listed["items"].([]any)
	var imageCommentID string
	for _, row := range comments {
		entry := row.(map[string]any)
		ids := entry["mediaIds"].([]any)
		if entry["body"] == "" && len(ids) == 1 && ids[0] == "photo" {
			imageCommentID = entry["id"].(string)
			if entry["canDelete"] != false {
				t.Fatalf("foreign comment was marked deletable: %v", entry)
			}
		}
	}
	if imageCommentID == "" {
		t.Fatalf("image comment missing: %v", listed)
	}
	for _, row := range comments {
		if entry := row.(map[string]any); entry["avatarVersion"] != "fresh" {
			t.Fatalf("comment did not use current profile avatar: %v", entry)
		}
	}
	for _, check := range []struct {
		capsule, token string
		want           int
	}{
		{"cap", "owner-session", http.StatusOK},
		{"cap", "removed-session", http.StatusNotFound},
		{"secret", "guest-session", http.StatusNotFound},
		{"secret", "owner-session", http.StatusNotFound},
	} {
		request := httptest.NewRequest("GET", "/api/v1/capsules/"+check.capsule+"/comment-avatars/guest?v=fresh", nil)
		request.Header.Set("Authorization", "Bearer "+check.token)
		response := httptest.NewRecorder()
		mux.ServeHTTP(response, request)
		if response.Code != check.want {
			t.Fatalf("comment avatar for %s on %s = %d, want %d", check.token, check.capsule, response.Code, check.want)
		}
		if check.want == http.StatusOK && (!bytes.Equal(response.Body.Bytes(), avatar) || response.Header().Get("Content-Type") != "image/png") {
			t.Fatal("authorized response did not contain the current avatar")
		}
	}
	for token, want := range map[string]int{"owner-session": http.StatusOK, "removed-session": http.StatusNotFound} {
		request := httptest.NewRequest("GET", "/api/v1/media/photo", nil)
		request.Header.Set("Authorization", "Bearer "+token)
		response := httptest.NewRecorder()
		mux.ServeHTTP(response, request)
		if response.Code != want {
			t.Fatalf("image for %s=%d, want %d", token, response.Code, want)
		}
	}
	if code, _ := call(t, mux, "POST", commentPath, "owner-session", map[string]any{"body": "Keep this reply", "parentId": imageCommentID}); code != http.StatusCreated {
		t.Fatalf("reply post=%d", code)
	}
	deletePath := commentPath + "/" + imageCommentID
	for _, attempt := range []struct {
		token string
		want  int
	}{
		{"owner-session", http.StatusForbidden},
		{"removed-session", http.StatusNotFound},
		{"guest-session", http.StatusNoContent},
		{"guest-session", http.StatusNotFound},
	} {
		if code, _ := call(t, mux, "DELETE", deletePath, attempt.token, nil); code != attempt.want {
			t.Fatalf("delete for %s returned %d, want %d", attempt.token, code, attempt.want)
		}
	}
	_, listed = call(t, mux, "GET", commentPath, "owner-session", nil)
	comments = listed["items"].([]any)
	if len(comments) != 2 {
		t.Fatalf("remaining comments=%v", comments)
	}
	foundReply := false
	for _, row := range comments {
		entry := row.(map[string]any)
		if entry["body"] == "Keep this reply" && entry["parentId"] == "" && entry["canDelete"] == true {
			foundReply = true
		}
	}
	if !foundReply {
		t.Fatalf("reply was not promoted to the root: %v", comments)
	}
	if code, _ := call(t, mux, "POST", commentPath, "owner-session", map[string]any{"body": "Reply after deletion", "parentId": imageCommentID}); code != http.StatusNotFound {
		t.Fatalf("reply to deleted comment=%d", code)
	}
}
