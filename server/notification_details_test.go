package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestNotificationCommentDetailsRespectRecipientAndVisibility(t *testing.T) {
	a, mux := testApp(t)
	for _, query := range []string{
		"INSERT INTO users VALUES('owner','owner','Owner','','member',0),('actor','actor','Actor','','member',0)",
		"INSERT INTO timelines VALUES('family','Family','',0,0)",
		"INSERT INTO members VALUES('family','owner','owner'),('family','actor','viewer')",
		"INSERT INTO capsules VALUES('cap','family','owner','Memory','','2026-11-30',0,'timeline',0)",
		"INSERT INTO capsule_sync_state(capsule_id,version) VALUES('cap',1)",
		"INSERT INTO profile_avatars VALUES('actor','current','image/png',X'0102')",
		"INSERT INTO comments(id,capsule_id,user_id,body,created_at) VALUES('parent','cap','owner','Original',1)",
	} {
		if _, err := a.db.Exec(query); err != nil {
			t.Fatal(err)
		}
	}
	ownerToken, err := a.createSession("owner")
	if err != nil {
		t.Fatal(err)
	}
	actorToken, err := a.createSession("actor")
	if err != nil {
		t.Fatal(err)
	}
	status, _ := call(t, mux, http.MethodPost, "/api/v1/capsules/cap/comments", actorToken,
		map[string]any{"body": "New reply", "parentId": "parent"})
	if status != http.StatusCreated {
		t.Fatalf("posting reply returned %d", status)
	}

	list := func() map[string]any {
		t.Helper()
		req := httptest.NewRequest(http.MethodGet, "/api/v1/notifications", nil)
		req.Header.Set("Authorization", "Bearer "+ownerToken)
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, req)
		var entries []map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &entries); rec.Code != 200 || err != nil || len(entries) != 1 {
			t.Fatalf("notification list status=%d body=%s err=%v", rec.Code, rec.Body, err)
		}
		return entries[0]
	}

	item := list()
	if item["actorName"] != "Actor" || item["avatarVersion"] != "current" ||
		item["commentBody"] != "New reply" || item["quotedBody"] != "Original" ||
		item["capsuleTitle"] != "Memory" {
		t.Fatalf("notification metadata: %v", item)
	}
	base := "/api/v1/notifications/" + item["id"].(string)
	if status, _ := call(t, mux, http.MethodPut, base+"/comment-like", actorToken, nil); status != 404 {
		t.Fatalf("sender can mutate recipient notification: %d", status)
	}
	for _, method := range []string{http.MethodPut, http.MethodPut, http.MethodDelete} {
		if status, _ := call(t, mux, method, base+"/comment-like", ownerToken, nil); status != 200 {
			t.Fatalf("comment like %s returned %d", method, status)
		}
		if list()["commentLikedByMe"] != (method == http.MethodPut) {
			t.Fatalf("comment like state after %s is incorrect", method)
		}
	}
	if status, _ := call(t, mux, http.MethodDelete, "/api/v1/capsules/cap/comments/parent", ownerToken, nil); status != 204 {
		t.Fatalf("parent comment delete returned %d", status)
	}
	if list()["parentDeleted"] != true {
		t.Fatal("notification lost the reference to a deleted original comment")
	}
	if _, err := a.db.Exec("UPDATE capsule_sync_state SET deleted_at=1 WHERE capsule_id='cap'"); err != nil {
		t.Fatal(err)
	}
	item = list()
	if item["capsuleAvailable"] != false || item["commentBody"] != "" || item["avatarVersion"] != "" {
		t.Fatalf("deleted capsule exposed notification details: %v", item)
	}
	if status, _ := call(t, mux, http.MethodPut, base+"/comment-like", ownerToken, nil); status != 404 {
		t.Fatalf("deleted capsule still allows a comment like: %d", status)
	}
}
