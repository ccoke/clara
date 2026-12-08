package main

import (
	"database/sql"
	"net/http"
)

func (a *app) deleteCapsuleComment(w http.ResponseWriter, r *http.Request, capsuleID, commentID, userID string) {
	ctx := r.Context()
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	defer tx.Rollback()

	var authorID, parentID string
	err = tx.QueryRowContext(ctx, `SELECT x.user_id,x.parent_id FROM comments x
		JOIN capsules c ON c.id=x.capsule_id
		JOIN members m ON m.timeline_id=c.timeline_id AND m.user_id=?
		JOIN capsule_sync_state s ON s.capsule_id=c.id AND s.deleted_at IS NULL
		WHERE c.id=? AND x.id=? AND (c.visibility<>'private' OR c.author_id=?)`, userID, capsuleID, commentID, userID).Scan(&authorID, &parentID)
	if err == sql.ErrNoRows {
		jsonOut(w, http.StatusNotFound, map[string]string{"error": "评论不存在或已删除"})
		return
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if authorID != userID {
		jsonOut(w, http.StatusForbidden, map[string]string{"error": "只能删除自己的评论"})
		return
	}

	// Preserve replies when their parent is deleted.
	if _, err := tx.ExecContext(ctx, "UPDATE comments SET parent_id=? WHERE capsule_id=? AND parent_id=?", parentID, capsuleID, commentID); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM comments WHERE id=? AND capsule_id=? AND user_id=?", commentID, capsuleID, userID); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if err := tx.Commit(); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
