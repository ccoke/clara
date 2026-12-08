package main

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"net/http"
)

type syncOperation struct {
	OperationID   string  `json:"operationId"`
	Kind          string  `json:"kind"`
	TimelineID    string  `json:"timelineId"`
	CapsuleID     string  `json:"capsuleId"`
	ClearLocation bool    `json:"clearLocation,omitempty"`
	BaseVersion   int64   `json:"baseVersion"`
	Capsule       capsule `json:"capsule"`
}

func (a *app) syncOperations(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, nil)
		return
	}
	if r.Method != http.MethodPost {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var in syncOperation
	if !body(r, &in) || in.OperationID == "" || in.TimelineID == "" || in.CapsuleID == "" {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "同步操作参数无效"})
		return
	}
	var lifecycle bool
	switch in.Kind {
	case "delete_capsule", "restore_capsule", "purge_capsule":
		lifecycle = true
	case "save_capsule", "edit_deleted_capsule":
	default:
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "同步操作参数无效"})
		return
	}
	editDeleted := in.Kind == "edit_deleted_capsule"
	if in.Capsule.ID != "" && in.Capsule.ID != in.CapsuleID {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "胶囊 ID 与同步操作不匹配"})
		return
	}
	in.Capsule.ID = in.CapsuleID
	in.Capsule.TimelineID = in.TimelineID
	if !lifecycle && (in.Capsule.Title == "" || in.Capsule.EventDate == "") {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "标题和日期不能为空"})
		return
	}
	if !lifecycle && (!in.Capsule.Location.validate() || (in.ClearLocation && in.Capsule.Location != nil)) {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "胶囊地点无效"})
		return
	}
	role := a.memberRole(u.ID, in.TimelineID)
	if role != "owner" && role != "editor" {
		jsonOut(w, http.StatusForbidden, map[string]string{"error": "当前账号没有发布权限"})
		return
	}
	var archived int
	if err := a.db.QueryRow("SELECT archived FROM timelines WHERE id=?", in.TimelineID).Scan(&archived); err != nil || archived != 0 {
		jsonOut(w, http.StatusConflict, map[string]string{"error": "时间线已归档或不存在"})
		return
	}
	tx, err := a.db.Begin()
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	defer tx.Rollback()
	var previousActor, previousResult string
	err = tx.QueryRow("SELECT actor_id,result_json FROM sync_operations WHERE operation_id=?", in.OperationID).Scan(&previousActor, &previousResult)
	if err == nil {
		if previousActor != u.ID {
			jsonOut(w, http.StatusConflict, map[string]string{"error": "同步操作 ID 已被其他账号使用"})
			return
		}
		var result map[string]any
		if json.Unmarshal([]byte(previousResult), &result) != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		jsonOut(w, http.StatusOK, result)
		return
	}
	if err != sql.ErrNoRows {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	var currentVersion, currentCreatedAt int64
	var currentTimeline, currentAuthor, currentVisibility string
	var deleted sql.NullInt64
	err = tx.QueryRow("SELECT s.version,s.deleted_at,c.timeline_id,c.author_id,c.visibility,c.created_at FROM capsule_sync_state s JOIN capsules c ON c.id=s.capsule_id WHERE s.capsule_id=?", in.CapsuleID).Scan(&currentVersion, &deleted, &currentTimeline, &currentAuthor, &currentVisibility, &currentCreatedAt)
	creating := err == sql.ErrNoRows
	if err != nil && err != sql.ErrNoRows {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if creating && !lifecycle && !editDeleted && in.BaseVersion == 0 {
		var marker int
		err := tx.QueryRow(`SELECT 1 FROM sync_changes WHERE kind='purged' AND capsule_id=?`, in.CapsuleID).Scan(&marker)
		if err != sql.ErrNoRows {
			if err != nil {
				jsonOut(w, http.StatusInternalServerError, nil)
			} else {
				jsonOut(w, http.StatusConflict, map[string]string{"error": "胶囊已彻底删除"})
			}
			return
		}
	}
	if !creating && currentTimeline != in.TimelineID {
		jsonOut(w, http.StatusNotFound, map[string]string{"error": "胶囊不存在于指定时间线"})
		return
	}
	if !creating && !lifecycle && role != "owner" && currentAuthor != u.ID {
		jsonOut(w, http.StatusForbidden, map[string]string{"error": "当前账号不能编辑其他成员的胶囊"})
		return
	}
	if !creating && currentVisibility == "private" && currentAuthor != u.ID {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	invalidState := false
	if lifecycle {
		invalidState = creating || currentVersion != in.BaseVersion || (in.Kind == "delete_capsule" && deleted.Valid) || (in.Kind != "delete_capsule" && !deleted.Valid)
		if role != "owner" && currentAuthor != u.ID {
			jsonOut(w, http.StatusForbidden, map[string]string{"error": "当前账号没有管理此胶囊的权限"})
			return
		}
	} else if editDeleted {
		invalidState = creating || !deleted.Valid || currentVersion != in.BaseVersion
	} else {
		invalidState = (creating && in.BaseVersion != 0) || (!creating && (deleted.Valid || currentVersion != in.BaseVersion))
	}
	if invalidState {
		var current any
		if !creating {
			if currentItem, readErr := capsuleByID(tx, in.CapsuleID); readErr == nil {
				currentItem.Version = currentVersion
				currentItem.Deleted = deleted.Valid
				currentItem.MediaIDs = mediaIDsTx(tx, in.CapsuleID)
				current = currentItem
			}
		}
		jsonOut(w, http.StatusConflict, map[string]any{"error": "服务器版本已变化，需要合并后重试", "currentVersion": currentVersion, "current": current})
		return
	}
	if lifecycle {
		version := currentVersion + 1
		changeKind := "deleted"
		var payload []byte
		if in.Kind == "purge_capsule" {
			changeKind = "purged"
			payload, _ = json.Marshal(map[string]any{
				"id": in.CapsuleID, "timelineId": in.TimelineID, "deleted": true,
				"purged": true, "visibility": currentVisibility, "authorId": currentAuthor,
			})
			err = purgeCapsule(tx, in.CapsuleID)
		} else if in.Kind == "delete_capsule" {
			payload, _ = json.Marshal(map[string]any{"id": in.CapsuleID, "timelineId": in.TimelineID, "deleted": true})
			_, err = tx.Exec("UPDATE capsule_sync_state SET deleted_at=?,version=? WHERE capsule_id=?", now(), version, in.CapsuleID)
			if err == nil {
				_, err = tx.Exec("DELETE FROM share_items WHERE capsule_id=?", in.CapsuleID)
			}
		} else {
			changeKind = "restored"
			item, readErr := capsuleByID(tx, in.CapsuleID)
			if readErr != nil {
				jsonOut(w, http.StatusInternalServerError, nil)
				return
			}
			item.Version = version
			item.MediaIDs = mediaIDsTx(tx, in.CapsuleID)
			payload, _ = json.Marshal(item)
			_, err = tx.Exec("UPDATE capsule_sync_state SET deleted_at=NULL,version=? WHERE capsule_id=?", version, in.CapsuleID)
		}
		if err == nil {
			err = addSyncChange(tx, in.TimelineID, in.CapsuleID, version, changeKind, payload)
		}
		result := map[string]any{"status": changeKind, "capsuleId": in.CapsuleID, "version": version}
		resultJSON, _ := json.Marshal(result)
		if err == nil {
			_, err = tx.Exec("INSERT INTO sync_operations VALUES(?,?,?,?)", in.OperationID, u.ID, string(resultJSON), now())
		}
		if err == nil {
			err = tx.Commit()
		}
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		jsonOut(w, http.StatusOK, result)
		return
	}
	if creating {
		in.Capsule.AuthorID = u.ID
		in.Capsule.CreatedAt = now()
		if in.Capsule.Visibility == "" {
			in.Capsule.Visibility = "timeline"
		}
		_, err = tx.Exec("INSERT INTO capsules VALUES(?,?,?,?,?,?,?,?,?)", in.Capsule.ID, in.TimelineID, u.ID, in.Capsule.Title, in.Capsule.Body, in.Capsule.EventDate, boolInt(in.Capsule.Milestone), in.Capsule.Visibility, in.Capsule.CreatedAt)
	} else {
		in.Capsule.AuthorID = currentAuthor
		in.Capsule.CreatedAt = currentCreatedAt
		if in.Capsule.Visibility == "" {
			in.Capsule.Visibility = currentVisibility
		}
		_, err = tx.Exec("UPDATE capsules SET title=?,body=?,event_date=?,milestone=?,visibility=? WHERE id=?", in.Capsule.Title, in.Capsule.Body, in.Capsule.EventDate, boolInt(in.Capsule.Milestone), in.Capsule.Visibility, in.CapsuleID)
	}
	if err != nil {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "无法保存胶囊"})
		return
	}
	if in.ClearLocation || in.Capsule.Location != nil {
		err = writeCapsuleLocation(tx, in.CapsuleID, in.Capsule.Location)
	} else if !creating {
		in.Capsule.Location, err = readCapsuleLocation(tx, in.CapsuleID)
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if in.Capsule.Visibility == "private" {
		if _, err = tx.Exec("DELETE FROM share_items WHERE capsule_id=?", in.CapsuleID); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
	}
	for position, mediaID := range in.Capsule.MediaIDs {
		var ownerID string
		if err = tx.QueryRow("SELECT owner_id FROM media_files WHERE id=? AND (owner_id=? OR EXISTS (SELECT 1 FROM capsule_media WHERE capsule_id=? AND media_id=media_files.id))", mediaID, u.ID, in.CapsuleID).Scan(&ownerID); err != nil {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "素材不存在或无权使用"})
			return
		}
		if creating {
			_, err = tx.Exec("INSERT INTO capsule_media(capsule_id,media_id,position) VALUES(?,?,?)", in.CapsuleID, mediaID, position)
		} else {
			_, err = tx.Exec("INSERT INTO capsule_media(capsule_id,media_id,position) VALUES(?,?,?) ON CONFLICT(capsule_id,media_id) DO UPDATE SET position=excluded.position", in.CapsuleID, mediaID, position)
		}
		if err != nil {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "无法更新胶囊素材"})
			return
		}
	}
	if !creating {
		if _, err = tx.Exec("DELETE FROM capsule_media WHERE capsule_id=? AND media_id NOT IN (SELECT value FROM json_each(?))", in.CapsuleID, mustJSON(in.Capsule.MediaIDs)); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
	}
	version := int64(1)
	kind := "created"
	if creating {
		_, err = tx.Exec("INSERT INTO capsule_sync_state(capsule_id,version) VALUES(?,?)", in.CapsuleID, version)
	} else {
		version = currentVersion + 1
		kind = "updated"
		if editDeleted {
			kind = "trash_updated"
		}
		_, err = tx.Exec("UPDATE capsule_sync_state SET version=? WHERE capsule_id=?", version, in.CapsuleID)
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	in.Capsule.Deleted = editDeleted
	payload, err := json.Marshal(in.Capsule)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if err = addSyncChange(tx, in.TimelineID, in.CapsuleID, version, kind, payload); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	result := map[string]any{"status": "applied", "capsuleId": in.CapsuleID, "version": version}
	resultJSON, _ := json.Marshal(result)
	if _, err = tx.Exec("INSERT INTO sync_operations VALUES(?,?,?,?)", in.OperationID, u.ID, string(resultJSON), now()); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if err = tx.Commit(); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if creating {
		if creating && in.Capsule.Visibility != "private" {
			rows, _ := a.db.Query("SELECT user_id FROM members WHERE timeline_id=? AND user_id<>?", in.TimelineID, u.ID)
			for rows.Next() {
				var uid string
				_ = rows.Scan(&uid)
				a.notifyEntity(uid, "new_capsule", u.Name+" 发布了一个新胶囊", "capsule", in.CapsuleID, u.ID, "", "")
			}
			rows.Close()
			a.notifyFeishu("new_capsule", u.Name+" 发布了一个新胶囊")
		}
	}
	jsonOut(w, http.StatusOK, result)
}

