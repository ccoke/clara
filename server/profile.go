package main

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"image"
	_ "image/jpeg"
	"io"
	"net/http"
	"strings"
	"unicode/utf8"

	"golang.org/x/crypto/bcrypt"
)

func (a *app) addAvatarVersion(u *user) {
	_ = a.db.QueryRow("SELECT version FROM profile_avatars WHERE user_id=?", u.ID).Scan(&u.AvatarVersion)
}

func (a *app) profile(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	if r.Method != http.MethodPatch {
		jsonOut(w, 405, nil)
		return
	}
	var input struct{ Name, Login string }
	if !body(r, &input) {
		jsonOut(w, 400, nil)
		return
	}
	name := strings.TrimSpace(input.Name)
	if name == "" || utf8.RuneCountInString(name) > 80 {
		jsonOut(w, 400, map[string]string{"error": "请填写称呼，最多 80 个字符"})
		return
	}
	if login := strings.TrimSpace(input.Login); login != "" && login != u.Login {
		jsonOut(w, 400, map[string]string{"error": "登录账号不可修改"})
		return
	}
	if _, err := a.db.Exec("UPDATE users SET name=? WHERE id=?", name, u.ID); err != nil {
		jsonOut(w, 500, map[string]string{"error": "保存个人资料失败"})
		return
	}
	u.Name = name
	a.addAvatarVersion(&u)
	jsonOut(w, 200, u)
}

func (a *app) profileAvatar(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	switch r.Method {
	case http.MethodGet:
		var data []byte
		var mime string
		err := a.db.QueryRow("SELECT mime,data FROM profile_avatars WHERE user_id=?", u.ID).Scan(&mime, &data)
		if errors.Is(err, sql.ErrNoRows) {
			http.NotFound(w, r)
			return
		}
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
		writeProfileAvatar(w, mime, data)
	case http.MethodPut:
		const limit = 5 << 20
		data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, limit))
		if err != nil {
			jsonOut(w, 413, map[string]string{"error": "头像不能超过 5 MB"})
			return
		}
		config, format, err := image.DecodeConfig(bytes.NewReader(data))
		if err != nil || (format != "jpeg" && format != "png") ||
			config.Width < 1 || config.Height < 1 || config.Width > 8192 || config.Height > 8192 {
			jsonOut(w, 400, map[string]string{"error": "请选择有效的 JPG 或 PNG 图片，边长不超过 8192 像素"})
			return
		}
		digest := sha256.Sum256(data)
		u.AvatarVersion = hex.EncodeToString(digest[:16])
		_, err = a.db.Exec(`INSERT INTO profile_avatars(user_id,version,mime,data) VALUES(?,?,?,?)
			ON CONFLICT(user_id) DO UPDATE SET version=excluded.version,mime=excluded.mime,data=excluded.data`, u.ID, u.AvatarVersion, "image/"+format, data)
		if err != nil {
			jsonOut(w, 500, map[string]string{"error": "保存头像失败"})
			return
		}
		jsonOut(w, 200, u)
	case http.MethodDelete:
		if _, err := a.db.Exec("DELETE FROM profile_avatars WHERE user_id=?", u.ID); err != nil {
			jsonOut(w, 500, map[string]string{"error": "移除头像失败"})
			return
		}
		jsonOut(w, 200, u)
	default:
		jsonOut(w, 405, nil)
	}
}

func (a *app) capsuleCommentAvatar(w http.ResponseWriter, r *http.Request, capsuleID, authorID, viewerID string) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var data []byte
	var mime string
	err := a.db.QueryRowContext(r.Context(), `SELECT p.mime,p.data FROM profile_avatars p
		JOIN capsules c ON c.id=?
		JOIN capsule_sync_state s ON s.capsule_id=c.id AND s.deleted_at IS NULL
		JOIN members m ON m.timeline_id=c.timeline_id AND m.user_id=?
		WHERE p.user_id=? AND (c.visibility<>'private' OR c.author_id=m.user_id)
		AND EXISTS (SELECT 1 FROM comments x WHERE x.capsule_id=c.id AND x.user_id=p.user_id)`, capsuleID, viewerID, authorID).Scan(&mime, &data)
	if errors.Is(err, sql.ErrNoRows) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	writeProfileAvatar(w, mime, data)
}

func writeProfileAvatar(w http.ResponseWriter, mime string, data []byte) {
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	_, _ = w.Write(data)
}

func (a *app) profilePassword(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	if r.Method != http.MethodPatch {
		jsonOut(w, 405, nil)
		return
	}
	var input struct{ CurrentPassword, NewPassword string }
	if !body(r, &input) || len(input.CurrentPassword) == 0 || len(input.NewPassword) < 6 || len(input.NewPassword) > 72 {
		jsonOut(w, 400, map[string]string{"error": "请输入当前密码，新密码需要至少 6 位且最多 72 字节"})
		return
	}
	var oldHash string
	if err := a.db.QueryRow("SELECT password FROM users WHERE id=?", u.ID).Scan(&oldHash); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	if bcrypt.CompareHashAndPassword([]byte(oldHash), []byte(input.CurrentPassword)) != nil {
		jsonOut(w, 400, map[string]string{"error": "当前密码错误"})
		return
	}
	newHash := hash(input.NewPassword)
	tx, err := a.db.Begin()
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer tx.Rollback()
	result, err := tx.Exec("UPDATE users SET password=? WHERE id=? AND password=?", newHash, u.ID, oldHash)
	if err == nil {
		if count, _ := result.RowsAffected(); count != 1 {
			jsonOut(w, 409, map[string]string{"error": "密码已发生变更，请重试"})
			return
		}
		_, err = tx.Exec("DELETE FROM sessions WHERE user_id=? AND token<>?", u.ID, sessionToken(r))
	}
	if err == nil {
		_, err = tx.Exec("DELETE FROM login_security_reauth WHERE token=?", sessionToken(r))
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		jsonOut(w, 500, map[string]string{"error": "修改密码失败"})
		return
	}
	jsonOut(w, 200, map[string]string{"status": "updated"})
}
