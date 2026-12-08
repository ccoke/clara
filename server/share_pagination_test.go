package main

import (
	"fmt"
	"net/http"
	"net/url"
	"testing"
)

func TestPublicSharePagesUseStableCursorAndWholeAlbums(t *testing.T) {
	a, mux := testApp(t)
	for _, query := range []string{
		"INSERT INTO users VALUES('owner','owner','Owner','','member',0)",
		"INSERT INTO timelines VALUES('family','Family','2025-01-01',0,0)",
		"INSERT INTO members VALUES('family','owner','owner')",
		"INSERT INTO shares(id,timeline_id,token,created_at,creator_id) VALUES('share','family','token',0,'owner')",
	} {
		if _, err := a.db.Exec(query); err != nil {
			t.Fatal(err)
		}
	}
	for i := 0; i < 6; i++ {
		id := fmt.Sprintf("cap-%d", i)
		visibility := "timeline"
		date := "2026-01-02"
		if i == 4 {
			date = "2026-01-01"
		}
		if i == 5 {
			visibility = "private"
		}
		for _, statement := range []struct {
			query string
			args  []any
		}{
			{"INSERT INTO capsules VALUES(?,'family','owner',?,'',?,0,?,0)", []any{id, id, date, visibility}},
			{"INSERT INTO capsule_sync_state(capsule_id) VALUES(?)", []any{id}},
			{"INSERT INTO share_items VALUES('share',?)", []any{id}},
		} {
			if _, err := a.db.Exec(statement.query, statement.args...); err != nil {
				t.Fatal(err)
			}
		}
	}
	for i := 0; i < 8; i++ {
		id := fmt.Sprintf("media-%d", i)
		if _, err := a.db.Exec("INSERT INTO media_files VALUES(?,'owner','photo.jpg','/unneeded',100,0)", id); err != nil {
			t.Fatal(err)
		}
		if _, err := a.db.Exec("INSERT INTO capsule_media VALUES('cap-0',?,?)", id, i); err != nil {
			t.Fatal(err)
		}
	}

	const request = "/s/token?data=1&limit=2"
	cursor := ""
	for page := 0; page < 3; page++ {
		path := request
		if cursor != "" {
			path += "&cursor=" + url.QueryEscape(cursor)
		}
		code, payload := call(t, mux, http.MethodGet, path, "", nil)
		if code != http.StatusOK {
			t.Fatalf("page %d: %d %v", page, code, payload)
		}
		capsules := payload["capsules"].([]any)
		if page == 0 {
			summary := payload["summary"].(map[string]any)
			if summary["capsuleCount"] != float64(5) || summary["mediaCount"] != float64(8) ||
				summary["firstDate"] != "2026-01-01" || summary["lastDate"] != "2026-01-02" {
				t.Fatalf("wrong full summary: %v", summary)
			}
			if got := len(capsules[0].(map[string]any)["media"].([]any)); got != 8 {
				t.Fatalf("album was split: %d media", got)
			}
		}
		wantCount := 2
		if page == 2 {
			wantCount = 1
		}
		if len(capsules) != wantCount {
			t.Fatalf("page %d count = %d, want %d", page, len(capsules), wantCount)
		}
		for i, capsule := range capsules {
			if got, want := capsule.(map[string]any)["id"], fmt.Sprintf("cap-%d", page*2+i); got != want {
				t.Fatalf("page %d item %d = %s, want %s", page, i, got, want)
			}
		}
		cursor, _ = payload["nextCursor"].(string)
		if (cursor != "") != (page < 2) {
			t.Fatalf("page %d cursor = %q", page, cursor)
		}
	}
	if code, _ := call(t, mux, http.MethodGet, request+"&cursor=invalid", "", nil); code != http.StatusBadRequest {
		t.Fatalf("invalid cursor accepted: %d", code)
	}
}
