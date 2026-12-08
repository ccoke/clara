package main

import (
	"database/sql"
	"errors"
	"net/http"
)

const notificationDetailsMigration = `
ALTER TABLE notifications ADD COLUMN actor_id TEXT NOT NULL DEFAULT '';
ALTER TABLE notifications ADD COLUMN comment_id TEXT NOT NULL DEFAULT '';
ALTER TABLE notifications ADD COLUMN parent_comment_id TEXT NOT NULL DEFAULT '';
CREATE TABLE comment_likes (
	comment_id TEXT NOT NULL REFERENCES comments(id) ON DELETE CASCADE,
	user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
	PRIMARY KEY(comment_id, user_id)
);`

// Only include capsule and comment details the notification recipient can still read.
const notificationDetailsJoins = `
	LEFT JOIN capsules c ON n.entity_type='capsule' AND c.id=n.entity_id
		AND (c.visibility<>'private' OR c.author_id=n.user_id)
		AND EXISTS (SELECT 1 FROM members m WHERE m.timeline_id=c.timeline_id AND m.user_id=n.user_id)
		AND EXISTS (SELECT 1 FROM capsule_sync_state s WHERE s.capsule_id=c.id AND s.deleted_at IS NULL)
	LEFT JOIN users actor ON c.id IS NOT NULL AND actor.id=n.actor_id
	LEFT JOIN profile_avatars avatar ON avatar.user_id=actor.id
	LEFT JOIN comments cm ON cm.id=n.comment_id AND cm.capsule_id=c.id AND cm.user_id=actor.id
`

const notificationListSQL = `
	WITH recent AS (
		SELECT * FROM notifications WHERE user_id=? ORDER BY created_at DESC,id DESC LIMIT 50
	)
	SELECT n.id,n.kind,n.body,n.read_at,n.created_at,n.entity_type,n.entity_id,coalesce(c.timeline_id,''),
		coalesce(actor.id,''),coalesce(actor.name,''),coalesce(avatar.version,''),coalesce(c.title,''),
		coalesce((SELECT media_id FROM capsule_media WHERE capsule_id=c.id ORDER BY position,media_id LIMIT 1),''),
		c.id IS NOT NULL,coalesce(cm.id,''),coalesce(cm.body,''),cm.id IS NOT NULL AND n.parent_comment_id<>'',
		parent.id IS NOT NULL,coalesce(parent.body,''),
		EXISTS (SELECT 1 FROM comment_media WHERE comment_id=cm.id),
		coalesce(cm.sticker_id,'')<>'',
		EXISTS (SELECT 1 FROM comment_likes WHERE comment_id=cm.id AND user_id=n.user_id)
	FROM recent n` + notificationDetailsJoins + `
	LEFT JOIN comments parent ON parent.id=n.parent_comment_id AND parent.capsule_id=c.id
	ORDER BY n.created_at DESC,n.id DESC`

func (a *app) notificationDetailAction(w http.ResponseWriter, r *http.Request, viewerID, id, action string) {
	if action == "avatar" && r.Method == http.MethodGet {
		var mime string
		var data []byte
		err := a.db.QueryRowContext(r.Context(), `SELECT avatar.mime,avatar.data
			FROM notifications n`+notificationDetailsJoins+`
			WHERE n.id=? AND n.user_id=? AND avatar.user_id IS NOT NULL`, id, viewerID).Scan(&mime, &data)
		if errors.Is(err, sql.ErrNoRows) {
			http.NotFound(w, r)
		} else if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
		} else {
			writeProfileAvatar(w, mime, data)
		}
		return
	}
	if action != "comment-like" || (r.Method != http.MethodPut && r.Method != http.MethodDelete) {
		http.NotFound(w, r)
		return
	}

	// Authorize and mutate in one statement. A removed comment or lost timeline
	// membership invalidates the action even if the client still has the row.
	const target = `SELECT cm.id,n.user_id FROM notifications n` + notificationDetailsJoins + `
		WHERE n.id=? AND n.user_id=? AND cm.id IS NOT NULL AND cm.user_id<>n.user_id`
	liked := r.Method == http.MethodPut
	query := `INSERT OR IGNORE INTO comment_likes(comment_id,user_id) ` + target
	if !liked {
		query = `DELETE FROM comment_likes WHERE (comment_id,user_id) IN (` + target + `)`
	}
	result, err := a.db.ExecContext(r.Context(), query, id, viewerID)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	changed, err := result.RowsAffected()
	if err == nil && changed == 0 {
		// An already applied request succeeds, but an inaccessible target does not.
		var commentID, recipient string
		err = a.db.QueryRowContext(r.Context(), target, id, viewerID).Scan(&commentID, &recipient)
	}
	if errors.Is(err, sql.ErrNoRows) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	jsonOut(w, http.StatusOK, map[string]bool{"likedByMe": liked})
}
