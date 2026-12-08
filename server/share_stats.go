package main

import (
	"database/sql"
	"fmt"
	"net/http"
	"strings"
	"time"
)

const shareUniqueVisitorsMigration = `
ALTER TABLE share_visit_events ADD COLUMN visitor_key TEXT NOT NULL DEFAULT '';
CREATE INDEX share_visits_by_created_at ON share_visit_events(created_at);
`

func (a *app) recordShareVisit(w http.ResponseWriter, r *http.Request, token string) {
	if r.Method != http.MethodPost {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	if r.URL.Query().Get("preview") == "1" {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	var in struct {
		EventID string `json:"eventId"`
	}
	if !body(r, &in) || len(in.EventID) < 8 || len(in.EventID) > 100 || strings.ContainsAny(in.EventID, " /\\") {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "访问事件编号无效"})
		return
	}
	var shareID string
	if a.db.QueryRow(`SELECT sh.id FROM shares sh WHERE sh.token=? AND sh.revoked_at IS NULL AND
		(sh.expires_at IS NULL OR sh.expires_at>?) AND EXISTS
		(SELECT 1 FROM share_visible_capsules v WHERE v.share_id=sh.id)`, token, now()).Scan(&shareID) != nil {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	if !a.shareStatisticsEnabled() {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	var shareEnabled int
	if a.db.QueryRow("SELECT stats_enabled FROM shares WHERE id=?", shareID).Scan(&shareEnabled) != nil || shareEnabled == 0 {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	visitor := shareVisitor(r)
	newVisitor := visitor == ""
	if newVisitor {
		visitor = newShareVisitor()
		if visitor == "" {
			jsonOut(w, http.StatusServiceUnavailable, nil)
			return
		}
	}
	currentTime := time.Now()
	current := currentTime.UnixMilli()
	day := currentTime.Format("2006-01-02")
	retention := a.shareStatisticsRetentionDays()
	cutoff := current - int64(time.Duration(retention)*24*time.Hour/time.Millisecond)
	tx, err := a.db.Begin()
	if err != nil {
		jsonOut(w, http.StatusServiceUnavailable, nil)
		return
	}
	defer tx.Rollback()
	if _, err = tx.Exec("DELETE FROM share_visit_events WHERE created_at<?", cutoff); err != nil {
		jsonOut(w, http.StatusServiceUnavailable, nil)
		return
	}
	result, err := tx.Exec(`INSERT OR IGNORE INTO share_visit_events(share_id,event_id,day,created_at,visitor_key)
		SELECT sh.id,?,?,?,? FROM shares sh WHERE sh.id=? AND sh.stats_enabled<>0 AND sh.revoked_at IS NULL
		AND (sh.expires_at IS NULL OR sh.expires_at>?)
		AND COALESCE((SELECT value<>'false' FROM settings WHERE key='share_statistics_enabled'),1)
		AND EXISTS (SELECT 1 FROM share_visible_capsules v WHERE v.share_id=sh.id)`,
		in.EventID, day, current, a.shareVisitorKey(token, visitor), shareID, current)
	if err != nil {
		jsonOut(w, http.StatusServiceUnavailable, nil)
		return
	}
	if err = tx.Commit(); err != nil {
		jsonOut(w, http.StatusServiceUnavailable, nil)
		return
	}
	if inserted, _ := result.RowsAffected(); inserted == 0 {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	if newVisitor {
		a.setShareVisitor(w, r, visitor)
	}
	w.WriteHeader(http.StatusAccepted)
}

func (a *app) shareStatisticsEnabled() bool {
	var value string
	if err := a.db.QueryRow("SELECT value FROM settings WHERE key='share_statistics_enabled'").Scan(&value); err != nil {
		return true
	}
	return value != "false"
}

func (a *app) shareStatistics(w http.ResponseWriter, r *http.Request, u user, shareID string) {
	if err := a.db.QueryRow("SELECT 1 FROM shares sh WHERE sh.id=? AND "+manageableShare, shareID, u.ID, u.ID).Scan(new(int)); err != nil {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	if r.Method == http.MethodPatch {
		var in struct {
			Enabled *bool `json:"enabled"`
		}
		if !body(r, &in) || in.Enabled == nil {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "enabled 必填"})
			return
		}
		if _, err := a.db.Exec("UPDATE shares AS sh SET stats_enabled=? WHERE sh.id=? AND "+manageableShare, boolInt(*in.Enabled), shareID, u.ID, u.ID); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		jsonOut(w, http.StatusOK, map[string]any{"enabled": *in.Enabled})
		return
	}
	if r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	days := 30
	if value := r.URL.Query().Get("days"); value != "" {
		if value == "7" || value == "30" {
			if value == "7" {
				days = 7
			}
		} else {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "days 只能为 7 或 30"})
			return
		}
	}
	retention := a.shareStatisticsRetentionDays()
	currentTime := time.Now()
	retainedAfter := currentTime.Add(-time.Duration(retention) * 24 * time.Hour).UnixMilli()
	periodStart := currentTime.AddDate(0, 0, -days+1).Format("2006-01-02")
	rows, err := a.db.Query(`SELECT day,COUNT(*),COUNT(DISTINCT NULLIF(visitor_key,''))
		FROM share_visit_events WHERE share_id=? AND day>=? AND created_at>=?
		GROUP BY day ORDER BY day`, shareID, periodStart, retainedAfter)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	defer rows.Close()
	items := []map[string]any{}
	total := 0
	for rows.Next() {
		var day string
		var views, uniqueVisitors int
		if err = rows.Scan(&day, &views, &uniqueVisitors); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		total += views
		items = append(items, map[string]any{"day": day, "views": views, "uniqueVisitors": uniqueVisitors})
	}
	if err = rows.Err(); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	var allTime, uniqueVisitors, periodUniqueVisitors int
	var legacyViews bool
	var last sql.NullInt64
	err = a.db.QueryRow(`SELECT COUNT(*),MAX(created_at),COUNT(DISTINCT NULLIF(visitor_key,'')),
		COUNT(DISTINCT CASE WHEN day>=? THEN NULLIF(visitor_key,'') END),COUNT(*)>COUNT(NULLIF(visitor_key,''))
		FROM share_visit_events WHERE share_id=? AND created_at>=?`, periodStart, shareID, retainedAfter).
		Scan(&allTime, &last, &uniqueVisitors, &periodUniqueVisitors, &legacyViews)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	var enabled bool
	var likes int
	err = a.db.QueryRow(`SELECT sh.stats_enabled AND
		COALESCE((SELECT value<>'false' FROM settings WHERE key='share_statistics_enabled'),1),
		(SELECT COUNT(*) FROM share_guest_likes l JOIN share_visible_capsules v
		 ON v.share_id=l.share_id AND v.capsule_id=l.capsule_id WHERE l.share_id=sh.id)
		FROM shares sh WHERE sh.id=? AND `+manageableShare, shareID, u.ID, u.ID).Scan(&enabled, &likes)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	var recent any
	if last.Valid {
		recent = last.Int64
	}
	jsonOut(w, http.StatusOK, map[string]any{
		"enabled": enabled, "total": allTime, "periodTotal": total, "lastVisitAt": recent,
		"days": items, "rangeDays": days, "retentionDays": retention,
		"uniqueVisitors": uniqueVisitors, "periodUniqueVisitors": periodUniqueVisitors,
		"legacyViewsWithoutVisitor": legacyViews, "likes": likes,
	})
}

func (a *app) shareStatisticsRetentionDays() int {
	var value string
	if a.db.QueryRow("SELECT value FROM settings WHERE key='share_statistics_retention_days'").Scan(&value) != nil {
		return 90
	}
	var days int
	if _, err := fmt.Sscan(value, &days); err != nil || days < 1 || days > 90 {
		return 90
	}
	return days
}

func (a *app) adminShareStatisticsSettings(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.requireInstanceAdmin(w, r); !ok {
		return
	}
	if r.Method == http.MethodGet {
		jsonOut(w, http.StatusOK, map[string]any{"enabled": a.shareStatisticsEnabled(), "retentionDays": a.shareStatisticsRetentionDays()})
		return
	}
	if r.Method != http.MethodPut {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var in struct {
		Enabled       *bool `json:"enabled"`
		RetentionDays int   `json:"retentionDays"`
	}
	if !body(r, &in) || in.Enabled == nil || in.RetentionDays < 1 || in.RetentionDays > 90 {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "enabled 必填，保留期须为 1 至 90 天"})
		return
	}
	enabled := "false"
	if *in.Enabled {
		enabled = "true"
	}
	_, err := a.db.Exec("INSERT INTO settings(key,value,updated_at) VALUES('share_statistics_enabled',?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value,updated_at=excluded.updated_at", enabled, now())
	if err == nil {
		_, err = a.db.Exec("INSERT INTO settings(key,value,updated_at) VALUES('share_statistics_retention_days',?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value,updated_at=excluded.updated_at", fmt.Sprint(in.RetentionDays), now())
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	cutoff := now() - int64(time.Duration(in.RetentionDays)*24*time.Hour/time.Millisecond)
	if _, err = a.db.Exec("DELETE FROM share_visit_events WHERE created_at<?", cutoff); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	jsonOut(w, http.StatusOK, map[string]any{"enabled": *in.Enabled, "retentionDays": in.RetentionDays})
}
