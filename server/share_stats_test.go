package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestShareStatisticsCountBrowsersAndGuestLikes(t *testing.T) {
	a, mux := testApp(t)
	for _, query := range []string{
		"INSERT INTO users VALUES('owner','owner','Owner','','member',0)",
		"INSERT INTO timelines VALUES('family','Family','',0,0)",
		"INSERT INTO members VALUES('family','owner','owner')",
		"INSERT INTO capsules VALUES('selected','family','owner','Selected','','2026-01-01',1,'timeline',0)",
		"INSERT INTO capsule_sync_state(capsule_id) VALUES('selected')",
		"INSERT INTO shares(id,timeline_id,token,created_at,creator_id) VALUES('share-1','family','token-1',0,'owner'),('share-2','family','token-2',0,'owner')",
		"INSERT INTO share_items VALUES('share-1','selected'),('share-2','selected')",
	} {
		if _, err := a.db.Exec(query); err != nil {
			t.Fatal(err)
		}
	}
	owner, err := a.createSession("owner")
	if err != nil {
		t.Fatal(err)
	}
	yesterday := time.Now().AddDate(0, 0, -1)
	if _, err := a.db.Exec(`INSERT INTO share_visit_events(share_id,event_id,day,created_at)
		VALUES('share-1','legacy-event',?,?)`, yesterday.Format("2006-01-02"), yesterday.UnixMilli()); err != nil {
		t.Fatal(err)
	}

	request := func(method, path string, cookie *http.Cookie, payload string) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(payload))
		req.Header.Set("Content-Type", "application/json")
		if cookie != nil {
			req.AddCookie(cookie)
		}
		res := httptest.NewRecorder()
		mux.ServeHTTP(res, req)
		return res
	}
	visit := func(event string, browser *http.Cookie, preview bool, status int) *http.Cookie {
		t.Helper()
		path := "/s/token-1/visit"
		if preview {
			path += "?preview=1"
		}
		res := request(http.MethodPost, path, browser, `{"eventId":"`+event+`"}`)
		if res.Code != status {
			t.Fatalf("visit %s: got status %d, want %d", event, res.Code, status)
		}
		for _, cookie := range res.Result().Cookies() {
			if cookie.Name == shareGuestCookieName {
				return cookie
			}
		}
		return nil
	}
	if cookie := visit("preview-visit", nil, true, http.StatusNoContent); cookie != nil {
		t.Fatal("preview visit created visitor cookie")
	}
	firstBrowser := visit("opening-001", nil, false, http.StatusAccepted)
	if firstBrowser == nil {
		t.Fatal("legacy visitor didn't receive a browser identity")
	}
	secondBrowser := visit("opening-002", nil, false, http.StatusAccepted)
	if secondBrowser == nil || secondBrowser.Value == firstBrowser.Value {
		t.Fatal("two browsers should have different identities")
	}
	visit("opening-003", firstBrowser, false, http.StatusAccepted)
	visit("opening-003", firstBrowser, false, http.StatusNoContent)

	// Simulate a return visit from the first browser spanning two daily rows.
	if _, err := a.db.Exec("UPDATE share_visit_events SET day=?,created_at=? WHERE event_id='opening-001'",
		yesterday.Format("2006-01-02"), yesterday.UnixMilli()); err != nil {
		t.Fatal(err)
	}
	var key string
	if err := a.db.QueryRow("SELECT visitor_key FROM share_visit_events WHERE event_id='opening-003'").Scan(&key); err != nil ||
		key == firstBrowser.Value || key != a.shareVisitorKey("token-1", firstBrowser.Value) {
		t.Fatal("visit should use a share-scoped hash")
	}
	for _, path := range []string{"/s/token-1/capsules/selected/like", "/s/token-2/capsules/selected/like"} {
		if res := request(http.MethodPut, path, firstBrowser, ""); res.Code != http.StatusOK {
			t.Fatalf("like returned %d", res.Code)
		}
	}
	verify := func(expectedLikes float64) {
		t.Helper()
		code, stats := call(t, mux, http.MethodGet, "/api/v1/shares/share-1/stats?days=7", owner, nil)
		if code != http.StatusOK || stats["total"] != float64(4) || stats["periodTotal"] != float64(4) ||
			stats["uniqueVisitors"] != float64(2) || stats["periodUniqueVisitors"] != float64(2) ||
			stats["legacyViewsWithoutVisitor"] != true || stats["likes"] != expectedLikes {
			body, _ := json.Marshal(stats)
			t.Fatalf("unexpected statistics: %d %s", code, body)
		}
		rows := stats["days"].([]any)
		if len(rows) != 2 || rows[0].(map[string]any)["uniqueVisitors"] != float64(1) ||
			rows[1].(map[string]any)["uniqueVisitors"] != float64(2) {
			t.Fatalf("unexpected daily stats: %v", rows)
		}
	}
	verify(1)
	if res := request(http.MethodDelete, "/s/token-1/capsules/selected/like", firstBrowser, ""); res.Code != http.StatusOK {
		t.Fatalf("unlike returned %d", res.Code)
	}
	verify(0)
}
