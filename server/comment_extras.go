package main

import (
	"io"
	"net/http"
	"os"
	"strings"
)

func (a *app) capsuleMentionMembers(w http.ResponseWriter, r *http.Request, capsuleID, userID string) {
	if r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var timelineID, visibility string
	err := a.db.QueryRow(`SELECT c.timeline_id,c.visibility FROM capsules c
		JOIN capsule_sync_state s ON s.capsule_id=c.id AND s.deleted_at IS NULL
		JOIN members m ON m.timeline_id=c.timeline_id AND m.user_id=?
		WHERE c.id=? AND (c.visibility<>'private' OR c.author_id=?)`, userID, capsuleID, userID).
		Scan(&timelineID, &visibility)
	if err != nil {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	type member struct {
		ID   string `json:"id"`
		Name string `json:"name"`
	}
	items := []member{}
	if visibility != "private" {
		rows, err := a.db.Query(`SELECT u.id,u.name FROM members m JOIN users u ON u.id=m.user_id
			WHERE m.timeline_id=? AND u.id<>? ORDER BY u.name,u.id`, timelineID, userID)
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		defer rows.Close()
		for rows.Next() {
			var item member
			if err := rows.Scan(&item.ID, &item.Name); err != nil {
				jsonOut(w, http.StatusInternalServerError, nil)
				return
			}
			items = append(items, item)
		}
		if rows.Err() != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
	}
	jsonOut(w, http.StatusOK, map[string]any{"items": items})
}

func isCommentImage(path string) bool {
	file, err := os.Open(path)
	if err != nil {
		return false
	}
	defer file.Close()
	var header [512]byte
	n, err := io.ReadFull(file, header[:])
	if (err != nil && err != io.ErrUnexpectedEOF) || n == 0 {
		return false
	}
	if strings.HasPrefix(http.DetectContentType(header[:n]), "image/") {
		return true
	}
	if n >= 12 && string(header[4:8]) == "ftyp" {
		switch string(header[8:12]) {
		case "avif", "avis", "heic", "heix", "hevc", "hevx", "mif1", "msf1":
			return true
		}
	}
	return false
}
