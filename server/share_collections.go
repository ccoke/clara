package main

import (
	"crypto/rand"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const shareCollectionsMigration = `
ALTER TABLE shares ADD COLUMN name TEXT NOT NULL DEFAULT '';
ALTER TABLE shares ADD COLUMN creator_id TEXT NOT NULL DEFAULT '';
ALTER TABLE shares ADD COLUMN revoked_at INTEGER;
WITH legacy_names AS (
	SELECT sh.id,t.name,COUNT(*) OVER (PARTITION BY sh.timeline_id) AS total,
		ROW_NUMBER() OVER (PARTITION BY sh.timeline_id ORDER BY sh.created_at,sh.id) AS sequence
	FROM shares sh JOIN timelines t ON t.id=sh.timeline_id
)
UPDATE shares SET name=(
	SELECT CASE total WHEN 1 THEN name ELSE name||' · 合集 '||sequence END FROM legacy_names WHERE id=shares.id
) WHERE id IN (SELECT id FROM legacy_names);
CREATE INDEX shares_by_creator ON shares(creator_id,created_at);
CREATE INDEX share_items_by_capsule ON share_items(capsule_id);
CREATE VIEW share_visible_capsules AS
	SELECT sh.id AS share_id,c.id AS capsule_id
	FROM shares sh
	JOIN share_items si ON si.share_id=sh.id
	JOIN capsules c ON c.id=si.capsule_id
	JOIN capsule_sync_state state ON state.capsule_id=c.id
	JOIN timelines source ON source.id=c.timeline_id
	WHERE state.deleted_at IS NULL AND c.visibility<>'private' AND source.archived=0
	AND (
		(sh.creator_id='' AND EXISTS (SELECT 1 FROM timelines t WHERE t.id=sh.timeline_id AND t.archived=0))
		OR EXISTS (
			SELECT 1 FROM members m WHERE m.user_id=sh.creator_id AND m.timeline_id=c.timeline_id
			AND (m.role='owner' OR (m.role='editor' AND c.author_id=m.user_id))
		)
	);
`

type shareQuery interface {
	Query(string, ...any) (*sql.Rows, error)
	QueryRow(string, ...any) *sql.Row
}

type shareCapsule struct {
	ID           string   `json:"id"`
	Title        string   `json:"title"`
	TimelineID   string   `json:"timelineId"`
	TimelineName string   `json:"timelineName"`
	EventDate    string   `json:"eventDate"`
	MediaIDs     []string `json:"mediaIds"`
}

type shareTimeline struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

type shareCollection struct {
	ID              string          `json:"id"`
	Name            string          `json:"name"`
	TimelineID      string          `json:"timelineId"`
	Token           string          `json:"token"`
	URL             string          `json:"url"`
	OriginScope     string          `json:"originScope"`
	Status          string          `json:"status"`
	CreatedAt       int64           `json:"createdAt"`
	ExpiresAt       *int64          `json:"expiresAt"`
	RevokedAt       *int64          `json:"revokedAt"`
	StatsEnabled    bool            `json:"statsEnabled"`
	Views           int             `json:"views"`
	LastVisitAt     *int64          `json:"lastVisitAt"`
	CapsuleCount    int             `json:"capsuleCount"`
	CapsuleIDs      []string        `json:"capsuleIds"`
	SourceTimelines []shareTimeline `json:"sourceTimelines"`
}

type shareDetail struct {
	shareCollection
	Capsules        []shareCapsule      `json:"capsules"`
	MediaSelections map[string][]string `json:"mediaSelections"`
}

const manageableShare = `(sh.creator_id=? OR (sh.creator_id='' AND EXISTS
	(SELECT 1 FROM members m WHERE m.timeline_id=sh.timeline_id AND m.user_id=? AND m.role='owner')))`
const shareNameSQL = `COALESCE(NULLIF(sh.name,''),t.name,'分享合集')`

func readShareCapsules(rows *sql.Rows) ([]shareCapsule, error) {
	defer rows.Close()
	items := []shareCapsule{}
	for rows.Next() {
		var c shareCapsule
		var raw string
		if err := rows.Scan(&c.ID, &c.Title, &c.TimelineID, &c.TimelineName, &c.EventDate, &raw); err != nil {
			return nil, err
		}
		if err := json.Unmarshal([]byte(raw), &c.MediaIDs); err != nil {
			return nil, err
		}
		items = append(items, c)
	}
	return items, rows.Err()
}

const shareEligibleFrom = ` FROM capsules c JOIN capsule_sync_state state ON state.capsule_id=c.id
	JOIN timelines t ON t.id=c.timeline_id JOIN members m ON m.timeline_id=t.id
	WHERE m.user_id=? AND (m.role='owner' OR (m.role='editor' AND c.author_id=m.user_id))
	AND t.archived=0 AND state.deleted_at IS NULL AND c.visibility<>'private'`

func shareEligible(q shareQuery, userID, capsuleID string) bool {
	return q.QueryRow(`SELECT 1`+shareEligibleFrom+` AND c.id=?`, userID, capsuleID).Scan(new(int)) == nil
}

func (a *app) sharingOrigin(r *http.Request) (origin, scope string) {
	origin = a.publicOrigin()
	configured := origin != ""
	if !configured {
		scheme := "http"
		if r.TLS != nil {
			scheme = "https"
		}
		origin = scheme + "://" + r.Host
	}
	u, err := url.ParseRequestURI(origin)
	if err != nil || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" ||
		(u.Path != "" && u.Path != "/") || (u.Scheme != "http" && u.Scheme != "https") {
		return "", "unconfigured"
	}
	host := strings.ToLower(strings.TrimSuffix(u.Hostname(), "."))
	ip := net.ParseIP(host)
	switch {
	case ip != nil && (ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsUnspecified() ||
		(ip.To4() != nil && ip.To4()[0] == 100 && ip.To4()[1]&192 == 64)):
		scope = "lan"
	case ip == nil && (!strings.Contains(host, ".") || strings.HasSuffix(host, ".local") ||
		strings.HasSuffix(host, ".internal") || strings.HasSuffix(host, ".lan") || strings.HasSuffix(host, ".home.arpa")):
		scope = "lan"
	case configured && u.Scheme == "https":
		scope = "public"
	default:
		scope = "unconfigured"
	}
	return strings.TrimRight(origin, "/"), scope
}

func (a *app) readShares(q shareQuery, r *http.Request, userID, shareID string) ([]shareDetail, error) {
	origin, scope := a.sharingOrigin(r)
	args := []any{userID, userID}
	filter := ""
	if shareID != "" {
		filter = " AND sh.id=?"
		args = append(args, shareID)
	}
	rows, err := q.Query(`SELECT sh.id,`+shareNameSQL+`,sh.timeline_id,sh.token,
		sh.created_at,sh.expires_at,sh.revoked_at,sh.stats_enabled,
		(SELECT count(*) FROM share_visit_events v WHERE v.share_id=sh.id),
		(SELECT max(created_at) FROM share_visit_events v WHERE v.share_id=sh.id)
		FROM shares sh LEFT JOIN timelines t ON t.id=sh.timeline_id
		WHERE `+manageableShare+filter+` ORDER BY sh.created_at DESC,sh.id`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := []shareDetail{}
	index := map[string]int{}
	for rows.Next() {
		var sh shareDetail
		if err := rows.Scan(&sh.ID, &sh.Name, &sh.TimelineID, &sh.Token, &sh.CreatedAt,
			&sh.ExpiresAt, &sh.RevokedAt, &sh.StatsEnabled, &sh.Views, &sh.LastVisitAt); err != nil {
			return nil, err
		}
		sh.OriginScope = scope
		sh.Status = "active"
		switch {
		case sh.RevokedAt != nil:
			sh.Status = "revoked"
		case sh.ExpiresAt != nil && *sh.ExpiresAt <= now():
			sh.Status = "expired"
		}
		if origin != "" {
			sh.URL = origin + "/s/" + sh.Token
		}
		sh.Capsules = []shareCapsule{}
		sh.MediaSelections = map[string][]string{}
		sh.CapsuleIDs = []string{}
		sh.SourceTimelines = []shareTimeline{}
		index[sh.ID] = len(items)
		items = append(items, sh)
	}
	if err := rows.Err(); err != nil || len(items) == 0 {
		return items, err
	}
	mediaDetail, selectionJoin := "", ""
	if shareID != "" {
		mediaDetail = `,` + shareCapsuleMediaSQL + `,CASE WHEN r.share_id IS NOT NULL THEN (
			SELECT json_group_array(media_id) FROM (
				SELECT sm.media_id FROM share_visible_media sm WHERE sm.share_id=sh.id AND sm.capsule_id=c.id
				ORDER BY sm.position,sm.media_id
			)) END`
		selectionJoin = ` LEFT JOIN share_media_selections r ON r.share_id=sh.id AND r.capsule_id=c.id `
	}
	rows, err = q.Query(`SELECT sh.id,c.id,c.title,t.id,t.name,c.event_date`+mediaDetail+`
		FROM shares sh JOIN share_visible_capsules v ON v.share_id=sh.id
		JOIN capsules c ON c.id=v.capsule_id JOIN timelines t ON t.id=c.timeline_id`+selectionJoin+`
		WHERE `+manageableShare+filter+` ORDER BY t.name,t.id,c.event_date DESC,c.id`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var sid string
		var c shareCapsule
		var media string
		var selection sql.NullString
		fields := []any{&sid, &c.ID, &c.Title, &c.TimelineID, &c.TimelineName, &c.EventDate}
		if shareID != "" {
			fields = append(fields, &media, &selection)
		}
		if err := rows.Scan(fields...); err != nil {
			return nil, err
		}
		i, ok := index[sid]
		if !ok {
			continue
		}
		sh := &items[i]
		if shareID != "" {
			if err := json.Unmarshal([]byte(media), &c.MediaIDs); err != nil {
				return nil, err
			}
			if selection.Valid {
				var selected []string
				if err := json.Unmarshal([]byte(selection.String), &selected); err != nil {
					return nil, err
				}
				sh.MediaSelections[c.ID] = selected
			}
		}
		sh.CapsuleCount++
		sh.CapsuleIDs = append(sh.CapsuleIDs, c.ID)
		sh.Capsules = append(sh.Capsules, c)
		if n := len(sh.SourceTimelines); n == 0 || sh.SourceTimelines[n-1].ID != c.TimelineID {
			sh.SourceTimelines = append(sh.SourceTimelines, shareTimeline{ID: c.TimelineID, Name: c.TimelineName})
		}
	}
	return items, rows.Err()
}

func (a *app) writeShareDetail(w http.ResponseWriter, r *http.Request, userID, shareID string, status int) {
	items, err := a.readShares(a.db, r, userID, shareID)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if len(items) == 0 {
		jsonOut(w, http.StatusNotFound, map[string]string{"error": "分享合集不存在"})
		return
	}
	jsonOut(w, status, items[0])
}

func (a *app) shares(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, nil)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	path := strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/shares"), "/")
	if path == "" {
		switch r.Method {
		case http.MethodGet:
			items, err := a.readShares(a.db, r, u.ID, "")
			if err != nil {
				jsonOut(w, http.StatusInternalServerError, nil)
				return
			}
			list := make([]shareCollection, 0, len(items))
			for _, item := range items {
				list = append(list, item.shareCollection)
			}
			jsonOut(w, http.StatusOK, list)
		case http.MethodPost:
			a.createShare(w, r, u.ID)
		default:
			jsonOut(w, http.StatusMethodNotAllowed, nil)
		}
		return
	}
	if path == "options" && r.Method == http.MethodGet {
		jsonOut(w, http.StatusOK, map[string]bool{"permanent": true, "generatePassword": true})
		return
	}
	if path == "eligible" && r.Method == http.MethodGet {
		rows, err := a.db.Query(`SELECT c.id,c.title,t.id,t.name,c.event_date,`+shareCapsuleMediaSQL+shareEligibleFrom+
			` ORDER BY t.name,t.id,c.event_date DESC,c.id`, u.ID)
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		items, err := readShareCapsules(rows)
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		jsonOut(w, http.StatusOK, items)
		return
	}
	shareID, action, _ := strings.Cut(path, "/")
	switch {
	case action == "stats":
		a.shareStatistics(w, r, u, shareID)
	case action == "renew" && r.Method == http.MethodPost:
		a.updateShare(w, r, u.ID, shareID, action)
	case action == "" && r.Method == http.MethodGet:
		a.writeShareDetail(w, r, u.ID, shareID, http.StatusOK)
	case action == "" && (r.Method == http.MethodPatch || r.Method == http.MethodDelete):
		a.updateShare(w, r, u.ID, shareID, action)
	default:
		jsonOut(w, http.StatusMethodNotAllowed, nil)
	}
}

func shareExpiry(days *int) (*int64, bool) {
	duration := 30
	if days != nil {
		duration = *days
	}
	if duration == 0 {
		return nil, true
	}
	if duration < 1 || duration > 365 {
		return nil, false
	}
	expiry := now() + int64(duration)*24*time.Hour.Milliseconds()
	return &expiry, true
}

func shareWriteError(w http.ResponseWriter, err error) {
	if errors.Is(err, errShareSelectionMedia) {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	if errors.Is(err, errShareSelectionCapsule) {
		jsonOut(w, http.StatusForbidden, map[string]string{"error": err.Error()})
		return
	}
	if strings.Contains(err.Error(), "SQLITE_BUSY") {
		jsonOut(w, http.StatusConflict, map[string]string{"error": "分享合集正在更新，请刷新后重试"})
		return
	}
	jsonOut(w, http.StatusInternalServerError, nil)
}

func (a *app) createShare(w http.ResponseWriter, r *http.Request, userID string) {
	var in struct {
		Name             *string             `json:"name"`
		TimelineID       string              `json:"timelineId"`
		CapsuleIDs       []string            `json:"capsuleIds"`
		Create           bool                `json:"create"`
		ExpiresInDays    *int                `json:"expiresInDays"`
		GeneratePassword bool                `json:"generatePassword"`
		MediaSelections  map[string][]string `json:"mediaSelections"`
	}
	if !body(r, &in) {
		jsonOut(w, http.StatusBadRequest, nil)
		return
	}
	capsuleIDs := uniqueStrings(in.CapsuleIDs)
	if len(capsuleIDs) == 0 {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "请选择至少一个胶囊"})
		return
	}
	var name, creator string
	if in.Name != nil {
		name = strings.TrimSpace(*in.Name)
		if name == "" || utf8.RuneCountInString(name) > 80 || in.TimelineID != "" {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "合集名称须为 1 至 80 个字符"})
			return
		}
		creator = userID
	} else if in.TimelineID == "" {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "请输入合集名称"})
		return
	}
	expiresAt, valid := shareExpiry(in.ExpiresInDays)
	if !valid {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "有效期须为永久或 1 至 365 天"})
		return
	}
	tx, err := a.db.Begin()
	if err != nil {
		shareWriteError(w, err)
		return
	}
	defer tx.Rollback()
	if creator == "" && tx.QueryRow(`SELECT 1 FROM members m JOIN timelines t ON t.id=m.timeline_id
		WHERE m.timeline_id=? AND m.user_id=? AND m.role='owner' AND t.archived=0`,
		in.TimelineID, userID).Scan(new(int)) != nil {
		jsonOut(w, http.StatusForbidden, nil)
		return
	}
	for _, cid := range capsuleIDs {
		if !shareEligible(tx, userID, cid) {
			jsonOut(w, http.StatusForbidden, map[string]string{"error": "所选胶囊中有不可分享的内容"})
			return
		}
	}
	sid := id("shr")
	status := http.StatusCreated
	if creator != "" || in.Create {
		token := id("share")
		if in.GeneratePassword {
			var password [16]byte
			if _, err := rand.Read(password[:]); err != nil {
				shareWriteError(w, err)
				return
			}
			// Guest routes authenticate the complete token, including the password suffix.
			token += "." + base64.RawURLEncoding.EncodeToString(password[:])
		}
		_, err = tx.Exec(`INSERT INTO shares(id,timeline_id,token,created_at,expires_at,name,creator_id)
			VALUES(?,?,?,?,?,?,?)`, sid, in.TimelineID, token, now(), expiresAt, name, creator)
	} else {
		status = http.StatusOK
		err = tx.QueryRow(`SELECT id FROM shares WHERE timeline_id=? AND creator_id='' AND revoked_at IS NULL
			AND (expires_at IS NULL OR expires_at>?) ORDER BY created_at DESC,id LIMIT 1`, in.TimelineID, now()).Scan(&sid)
		if errors.Is(err, sql.ErrNoRows) {
			jsonOut(w, http.StatusNotFound, map[string]string{"error": "没有可加入的有效分享，请创建分享"})
			return
		}
	}
	if err == nil {
		err = insertShareItems(tx, sid, capsuleIDs)
	}
	if err == nil {
		err = saveShareMediaSelections(tx, userID, sid, in.MediaSelections)
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		shareWriteError(w, err)
		return
	}
	a.writeShareDetail(w, r, userID, sid, status)
}