func (a *app) syncChanges(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, nil)
		return
	}
	if r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	tid := r.URL.Query().Get("timelineId")
	role := a.memberRole(u.ID, tid)
	if tid == "" || role == "" {
		jsonOut(w, http.StatusForbidden, map[string]string{"error": "无权同步此时间线"})
		return
	}
	since := int64(0)
	if raw := r.URL.Query().Get("since"); raw != "" {
		if _, err := fmt.Sscan(raw, &since); err != nil || since < 0 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "变更游标无效"})
			return
		}
	}
	var historyGeneration, permissionRevision int64
	_ = a.db.QueryRow("SELECT history_generation,permission_revision FROM instance WHERE id=1").Scan(&historyGeneration, &permissionRevision)
	var newest int64
	_ = a.db.QueryRow("SELECT COALESCE(MAX(cursor),0) FROM sync_changes WHERE timeline_id=?", tid).Scan(&newest)
	if since > newest {
		jsonOut(w, http.StatusOK, map[string]any{"items": []any{}, "cursor": int64(0), "latestCursor": newest, "resetRequired": true, "historyGeneration": historyGeneration, "permissionRevision": permissionRevision})
		return
	}
	if r.URL.Query().Get("metadataOnly") == "true" {
		jsonOut(w, http.StatusOK, map[string]any{"items": []any{}, "cursor": newest, "latestCursor": newest, "resetRequired": false, "historyGeneration": historyGeneration, "permissionRevision": permissionRevision})
		return
	}
	rows, err := a.db.Query("SELECT cursor,capsule_id,version,kind,payload_json,created_at FROM sync_changes WHERE timeline_id=? AND cursor>? ORDER BY cursor LIMIT 500", tid, since)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	defer rows.Close()
	items := []map[string]any{}
	cursor := since
	for rows.Next() {
		var next int64
		var capsuleID, kind, raw string
		var version, createdAt int64
		if err = rows.Scan(&next, &capsuleID, &version, &kind, &raw, &createdAt); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		if kind == "purged" {
			cursor = next
			var tombstone capsule
			if json.Unmarshal([]byte(raw), &tombstone) == nil &&
				(tombstone.Visibility != "private" || tombstone.AuthorID == u.ID) {
				items = append(items, map[string]any{
					"cursor": next, "capsuleId": capsuleID, "version": version, "kind": "deleted",
					"payload": map[string]any{"deleted": true, "purged": true}, "createdAt": createdAt,
				})
			}
			continue
		}
		var authorID, visibility string
		if err = a.db.QueryRow("SELECT author_id,visibility FROM capsules WHERE id=? AND timeline_id=?", capsuleID, tid).Scan(&authorID, &visibility); err != nil {
			cursor = next
			continue
		}
		if visibility == "private" && authorID != u.ID {
			cursor = next
			continue
		}
		var payload map[string]any
		if json.Unmarshal([]byte(raw), &payload) != nil {
			payload = nil
		}
		if payload != nil && ((payload["visibility"] == "private" && authorID != u.ID) || (kind == "trash_updated" && role != "owner" && authorID != u.ID)) {
			cursor = next
			continue
		}
		if kind == "trash_updated" {
			// Older clients already understand the deleted state.
			kind = "deleted"
		}
		items = append(items, map[string]any{"cursor": next, "capsuleId": capsuleID, "version": version, "kind": kind, "payload": payload, "createdAt": createdAt})
		cursor = next
	}
	result := map[string]any{"items": items, "cursor": cursor, "latestCursor": newest, "resetRequired": false, "historyGeneration": historyGeneration, "permissionRevision": permissionRevision}
	if r.URL.Query().Get("includeEngagement") == "true" {
		if engagement, err := a.syncEngagement(tid, u.ID); err == nil {
			result["engagement"] = engagement
		}
	}
	jsonOut(w, http.StatusOK, result)
}

