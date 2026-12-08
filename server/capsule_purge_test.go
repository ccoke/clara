package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestTrashEditRestoreAndPurge(t *testing.T) {
	a, mux := testApp(t)
	for _, query := range []string{
		"INSERT INTO users VALUES('owner','owner','Owner','','member',0),('editor','editor','Editor','','member',0),('member','member','Member','','member',0)",
		"INSERT INTO timelines VALUES('family','Family','',0,0)",
		"INSERT INTO members VALUES('family','owner','owner'),('family','editor','editor'),('family','member','editor')",
		"INSERT INTO capsules VALUES('cap','family','editor','Original','Body','2026-11-30',0,'timeline',0)",
		"INSERT INTO capsule_sync_state(capsule_id,version) VALUES('cap',1)",
		"INSERT INTO media_files VALUES('existing','editor','photo.png','/tmp/example.png',100,0)",
		"INSERT INTO capsule_media VALUES('cap','existing',0)",
		"INSERT INTO comments(id,capsule_id,user_id,body,created_at) VALUES('comment','cap','editor','Private history',1)",
		"INSERT INTO comment_likes VALUES('comment','owner')",
	} {
		if _, err := a.db.Exec(query); err != nil {
			t.Fatal(err)
		}
	}
	session := func(id string) string {
		t.Helper()
		token, err := a.createSession(id)
		if err != nil {
			t.Fatal(err)
		}
		return token
	}
	owner, member := session("owner"), session("member")
	operation := func(token, op, kind string, version int, want int) {
		t.Helper()
		status, result := call(t, mux, http.MethodPost, "/api/v1/sync/operations", token, map[string]any{
			"operationId": op, "kind": kind, "timelineId": "family", "capsuleId": "cap", "baseVersion": version,
			"capsule": map[string]any{"title": "Edited", "body": "Updated body", "eventDate": "2026-11-30",
				"mediaIds": []string{"existing"}},
		})
		if status != want {
			t.Fatalf("%s = %d, want %d. Result: %v", kind, status, want, result)
		}
	}
	operation(owner, "early", "purge_capsule", 1, http.StatusConflict)
	operation(owner, "delete", "delete_capsule", 1, http.StatusOK)
	operation(member, "foreign-edit", "edit_deleted_capsule", 2, http.StatusForbidden)
	operation(owner, "edit", "edit_deleted_capsule", 2, http.StatusOK)
	operation(owner, "stale", "purge_capsule", 2, http.StatusConflict)

	trash := func() []capsule {
		t.Helper()
		req := httptest.NewRequest(http.MethodGet, "/api/v1/capsules?timelineId=family&trash=true", nil)
		req.Header.Set("Authorization", "Bearer "+owner)
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, req)
		var items []capsule
		if err := json.Unmarshal(rec.Body.Bytes(), &items); rec.Code != 200 || err != nil {
			t.Fatalf("trash list status=%d body=%s err=%v", rec.Code, rec.Body, err)
		}
		return items
	}
	if items := trash(); len(items) != 1 || !items[0].Deleted || items[0].Title != "Edited" ||
		len(items[0].MediaIDs) != 1 || items[0].MediaIDs[0] != "existing" {
		t.Fatalf("edited trash preview: %+v", items)
	}
	operation(owner, "restore", "restore_capsule", 3, http.StatusOK)
	if items := trash(); len(items) != 0 {
		t.Fatalf("restored capsule still in trash: %+v", items)
	}
	operation(owner, "delete-again", "delete_capsule", 4, http.StatusOK)
	operation(owner, "purge", "purge_capsule", 5, http.StatusOK)
	operation(owner, "purge", "purge_capsule", 5, http.StatusOK)
	operation(owner, "recreate", "save_capsule", 0, http.StatusConflict)
	if items := trash(); len(items) != 0 {
		t.Fatalf("purged capsule still in trash: %+v", items)
	}
	_, changes := call(t, mux, http.MethodGet, "/api/v1/sync/changes?timelineId=family", owner, nil)
	items, ok := changes["items"].([]any)
	if !ok || len(items) != 1 {
		t.Fatalf("purge should leave one sync marker: %v", changes)
	}
	change := items[0].(map[string]any)
	if change["kind"] != "deleted" || change["payload"].(map[string]any)["purged"] != true {
		t.Fatalf("missing purge marker: %+v", change)
	}
	var comments, likes, media int
	err := a.db.QueryRow(`SELECT (SELECT count(*) FROM comments), (SELECT count(*) FROM comment_likes),
		(SELECT count(*) FROM media_files WHERE id='existing')`).Scan(&comments, &likes, &media)
	if err != nil || comments != 0 || likes != 0 || media != 1 {
		t.Fatalf("after purge comments=%d likes=%d media=%d err=%v", comments, likes, media, err)
	}
}
