package main

import (
	"net/http"
	"testing"
)

func TestTimelinePaginationTotalsAndMetadataOnlySync(t *testing.T) {
	a, mux := testApp(t)
	nowAt := now()
	for _, fixture := range []struct {
		query string
		args  []any
	}{
		{"INSERT INTO users VALUES('paging-owner','paging-owner','Owner','','member',0),('paging-viewer','paging-viewer','Viewer','','member',0),('paging-other','paging-other','Other','','member',0)", nil},
		{"INSERT INTO sessions VALUES('paging-viewer-token','paging-viewer',?),('paging-other-token','paging-other',?)", []any{nowAt + 3600000, nowAt + 3600000}},
		{"INSERT INTO timelines VALUES('paged-timeline','Paged timeline','',0,0)", nil},
		{"INSERT INTO members VALUES('paged-timeline','paging-owner','owner'),('paged-timeline','paging-viewer','viewer')", nil},
		{"INSERT INTO capsules VALUES('regular','paged-timeline','paging-owner','Regular','','2026-12-02',0,'timeline',1),('milestone','paged-timeline','paging-owner','Milestone','','2026-12-01',1,'timeline',2),('private','paged-timeline','paging-owner','Private','','2026-12-01',1,'private',3),('deleted','paged-timeline','paging-owner','Deleted','','2026-12-01',1,'timeline',4)", nil},
		{"INSERT INTO capsule_sync_state(capsule_id,version,deleted_at) VALUES('regular',1,NULL),('milestone',1,NULL),('private',1,NULL),('deleted',1,?)", []any{nowAt}},
		{"INSERT INTO sync_changes(timeline_id,capsule_id,version,kind,payload_json,created_at) VALUES('paged-timeline','regular',1,'upsert','{}',?)", []any{nowAt}},
	} {
		if _, err := a.db.Exec(fixture.query, fixture.args...); err != nil {
			t.Fatal(err)
		}
	}
	const reader = "paging-viewer-token"
	const list = "/api/v1/capsules?timelineId=paged-timeline&limit=1"
	status, first := call(t, mux, http.MethodGet, list, reader, nil)
	if status != http.StatusOK || first["total"] != float64(2) || first["milestoneTotal"] != float64(1) || first["nextOffset"] != float64(1) {
		t.Fatalf("paginated totals status=%d body=%v", status, first)
	}
	status, milestones := call(t, mux, http.MethodGet, list+"&milestones=true", reader, nil)
	if status != http.StatusOK || milestones["total"] != float64(1) || milestones["nextOffset"] != nil {
		t.Fatalf("milestones status=%d body=%v", status, milestones)
	}
	if items, ok := milestones["items"].([]any); !ok || len(items) != 1 || items[0].(map[string]any)["id"] != "milestone" {
		t.Fatalf("milestone listing includes inaccessible capsules: %v", milestones)
	}
	if _, err := a.db.Exec("INSERT INTO capsules VALUES('hidden','paged-timeline','paging-owner','Hidden','','2026-12-03',1,'hidden',5)"); err != nil {
		t.Fatal(err)
	}
	status, mixed := call(t, mux, http.MethodGet, list, reader, nil)
	if status != http.StatusOK || mixed["total"] != float64(3) {
		t.Fatalf("legacy listing changed: status=%d body=%v", status, mixed)
	}
	status, visible := call(t, mux, http.MethodGet, list+"&visible=true", reader, nil)
	visibleItems, ok := visible["items"].([]any)
	if status != http.StatusOK || visible["total"] != float64(2) || visible["milestoneTotal"] != float64(1) ||
		!ok || len(visibleItems) != 1 || visibleItems[0].(map[string]any)["id"] != "regular" {
		t.Fatalf("visible listing status=%d body=%v", status, visible)
	}
	const sync = "/api/v1/sync/changes?timelineId=paged-timeline&since=0&includeEngagement=true&metadataOnly=true"
	status, metadata := call(t, mux, http.MethodGet, sync, reader, nil)
	items, ok := metadata["items"].([]any)
	if status != http.StatusOK || metadata["cursor"] != metadata["latestCursor"] || metadata["cursor"] == float64(0) || !ok || len(items) != 0 || metadata["engagement"] != nil {
		t.Fatalf("unexpected metadata fetch status=%d body=%v", status, metadata)
	}
	if status, _ := call(t, mux, http.MethodGet, sync, "paging-other-token", nil); status != http.StatusForbidden {
		t.Fatalf("metadata accessible outside timeline: %d", status)
	}
}
