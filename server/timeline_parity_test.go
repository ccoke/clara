package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestTimelineWithoutExplicitStartKeepsCreationDateAndRole(t *testing.T) {
	a, mux := testApp(t)
	if _, err := a.db.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", "owner", "owner", "Owner", "", "member", now()); err != nil {
		t.Fatal(err)
	}
	const createdAt int64 = 1769817600000
	if _, err := a.db.Exec("INSERT INTO timelines VALUES(?,?,?,?,?)", "legacy", "Legacy", nil, 0, createdAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO members VALUES(?,?,?)", "legacy", "owner", "owner"); err != nil {
		t.Fatal(err)
	}
	token, err := a.createSession("owner")
	if err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodGet, "/api/v1/timelines", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	res := httptest.NewRecorder()
	mux.ServeHTTP(res, req)

	var timelines []timeline
	if res.Code != http.StatusOK || json.Unmarshal(res.Body.Bytes(), &timelines) != nil || len(timelines) != 1 {
		t.Fatalf("unexpected timeline response status=%d, body=%s", res.Code, res.Body.String())
	}
	item := timelines[0]
	if item.StartDate != nil || item.CreatedAt != createdAt || item.Role != "owner" {
		t.Fatalf("timeline lost its creation date or owner role: %+v", item)
	}
}
