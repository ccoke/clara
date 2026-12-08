package main

import (
	"net/http"
	"testing"
)

func TestCapsuleLocationEditAndRecentVisibleRecords(t *testing.T) {
	a, mux := testApp(t)
	code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{
		"login": "owner", "password": "secret12",
	})
	if code != http.StatusCreated {
		t.Fatalf("setup=%d", code)
	}
	_, auth := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{
		"login": "owner", "password": "secret12", "client": "app",
	})
	token := auth["token"].(string)
	_, timeline := call(t, mux, "POST", "/api/v1/timelines", token, map[string]string{"name": "地点测试"})
	tid := timeline["id"].(string)
	var homeID string
	for i, label := range []string{"超出七条", "31.2, 121.4", "公园", "", "", "", "", "公园", "家里", "私人地点"} {
		var location any
		if label != "" {
			location = map[string]string{"label": label}
		}
		visibility := "timeline"
		if label == "私人地点" {
			visibility = "private"
		}
		status, capsule := call(t, mux, "POST", "/api/v1/capsules", token, map[string]any{
			"title": "回忆", "eventDate": "2026-01-01", "timelineId": tid,
			"location": location, "visibility": visibility,
		})
		if status != http.StatusCreated {
			t.Fatalf("capsule=%d %v", status, capsule)
		}
		if label == "家里" {
			homeID = capsule["id"].(string)
		}
		if _, err := a.db.Exec("UPDATE capsules SET created_at=? WHERE id=?", i+1, capsule["id"]); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := a.db.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", "viewer", "viewer", "Viewer", "", "member", now()); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO sessions VALUES(?,?,?)", "viewer-session", "viewer", now()+3600000); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO members VALUES(?,?,?)", tid, "viewer", "viewer"); err != nil {
		t.Fatal(err)
	}
	path := "/api/v1/timelines/" + tid + "/recent-locations"
	code, recent := call(t, mux, "GET", path, "viewer-session", nil)
	items := recent["items"].([]any)
	if code != http.StatusOK || len(items) != 2 ||
		items[0].(map[string]any)["label"] != "家里" || items[1].(map[string]any)["label"] != "公园" {
		t.Fatalf("recent visible and deduplicated locations=%d %v", code, recent)
	}
	code, recent = call(t, mux, "GET", path+"?addressesOnly=1&excludeCapsuleId="+homeID, "viewer-session", nil)
	items = recent["items"].([]any)
	if code != http.StatusOK || len(items) != 2 ||
		items[0].(map[string]any)["label"] != "公园" || items[1].(map[string]any)["label"] != "超出七条" {
		t.Fatalf("recent addresses from other visible capsules=%d %v", code, recent)
	}

	const syncPath = "/api/v1/sync/operations"
	fields := map[string]any{"title": "定位胶囊", "eventDate": "2026-11-30", "location": map[string]any{
		"label": "车站", "latitude": 31.2, "longitude": 121.4,
	}}
	op := map[string]any{
		"operationId": "create-location", "kind": "save_capsule", "timelineId": tid,
		"capsuleId": "location-capsule", "baseVersion": 0, "capsule": fields,
	}
	if code, response := call(t, mux, "POST", syncPath, token, op); code != http.StatusOK {
		t.Fatalf("create=%d %v", code, response)
	}
	const detail = "/api/v1/capsules/location-capsule"
	if code, response := call(t, mux, "GET", detail, token, nil); code != http.StatusOK ||
		response["location"].(map[string]any)["latitude"] != 31.2 {
		t.Fatalf("read=%d %v", code, response)
	}
	op["operationId"], op["baseVersion"] = "edit-location", 1
	fields["location"] = map[string]any{"label": "新车站"}
	if code, response := call(t, mux, "POST", syncPath, token, op); code != http.StatusOK {
		t.Fatalf("edit=%d %v", code, response)
	}
	op["operationId"], op["baseVersion"] = "legacy-edit", 2
	delete(fields, "location")
	if code, response := call(t, mux, "POST", syncPath, token, op); code != http.StatusOK {
		t.Fatalf("old client editing other fields=%d %v", code, response)
	}
	if _, response := call(t, mux, "GET", detail, token, nil); response["location"].(map[string]any)["label"] != "新车站" {
		t.Fatalf("old client removed the existing location: %v", response)
	}
	op["operationId"], op["baseVersion"], op["clearLocation"] = "remove-location", 3, true
	if code, response := call(t, mux, "POST", syncPath, token, op); code != http.StatusOK {
		t.Fatalf("remove=%d %v", code, response)
	}
	if _, response := call(t, mux, "GET", detail, token, nil); response["location"] != nil {
		t.Fatalf("location still present: %v", response)
	}
}

func TestLikeToggleReturnsAccountSpecificState(t *testing.T) {
	a, mux := testApp(t)
	a.db.Exec("INSERT INTO users VALUES('guest','guest','Guest','','member',0),('owner','owner','Owner','','member',0)")
	a.db.Exec("INSERT INTO sessions VALUES('guest-session','guest',?),('owner-session','owner',?)", now()+3600000, now()+3600000)
	a.db.Exec("INSERT INTO timelines VALUES('family','Family','',0,0)")
	a.db.Exec("INSERT INTO members VALUES('family','guest','viewer'),('family','owner','owner')")
	a.db.Exec("INSERT INTO capsules VALUES('cap','family','owner','Memory','','2026-11-30',0,'timeline',0)")
	a.db.Exec("INSERT INTO capsule_sync_state(capsule_id,version) VALUES('cap',1)")

	const detail = "/api/v1/capsules/cap"
	for _, method := range []string{"PUT", "PUT", "DELETE", "DELETE"} {
		expected := method == "PUT"
		code, result := call(t, mux, method, detail+"/like", "guest-session", nil)
		if code != http.StatusOK || result["likedByMe"] != expected {
			t.Fatalf("%s like=%d %v", method, code, result)
		}
		count := float64(0)
		if expected {
			count = 1
		}
		for _, token := range []string{"guest-session", "owner-session"} {
			code, detail := call(t, mux, "GET", detail, token, nil)
			if code != http.StatusOK || detail["likes"] != count ||
				detail["likedByMe"] != (expected && token == "guest-session") {
				t.Fatalf("details for %s=%d %v", token, code, detail)
			}
		}
	}
}