func insertShareItems(tx *sql.Tx, sid string, capsuleIDs []string) error {
	for _, cid := range capsuleIDs {
		if _, err := tx.Exec("INSERT OR IGNORE INTO share_items(share_id,capsule_id) VALUES(?,?)", sid, cid); err != nil {
			return err
		}
	}
	return nil
}

func (a *app) updateShare(w http.ResponseWriter, r *http.Request, userID, shareID, action string) {
	var in struct {
		Name             *string             `json:"name"`
		ExpiresInDays    *int                `json:"expiresInDays"`
		AddCapsuleIDs    []string            `json:"addCapsuleIds"`
		RequireActive    bool                `json:"requireActive"`
		RemoveCapsuleIDs []string            `json:"removeCapsuleIds"`
		CapsuleIDs       []string            `json:"capsuleIds"`
		MediaSelections  map[string][]string `json:"mediaSelections"`
	}
	if r.Method != http.MethodDelete && !body(r, &in) {
		jsonOut(w, http.StatusBadRequest, nil)
		return
	}
	if in.Name != nil {
		name := strings.TrimSpace(*in.Name)
		if name == "" || utf8.RuneCountInString(name) > 80 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "合集名称须为 1 至 80 个字符"})
			return
		}
		in.Name = &name
	}
	toAdd := uniqueStrings(append(in.AddCapsuleIDs, in.CapsuleIDs...))
	tx, err := a.db.Begin()
	if err != nil {
		shareWriteError(w, err)
		return
	}
	defer tx.Rollback()
	var revokedAt, expiresAt *int64
	err = tx.QueryRow(`SELECT sh.revoked_at, sh.expires_at FROM shares sh WHERE sh.id=? AND `+
		manageableShare, shareID, userID, userID).Scan(&revokedAt, &expiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		jsonOut(w, http.StatusNotFound, map[string]string{"error": "分享合集不存在"})
		return
	}
	if err != nil {
		shareWriteError(w, err)
		return
	}
	switch {
	case r.Method == http.MethodDelete:
		_, err = tx.Exec("UPDATE shares SET revoked_at=COALESCE(revoked_at,?) WHERE id=?", now(), shareID)
	case revokedAt != nil:
		jsonOut(w, http.StatusConflict, map[string]string{"error": "分享链接已撤销"})
		return
	case in.RequireActive && len(toAdd) > 0 && expiresAt != nil && *expiresAt <= now():
		jsonOut(w, http.StatusConflict, map[string]string{"error": "分享链接已过期，请先续期"})
		return
	case action == "renew":
		expiry, valid := shareExpiry(in.ExpiresInDays)
		if !valid {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "有效期须为永久或 1 至 365 天"})
			return
		}
		err = tx.QueryRow("SELECT 1 FROM share_visible_capsules WHERE share_id=? LIMIT 1", shareID).Scan(new(int))
		if errors.Is(err, sql.ErrNoRows) {
			jsonOut(w, http.StatusConflict, map[string]string{"error": "分享内容为空，请先选择胶囊"})
			return
		}
		if err == nil {
			_, err = tx.Exec("UPDATE shares SET expires_at=? WHERE id=?", expiry, shareID)
		}
	default:
		for _, cid := range toAdd {
			if !shareEligible(tx, userID, cid) {
				jsonOut(w, http.StatusForbidden, map[string]string{"error": "所选胶囊中有不可分享的内容"})
				return
			}
		}
		if in.Name != nil {
			_, err = tx.Exec("UPDATE shares SET name=? WHERE id=?", *in.Name, shareID)
		}
		// Older clients submitted a complete selection instead of additions and removals.
		if err == nil && len(in.CapsuleIDs) > 0 {
			raw, _ := json.Marshal(toAdd)
			_, err = tx.Exec(`DELETE FROM share_items WHERE share_id=?
				AND capsule_id NOT IN (SELECT value FROM json_each(?))`, shareID, string(raw))
		}
		kept := make(map[string]bool, len(toAdd))
		for _, cid := range toAdd {
			kept[cid] = true
		}
		for _, cid := range uniqueStrings(in.RemoveCapsuleIDs) {
			if err == nil && !kept[cid] {
				_, err = tx.Exec("DELETE FROM share_items WHERE share_id=? AND capsule_id=?", shareID, cid)
			}
		}
		if err == nil {
			err = insertShareItems(tx, shareID, toAdd)
		}
		if err == nil {
			err = saveShareMediaSelections(tx, userID, shareID, in.MediaSelections)
		}
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		shareWriteError(w, err)
		return
	}
	a.writeShareDetail(w, r, userID, shareID, http.StatusOK)
}

