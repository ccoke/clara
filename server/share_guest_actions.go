package main

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"mime"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"unicode"
)

const shareGuestLikesMigration = `
CREATE TABLE share_guest_likes (
	share_id TEXT NOT NULL REFERENCES shares(id) ON DELETE CASCADE,
	capsule_id TEXT NOT NULL REFERENCES capsules(id) ON DELETE CASCADE,
	visitor_key TEXT NOT NULL,
	PRIMARY KEY (share_id,capsule_id,visitor_key)
);
`

const shareGuestCookieName = "clara_share_visitor"

func shareVisitor(r *http.Request) string {
	cookie, err := r.Cookie(shareGuestCookieName)
	if err != nil || len(cookie.Value) != 64 {
		return ""
	}
	if _, err := hex.DecodeString(cookie.Value); err != nil {
		return ""
	}
	return cookie.Value
}

func (a *app) shareVisitorKey(token, visitor string) string {
	if visitor == "" {
		return ""
	}
	mac := hmac.New(sha256.New, a.key)
	mac.Write([]byte("clara-share-guest-like\x00" + token + "\x00" + visitor))
	return hex.EncodeToString(mac.Sum(nil))
}

func newShareVisitor() string {
	var random [32]byte
	if _, err := rand.Read(random[:]); err != nil {
		return ""
	}
	return hex.EncodeToString(random[:])
}

func (a *app) setShareVisitor(w http.ResponseWriter, r *http.Request, visitor string) {
	origin, _ := url.Parse(a.publicOrigin())
	secure := r.TLS != nil || (origin != nil && origin.Scheme == "https" && strings.EqualFold(origin.Host, r.Host))
	http.SetCookie(w, &http.Cookie{
		Name: shareGuestCookieName, Value: visitor, Path: "/s/", HttpOnly: true,
		Secure: secure, SameSite: http.SameSiteStrictMode, MaxAge: 365 * 24 * 60 * 60,
	})
}

const activeShareGuestCapsule = `SELECT sh.id FROM shares sh
	JOIN share_visible_capsules v ON v.share_id=sh.id
	WHERE sh.token=? AND v.capsule_id=? AND sh.revoked_at IS NULL
	AND (sh.expires_at IS NULL OR sh.expires_at>?)`

func (a *app) shareGuestLike(w http.ResponseWriter, r *http.Request, token, capsuleID string) {
	if r.Method != http.MethodPut && r.Method != http.MethodDelete {
		w.Header().Set("Allow", "PUT, DELETE")
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	if r.URL.Query().Get("preview") == "1" {
		jsonOut(w, http.StatusForbidden, map[string]string{"error": "预览中无法点赞"})
		return
	}
	if site := r.Header.Get("Sec-Fetch-Site"); site != "" && site != "same-origin" && site != "none" {
		jsonOut(w, http.StatusForbidden, nil)
		return
	}
	if origin := r.Header.Get("Origin"); origin != "" {
		u, err := url.Parse(origin)
		if err != nil || !strings.EqualFold(u.Host, r.Host) || (u.Scheme != "http" && u.Scheme != "https") {
			jsonOut(w, http.StatusForbidden, nil)
			return
		}
	}
	visitor := shareVisitor(r)
	if visitor == "" {
		// An anonymous new browser receives its identifier only after a successful like.
		visitor = newShareVisitor()
		if visitor == "" {
			jsonOut(w, http.StatusServiceUnavailable, nil)
			return
		}
	}
	key := a.shareVisitorKey(token, visitor)
	ctx := r.Context()
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		jsonOut(w, http.StatusServiceUnavailable, nil)
		return
	}
	defer tx.Rollback()
	if r.Method == http.MethodPut {
		_, err = tx.ExecContext(ctx, `INSERT OR IGNORE INTO share_guest_likes(share_id,capsule_id,visitor_key)
			SELECT id,?,? FROM (`+activeShareGuestCapsule+`)`, capsuleID, key, token, capsuleID, now())
	} else {
		_, err = tx.ExecContext(ctx, `DELETE FROM share_guest_likes
			WHERE capsule_id=? AND visitor_key=? AND share_id=(`+activeShareGuestCapsule+`)`, capsuleID, key, token, capsuleID, now())
	}
	if err != nil {
		jsonOut(w, http.StatusServiceUnavailable, nil)
		return
	}
	var likes int
	var likedByMe bool
	err = tx.QueryRowContext(ctx, `SELECT COUNT(l.visitor_key),COALESCE(MAX(l.visitor_key=?),0)
		FROM (`+activeShareGuestCapsule+`) sh LEFT JOIN share_guest_likes l
		ON l.share_id=sh.id AND l.capsule_id=? GROUP BY sh.id`, key, token, capsuleID, now(), capsuleID).
		Scan(&likes, &likedByMe)
	if errors.Is(err, sql.ErrNoRows) {
		jsonOut(w, http.StatusNotFound, map[string]string{"error": "胶囊已不可查看"})
		return
	}
	if err != nil || tx.Commit() != nil {
		jsonOut(w, http.StatusServiceUnavailable, nil)
		return
	}
	if r.Method == http.MethodPut && shareVisitor(r) == "" {
		a.setShareVisitor(w, r, visitor)
	}
	jsonOut(w, http.StatusOK, map[string]any{"likes": likes, "likedByMe": likedByMe})
}

func sharedMediaName(name string) string {
	name = filepath.Base(strings.ReplaceAll(name, "\\", "/"))
	name = strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			return -1
		}
		return r
	}, name))
	if chars := []rune(name); len(chars) > 120 {
		name = string(chars[:120])
	}
	if name == "" || name == "." || name == ".." || name == "/" {
		return "清来分享素材"
	}
	return name
}

func (a *app) shareMediaDownload(w http.ResponseWriter, r *http.Request, token, mediaID string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var shareID string
	if a.db.QueryRowContext(r.Context(), "SELECT id FROM shares WHERE token=?", token).Scan(&shareID) != nil {
		http.NotFound(w, r)
		return
	}
	path, name, err := a.authorizedSharedMediaPath(mediaID, shareID)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	file, err := os.Open(path)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
		http.NotFound(w, r)
		return
	}
	// Check the share again immediately before serving the opened original.
	if current, _, err := a.authorizedSharedMediaPath(mediaID, shareID); err != nil || current != path {
		http.NotFound(w, r)
		return
	}
	kind := davMediaTypes[strings.ToLower(filepath.Ext(name))]
	if kind == "" {
		kind = "application/octet-stream"
	}
	filename := sharedMediaName(name)
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Content-Type", kind)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": filename}))
	http.ServeContent(w, r, filename, info.ModTime(), file)
}