func (a *app) syncEngagement(timelineID, userID string) (map[string]map[string]any, error) {
	rows, err := a.db.Query(`SELECT c.id,
		(SELECT count(*) FROM reactions r WHERE r.capsule_id=c.id AND r.kind='like'),
		(SELECT count(*) FROM comments x WHERE x.capsule_id=c.id),
		(SELECT count(*) FROM reactions me WHERE me.capsule_id=c.id AND me.user_id=? AND me.kind='like')
		FROM capsules c
		JOIN members m ON m.timeline_id=c.timeline_id AND m.user_id=?
		JOIN capsule_sync_state s ON s.capsule_id=c.id AND s.deleted_at IS NULL
		WHERE c.timeline_id=? AND (c.visibility<>'private' OR c.author_id=?)`, userID, userID, timelineID, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make(map[string]map[string]any)
	for rows.Next() {
		var capsuleID string
		var likes, comments, likedByMe int
		if err := rows.Scan(&capsuleID, &likes, &comments, &likedByMe); err != nil {
			return nil, err
		}
		result[capsuleID] = map[string]any{"likes": likes, "comments": comments, "likedByMe": likedByMe > 0}
	}
	return result, rows.Err()
}

func capsuleByID(q interface{ QueryRow(string, ...any) *sql.Row }, capsuleID string) (capsule, error) {
	var c capsule
	var milestone int
	err := q.QueryRow("SELECT id,timeline_id,author_id,title,body,event_date,milestone,visibility,created_at FROM capsules WHERE id=?", capsuleID).Scan(&c.ID, &c.TimelineID, &c.AuthorID, &c.Title, &c.Body, &c.EventDate, &milestone, &c.Visibility, &c.CreatedAt)
	c.Milestone = milestone != 0
	if err == nil {
		c.Location, err = readCapsuleLocation(q, capsuleID)
	}
	return c, err
}

func addSyncChange(tx *sql.Tx, timelineID, capsuleID string, version int64, kind string, payload []byte) error {
	_, err := tx.Exec("INSERT INTO sync_changes(timeline_id,capsule_id,version,kind,payload_json,created_at) VALUES(?,?,?,?,?,?)", timelineID, capsuleID, version, kind, string(payload), now())
	return err
}

func mustJSON(value any) string {
	data, _ := json.Marshal(value)
	return string(data)
}
