package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

func (a *app) resolveCapsuleAddress(w http.ResponseWriter, r *http.Request, timelineID, userID string) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	role := a.memberRole(userID, timelineID)
	if role != "owner" && role != "editor" {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	w.Header().Set("Cache-Control", "private, no-store")
	var point capsuleLocation
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024)).Decode(&point) != nil ||
		!point.validate() || point.Latitude == nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	key := strings.TrimSpace(os.Getenv("CLARA_AMAP_WEB_KEY"))
	if key == "" {
		jsonOut(w, http.StatusOK, map[string]string{"label": ""})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 6*time.Second)
	defer cancel()
	read := func(path string, query url.Values, result any) bool {
		query.Set("key", key)
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://restapi.amap.com"+path+"?"+query.Encode(), nil)
		if err != nil {
			return false
		}
		// Keep the service key and coordinates on the configured provider.
		client := http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		response, err := client.Do(request)
		if err != nil {
			return false
		}
		defer response.Body.Close()
		return response.StatusCode == http.StatusOK && json.NewDecoder(response.Body).Decode(result) == nil
	}
	var converted struct {
		Status, Locations string
	}
	var address struct {
		Status    string
		Regeocode struct {
			Label string `json:"formatted_address"`
		}
	}
	coordinates := fmt.Sprintf("%.6f,%.6f", *point.Longitude, *point.Latitude)
	if read("/v3/assistant/coordinate/convert", url.Values{"locations": {coordinates}, "coordsys": {"gps"}}, &converted) &&
		converted.Status == "1" && converted.Locations != "" &&
		read("/v3/geocode/regeo", url.Values{"location": {converted.Locations}}, &address) && address.Status == "1" {
		point.Label = address.Regeocode.Label
	} else {
		point.Label = ""
	}
	if !point.validate() {
		point.Label = ""
	}
	jsonOut(w, http.StatusOK, map[string]string{"label": point.Label})
}

type capsuleLocation struct {
	Label     string   `json:"label"`
	Latitude  *float64 `json:"latitude,omitempty"`
	Longitude *float64 `json:"longitude,omitempty"`
}

var coordinateLocationLabel = regexp.MustCompile(`^[-+]?\d+(?:\.\d+)?\s*[,，]\s*[-+]?\d+(?:\.\d+)?$`)

func (l *capsuleLocation) validate() bool {
	if l == nil {
		return true
	}
	l.Label = strings.TrimSpace(l.Label)
	if utf8.RuneCountInString(l.Label) > 120 ||
		(l.Latitude == nil) != (l.Longitude == nil) {
		return false
	}
	if l.Latitude == nil {
		return l.Label != ""
	}
	return math.Abs(*l.Latitude) <= 90 && math.Abs(*l.Longitude) <= 180
}

func decodeCapsuleLocation(raw string) *capsuleLocation {
	var l capsuleLocation
	if raw == "" || json.Unmarshal([]byte(raw), &l) != nil || !l.validate() {
		return nil
	}
	return &l
}

func (l capsuleLocation) key() string {
	if l.Latitude != nil {
		return fmt.Sprintf("%.0f,%.0f", math.Round(*l.Latitude*10000)+0, math.Round(*l.Longitude*10000)+0)
	}
	return strings.ToLower(strings.Join(strings.Fields(l.Label), " "))
}

func writeCapsuleLocation(tx *sql.Tx, capsuleID string, l *capsuleLocation) error {
	if l == nil {
		_, err := tx.Exec("DELETE FROM capsule_locations WHERE capsule_id=?", capsuleID)
		return err
	}
	_, err := tx.Exec(`INSERT INTO capsule_locations(capsule_id,location_json) VALUES(?,?)
		ON CONFLICT(capsule_id) DO UPDATE SET location_json=excluded.location_json`, capsuleID, mustJSON(l))
	return err
}

func (a *app) recentCapsuleLocations(w http.ResponseWriter, r *http.Request, timelineID, userID string) {
	if r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	if a.memberRole(userID, timelineID) == "" {
		jsonOut(w, http.StatusForbidden, nil)
		return
	}
	w.Header().Set("Cache-Control", "private, no-store")
	addressesOnly := r.URL.Query().Get("addressesOnly") == "1"
	excludedID := ""
	limit := 7
	if addressesOnly {
		excludedID = r.URL.Query().Get("excludeCapsuleId")
		limit = -1 // Count usable, distinct addresses rather than capsules.
	}
	rows, err := a.db.Query(`SELECT coalesce(l.location_json,'')
		FROM capsules c
		JOIN members m ON m.timeline_id=c.timeline_id AND m.user_id=?
		JOIN capsule_sync_state s ON s.capsule_id=c.id AND s.deleted_at IS NULL
		LEFT JOIN capsule_locations l ON l.capsule_id=c.id
		WHERE c.timeline_id=? AND (c.visibility<>'private' OR c.author_id=?) AND c.id<>?
		  AND (?=0 OR l.capsule_id IS NOT NULL)
		ORDER BY c.created_at DESC,c.id DESC LIMIT ?`, userID, timelineID, userID, excludedID, addressesOnly, limit)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	defer rows.Close()
	items := []*capsuleLocation{}
	seen := make(map[string]bool)
	for rows.Next() {
		var raw string
		if err := rows.Scan(&raw); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		l := decodeCapsuleLocation(raw)
		if addressesOnly {
			if l == nil || l.Label == "" || coordinateLocationLabel.MatchString(l.Label) {
				continue
			}
			l = &capsuleLocation{Label: l.Label}
		}
		if l != nil && !seen[l.key()] {
			items = append(items, l)
			seen[l.key()] = true
			if len(items) == 7 {
				break
			}
		}
	}
	if rows.Err() != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	jsonOut(w, http.StatusOK, map[string]any{"items": items})
}

func readCapsuleLocation(q interface{ QueryRow(string, ...any) *sql.Row }, capsuleID string) (*capsuleLocation, error) {
	var raw string
	err := q.QueryRow("SELECT location_json FROM capsule_locations WHERE capsule_id=?", capsuleID).Scan(&raw)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	return decodeCapsuleLocation(raw), err
}
