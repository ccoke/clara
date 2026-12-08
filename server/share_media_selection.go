package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
)

const shareMediaSelectionsMigration = `
CREATE TABLE share_media_selections (
	share_id TEXT NOT NULL,
	capsule_id TEXT NOT NULL,
	media_ids TEXT NOT NULL,
	PRIMARY KEY (share_id,capsule_id),
	FOREIGN KEY (share_id,capsule_id) REFERENCES share_items(share_id,capsule_id) ON DELETE CASCADE
);
CREATE INDEX capsule_media_by_media ON capsule_media(media_id,capsule_id);
CREATE VIEW share_visible_media AS
	SELECT v.share_id,v.capsule_id,cm.media_id,
		CASE WHEN r.share_id IS NULL THEN cm.position ELSE CAST(chosen.key AS INTEGER) END AS position
	FROM share_visible_capsules v
	JOIN capsule_media cm ON cm.capsule_id=v.capsule_id
	JOIN media_files f ON f.id=cm.media_id
	LEFT JOIN share_media_selections r ON r.share_id=v.share_id AND r.capsule_id=v.capsule_id
	LEFT JOIN json_each(r.media_ids) chosen ON chosen.value=cm.media_id
	WHERE r.share_id IS NULL OR chosen.key IS NOT NULL;
`

const shareCapsuleMediaSQL = `(SELECT json_group_array(media_id) FROM (
	SELECT cm.media_id FROM capsule_media cm JOIN media_files f ON f.id=cm.media_id
	WHERE cm.capsule_id=c.id ORDER BY cm.position,cm.media_id
))`

var (
	errShareSelectionCapsule = errors.New("该胶囊不在可编辑的分享内容中")
	errShareSelectionMedia   = errors.New("所选素材不在对应的胶囊中")
)

func saveShareMediaSelections(tx *sql.Tx, userID, shareID string, selections map[string][]string) error {
	for capsuleID, mediaIDs := range selections {
		if mediaIDs == nil {
			return errShareSelectionMedia
		}
		if !shareEligible(tx, userID, capsuleID) {
			return errShareSelectionCapsule
		}
		err := tx.QueryRow("SELECT 1 FROM share_visible_capsules WHERE share_id=? AND capsule_id=?", shareID, capsuleID).Scan(new(int))
		if errors.Is(err, sql.ErrNoRows) {
			return errShareSelectionCapsule
		}
		if err != nil {
			return err
		}
		selected := uniqueStrings(mediaIDs)
		raw, err := json.Marshal(selected)
		if err != nil {
			return err
		}
		var n int
		err = tx.QueryRow(`SELECT COUNT(*) FROM capsule_media cm
			JOIN media_files f ON f.id=cm.media_id WHERE cm.capsule_id=?
			AND cm.media_id IN (SELECT value FROM json_each(?))`, capsuleID, string(raw)).Scan(&n)
		if err != nil {
			return err
		}
		if n != len(selected) {
			return errShareSelectionMedia
		}
		_, err = tx.Exec(`INSERT INTO share_media_selections(share_id,capsule_id,media_ids) VALUES(?,?,?)
			ON CONFLICT(share_id,capsule_id) DO UPDATE SET media_ids=excluded.media_ids`, shareID, capsuleID, string(raw))
		if err != nil {
			return err
		}
	}
	return nil
}

func (a *app) capsuleSharedMedia(w http.ResponseWriter, r *http.Request, userID, capsuleID string) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	w.Header().Set("Cache-Control", "private, no-store")
	err := a.db.QueryRowContext(r.Context(), `SELECT 1 FROM capsules c
		JOIN members m ON m.timeline_id=c.timeline_id AND m.user_id=?
		JOIN capsule_sync_state st ON st.capsule_id=c.id AND st.deleted_at IS NULL
		WHERE c.id=? AND (c.visibility<>'private' OR c.author_id=m.user_id)`, userID, capsuleID).
		Scan(new(int))
	if errors.Is(err, sql.ErrNoRows) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	rows, err := a.db.QueryContext(r.Context(), `SELECT sh.id,`+shareNameSQL+`,(
		SELECT json_group_array(media_id) FROM (
			SELECT sm.media_id FROM share_visible_media sm
			WHERE sm.share_id=sh.id AND sm.capsule_id=v.capsule_id ORDER BY sm.position,sm.media_id
		))
		FROM share_visible_capsules v JOIN shares sh ON sh.id=v.share_id
		LEFT JOIN timelines t ON t.id=sh.timeline_id
		WHERE v.capsule_id=? AND sh.revoked_at IS NULL AND (sh.expires_at IS NULL OR sh.expires_at>?) AND `+
		manageableShare+` ORDER BY sh.created_at DESC,sh.id`, capsuleID, now(), userID, userID)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	defer rows.Close()
	type collection struct {
		ID       string   `json:"id"`
		Name     string   `json:"name"`
		MediaIDs []string `json:"mediaIds"`
	}
	items := []collection{}
	for rows.Next() {
		var item collection
		var raw string
		if err := rows.Scan(&item.ID, &item.Name, &raw); err != nil || json.Unmarshal([]byte(raw), &item.MediaIDs) != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		items = append(items, item)
	}
	if err := rows.Err(); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	jsonOut(w, http.StatusOK, map[string]any{"collections": items})
}
