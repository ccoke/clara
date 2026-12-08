package main

import "database/sql"

func purgeCapsule(tx *sql.Tx, capsuleID string) error {
	for _, query := range []string{
		"DELETE FROM share_items WHERE capsule_id=?",
		"DELETE FROM share_guest_likes WHERE capsule_id=?",
		"DELETE FROM notifications WHERE entity_type='capsule' AND entity_id=?",
		"DELETE FROM comment_likes WHERE comment_id IN (SELECT id FROM comments WHERE capsule_id=?)",
		"DELETE FROM comment_media WHERE comment_id IN (SELECT id FROM comments WHERE capsule_id=?)",
		"DELETE FROM comment_mentions WHERE comment_id IN (SELECT id FROM comments WHERE capsule_id=?)",
		"DELETE FROM comments WHERE capsule_id=?",
		"DELETE FROM reactions WHERE capsule_id=?",
		"DELETE FROM capsule_locations WHERE capsule_id=?",
		"DELETE FROM capsule_media WHERE capsule_id=?",
		"DELETE FROM capsule_sync_state WHERE capsule_id=?",
		"DELETE FROM sync_changes WHERE capsule_id=?",
		"DELETE FROM capsules WHERE id=?",
	} {
		if _, err := tx.Exec(query, capsuleID); err != nil {
			return err
		}
	}
	return nil
}