func (a *app) publicShare(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	parts := strings.Split(strings.Trim(strings.TrimPrefix(r.URL.Path, "/s/"), "/"), "/")
	token := parts[0]
	switch {
	case len(parts) == 2 && parts[1] == "visit":
		a.recordShareVisit(w, r, token)
		return
	case len(parts) == 4 && parts[1] == "capsules" && parts[3] == "like":
		a.shareGuestLike(w, r, token, parts[2])
		return
	case len(parts) == 4 && parts[1] == "media" && parts[3] == "download":
		a.shareMediaDownload(w, r, token, parts[2])
		return
	case len(parts) == 4 && parts[1] == "media" && parts[3] == "poster":
		a.shareMediaPoster(w, r, token, parts[2])
		return
	case len(parts) == 4 && parts[1] == "media" && parts[3] == "playback":
		a.shareMediaPlayback(w, r, token, parts[2])
		return
	case len(parts) == 3 && parts[1] == "media":
		a.shareMediaRead(w, r, token, parts[2])
		return
	case len(parts) >= 5 && parts[1] == "media" && parts[3] == "hls":
		a.mediaHLSAsset(w, r, parts[2], strings.Join(parts[4:], "/"), token)
		return
	case len(parts) != 1:
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	query := r.URL.Query()
	preview := query.Get("preview") == "1"
	html := query.Get("data") != "1" && strings.Contains(r.Header.Get("Accept"), "text/html")
	limit := 0
	if query.Has("limit") || query.Has("cursor") {
		var err error
		limit, err = strconv.Atoi(query.Get("limit"))
		if err != nil || limit < 1 || limit > 40 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "每页数量必须在 1 到 40 之间"})
			return
		}
	}
	var after sharePageCursor
	if encoded := query.Get("cursor"); encoded != "" {
		raw, err := base64.RawURLEncoding.DecodeString(encoded)
		if len(encoded) > 512 || err != nil || json.Unmarshal(raw, &after) != nil ||
			after.ID == "" || len(after.ID) > 256 || len(after.Date) > 64 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "分页位置无效"})
			return
		}
	}
	visitor := ""
	if !preview {
		visitor = shareVisitor(r)
	}
	code, data := a.publicShareData(token, a.shareVisitorKey(token, visitor), limit, after, html)
	if html {
		page, err := os.ReadFile("/app/web/share.html")
		if err != nil {
			http.Error(w, "无法加载分享页面", http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.WriteHeader(code)
		if r.Method == http.MethodGet {
			_, _ = w.Write(page)
		}
		return
	}
	if code == http.StatusOK && r.Method == http.MethodGet && !preview && visitor == "" {
		if visitor := newShareVisitor(); visitor != "" {
			a.setShareVisitor(w, r, visitor)
		}
	}
	jsonOut(w, code, data)
}

type sharePageCursor struct {
	Date string `json:"date"`
	ID   string `json:"id"`
}

func (a *app) publicShareData(token, visitorKey string, limit int, after sharePageCursor, html bool) (int, map[string]any) {
	var sid, name string
	var expiresAt, revokedAt *int64
	var statsEnabled bool
	err := a.db.QueryRow(`SELECT sh.id,`+shareNameSQL+`,sh.expires_at,sh.revoked_at,
		sh.stats_enabled AND COALESCE((SELECT value<>'false' FROM settings WHERE key='share_statistics_enabled'),1)
		FROM shares sh LEFT JOIN timelines t ON t.id=sh.timeline_id WHERE sh.token=?`, token).
		Scan(&sid, &name, &expiresAt, &revokedAt, &statsEnabled)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		return http.StatusNotFound, map[string]any{"status": "unavailable", "error": "分享链接不存在或已失效"}
	case err != nil:
		return http.StatusInternalServerError, map[string]any{"error": "暂时无法加载分享"}
	case revokedAt != nil:
		return http.StatusGone, map[string]any{"status": "revoked", "error": "分享链接已撤销"}
	case expiresAt != nil && *expiresAt <= now():
		return http.StatusGone, map[string]any{"status": "expired", "error": "分享链接已到期"}
	}
	active := map[string]any{"name": name, "timeline": name, "expiresAt": expiresAt, "statsEnabled": statsEnabled, "status": "active"}
	unavailable := map[string]any{"status": "unavailable", "error": "分享合集暂无可查看的内容"}
	failure := map[string]any{"error": "暂时无法加载分享"}
	const activeCapsules = `FROM share_visible_capsules v JOIN capsules c ON c.id=v.capsule_id
		JOIN shares sh ON sh.id=v.share_id
		WHERE v.share_id=? AND sh.revoked_at IS NULL AND (sh.expires_at IS NULL OR sh.expires_at>?)`
	at := now()
	if html {
		var exists bool
		if err := a.db.QueryRow("SELECT EXISTS(SELECT 1 "+activeCapsules+")", sid, at).Scan(&exists); err != nil {
			return http.StatusInternalServerError, failure
		}
		if !exists {
			return http.StatusGone, unavailable
		}
		return http.StatusOK, active
	}
	if limit > 0 && after.ID == "" {
		var total, mediaCount, timelineCount int
		var first, last string
		err := a.db.QueryRow(`SELECT COUNT(*),COALESCE(SUM((SELECT COUNT(*) FROM share_visible_media sm
			WHERE sm.share_id=v.share_id AND sm.capsule_id=c.id)),0),
			COUNT(DISTINCT c.timeline_id),COALESCE(MIN(NULLIF(c.event_date,'')),''),COALESCE(MAX(c.event_date),'') `+
			activeCapsules, sid, at).Scan(&total, &mediaCount, &timelineCount, &first, &last)
		if err != nil {
			return http.StatusInternalServerError, failure
		}
		if total == 0 {
			return http.StatusGone, unavailable
		}
		active["summary"] = map[string]any{"capsuleCount": total, "mediaCount": mediaCount,
			"timelineCount": timelineCount, "firstDate": first, "lastDate": last}
	}

	// Select complete capsules before joining their media so one large album cannot consume a page.
	fetchLimit := -1
	if limit > 0 {
		fetchLimit = limit + 1
	}
	rows, err := a.db.Query(`WITH page AS (
		SELECT c.id,c.title,c.body,c.event_date,c.milestone,c.timeline_id `+activeCapsules+`
		AND (?='' OR c.event_date<? OR (c.event_date=? AND c.id>?))
		ORDER BY c.event_date DESC,c.id LIMIT ?
	)
	SELECT c.id,c.title,c.body,c.event_date,c.milestone,f.id,f.name,
		t.name,t.start_date,COALESCE(loc.location_json,''),
		(SELECT COUNT(*) FROM share_guest_likes l WHERE l.share_id=? AND l.capsule_id=c.id),
		EXISTS(SELECT 1 FROM share_guest_likes l WHERE l.share_id=? AND l.capsule_id=c.id AND l.visitor_key=?)
	FROM page c JOIN timelines t ON t.id=c.timeline_id
	LEFT JOIN capsule_locations loc ON loc.capsule_id=c.id
	LEFT JOIN share_visible_media sm ON sm.share_id=? AND sm.capsule_id=c.id
	LEFT JOIN media_files f ON f.id=sm.media_id
	ORDER BY c.event_date DESC,c.id,sm.position,sm.media_id`, sid, at, after.ID, after.Date, after.Date, after.ID, fetchLimit, sid, sid, visitorKey, sid)
	if err != nil {
		return http.StatusInternalServerError, map[string]any{"error": "暂时无法加载分享"}
	}
	defer rows.Close()
	items := []map[string]any{}
	var previousID string
	for rows.Next() {
		var cid, title, body, date, timelineName, locationJSON string
		var milestone, liked bool
		var mediaID, filename, timelineStartDate sql.NullString
		var likes int
		if err := rows.Scan(&cid, &title, &body, &date, &milestone, &mediaID, &filename, &timelineName,
			&timelineStartDate, &locationJSON, &likes, &liked); err != nil {
			return http.StatusInternalServerError, map[string]any{"error": "暂时无法加载分享"}
		}
		if cid != previousID {
			item := map[string]any{"id": cid, "title": title, "body": body, "eventDate": date,
				"milestone": milestone, "mediaIds": []string{}, "media": []map[string]string{},
				"timelineName": timelineName, "timelineStartDate": timelineStartDate.String,
				"likes": likes, "likedByMe": liked}
			if location := decodeCapsuleLocation(locationJSON); location != nil && location.Label != "" {
				item["location"] = map[string]string{"label": location.Label}
			}
			items = append(items, item)
			previousID = cid
		}
		if mediaID.Valid {
			item := items[len(items)-1]
			contentType := "image/jpeg"
			if videoExtensions[strings.ToLower(filepath.Ext(filename.String))] {
				contentType = "video/mp4"
			}
			item["mediaIds"] = append(item["mediaIds"].([]string), mediaID.String)
			item["media"] = append(item["media"].([]map[string]string), map[string]string{"id": mediaID.String, "contentType": contentType, "name": sharedMediaName(filename.String)})
		}
	}
	if rows.Err() != nil {
		return http.StatusInternalServerError, map[string]any{"error": "暂时无法加载分享"}
	}
	if len(items) == 0 && after.ID == "" {
		return http.StatusGone, unavailable
	}
	if limit > 0 && len(items) > limit {
		last := items[limit-1]
		raw, _ := json.Marshal(sharePageCursor{Date: last["eventDate"].(string), ID: last["id"].(string)})
		active["nextCursor"] = base64.RawURLEncoding.EncodeToString(raw)
		items = items[:limit]
	}
	active["capsules"] = items
	return http.StatusOK, active
}
