package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"fmt"
	"image"
	_ "image/jpeg"
	"image/png"
	"io"
	"mime/multipart"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	stickerFileLimit  = 1 << 20
	stickerPackLimit  = 30
	stickerStoreLimit = 100 << 20
)

func sanitizeSticker(raw []byte) ([]byte, error) {
	decodedInput := raw
	if len(raw) >= 12 && string(raw[:4]) == "RIFF" && string(raw[8:12]) == "WEBP" {
		converted, err := staticWebPToPNG(raw)
		if err != nil {
			return nil, err
		}
		decodedInput = converted
	}
	config, format, err := image.DecodeConfig(bytes.NewReader(decodedInput))
	if err != nil || (format != "png" && format != "jpeg") || config.Width < 1 || config.Height < 1 || config.Width > 1024 || config.Height > 1024 {
		return nil, fmt.Errorf("仅接受解码尺寸不超过 1024×1024 的JPG、PNG 或静态 WebP")
	}
	decoded, _, err := image.Decode(bytes.NewReader(decodedInput))
	if err != nil {
		return nil, fmt.Errorf("贴纸图片无法安全解码")
	}
	var sanitized bytes.Buffer
	if err = png.Encode(&sanitized, decoded); err != nil || sanitized.Len() > stickerFileLimit {
		return nil, fmt.Errorf("贴纸安全重编码后超过 1 MiB 或无法编码")
	}
	return sanitized.Bytes(), nil
}

func staticWebPToPNG(raw []byte) ([]byte, error) {
	tmp, err := os.CreateTemp("", "clara-sticker-*.webp")
	if err != nil {
		return nil, err
	}
	path := tmp.Name()
	defer os.Remove(path)
	if err = tmp.Chmod(0600); err == nil {
		_, err = tmp.Write(raw)
	}
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	probe, err := exec.CommandContext(ctx, "ffprobe", "-v", "error", "-select_streams", "v:0", "-count_frames", "-show_entries", "stream=width,height,nb_read_frames", "-of", "csv=p=0", path).Output()
	if err != nil {
		return nil, fmt.Errorf("WebP 无法校验为静态图片")
	}
	fields := strings.Split(strings.TrimSpace(string(probe)), ",")
	if len(fields) != 3 {
		return nil, fmt.Errorf("WebP 帧信息无效")
	}
	width, widthErr := strconv.Atoi(fields[0])
	height, heightErr := strconv.Atoi(fields[1])
	frames, framesErr := strconv.Atoi(fields[2])
	if widthErr != nil || heightErr != nil || framesErr != nil || width < 1 || height < 1 || width > 1024 || height > 1024 || frames != 1 {
		return nil, fmt.Errorf("仅接受单帧且解码尺寸不超过 1024×1024 的静态 WebP")
	}
	ctx, cancel = context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	pngBytes, err := exec.CommandContext(ctx, "ffmpeg", "-v", "error", "-i", path, "-frames:v", "1", "-f", "image2pipe", "-vcodec", "png", "pipe:1").Output()
	if err != nil || len(pngBytes) == 0 || len(pngBytes) > 4<<20 {
		return nil, fmt.Errorf("WebP 解码失败或图像解压数据过大")
	}
	return pngBytes, nil
}

const stickerCollectionsMigration = `
ALTER TABLE sticker_packs ADD COLUMN archived INTEGER NOT NULL DEFAULT 0;
ALTER TABLE sticker_versions ADD COLUMN archived INTEGER NOT NULL DEFAULT 0;
CREATE INDEX comments_recent_stickers ON comments(user_id,created_at DESC) WHERE sticker_id<>'';
`

type stickerEntry struct {
	ID       string `json:"id"`
	Version  int    `json:"version"`
	PackID   string `json:"packId"`
	Pack     string `json:"pack"`
	Name     string `json:"name"`
	AltText  string `json:"altText"`
	MimeType string `json:"mimeType"`
	SHA256   string `json:"sha256"`
	Enabled  bool   `json:"enabled"`
	ImageURL string `json:"imageUrl"`
}

func (s *stickerEntry) setImageURL() {
	s.ImageURL = fmt.Sprintf("/stickers/%s/%d/image", s.ID, s.Version)
}

type stickerCollection struct {
	ID       string         `json:"id"`
	Name     string         `json:"name"`
	Enabled  bool           `json:"enabled"`
	Stickers []stickerEntry `json:"stickers"`
}

const latestStickerVersion = `v.version=(SELECT max(latest.version) FROM sticker_versions latest WHERE latest.sticker_id=v.sticker_id)`

func (a *app) stickerCollections(admin bool) ([]stickerCollection, []stickerEntry, error) {
	rows, err := a.db.Query(`
		SELECT p.id,p.name,p.enabled,coalesce(v.sticker_id,''),coalesce(v.version,0),
			coalesce(v.name,''),coalesce(v.alt_text,''),coalesce(v.mime_type,''),
			coalesce(v.sha256,''),coalesce(v.enabled,0)
		FROM sticker_packs p
		LEFT JOIN sticker_versions v ON v.pack_id=p.id AND v.archived=0
			AND `+latestStickerVersion+` AND (? OR v.enabled=1)
		WHERE p.archived=0 AND (? OR p.enabled=1)
		ORDER BY p.name,p.id,v.name,v.sticker_id`, admin, admin)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()

	packs := []stickerCollection{}
	items := []stickerEntry{}
	for rows.Next() {
		var s stickerEntry
		var packEnabled bool
		if err := rows.Scan(&s.PackID, &s.Pack, &packEnabled, &s.ID, &s.Version,
			&s.Name, &s.AltText, &s.MimeType, &s.SHA256, &s.Enabled); err != nil {
			return nil, nil, err
		}
		if len(packs) == 0 || packs[len(packs)-1].ID != s.PackID {
			packs = append(packs, stickerCollection{ID: s.PackID, Name: s.Pack, Enabled: packEnabled, Stickers: []stickerEntry{}})
		}
		if s.ID != "" {
			s.setImageURL()
			last := &packs[len(packs)-1]
			last.Stickers = append(last.Stickers, s)
			items = append(items, s)
		}
	}
	return packs, items, rows.Err()
}

func (a *app) stickers(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, map[string]string{"error": "未登录"})
		return
	}
	if r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	packs, items, err := a.stickerCollections(false)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	recent, err := a.recentStickers(u.ID, items)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	jsonOut(w, http.StatusOK, map[string]any{"items": items, "packs": packs, "recent": recent})
}

func (a *app) recentStickers(userID string, available []stickerEntry) ([]stickerEntry, error) {
	recent := []stickerEntry{}
	if len(available) == 0 {
		return recent, nil
	}
	byID := make(map[string]stickerEntry, len(available))
	for _, sticker := range available {
		byID[sticker.ID] = sticker
	}
	rows, err := a.db.Query(`
		SELECT cm.sticker_id FROM comments cm
		JOIN capsules c ON c.id=cm.capsule_id
		JOIN capsule_sync_state s ON s.capsule_id=c.id AND s.deleted_at IS NULL
		JOIN members m ON m.timeline_id=c.timeline_id AND m.user_id=cm.user_id
		WHERE cm.user_id=? AND cm.sticker_id<>'' AND (c.visibility<>'private' OR c.author_id=cm.user_id)
		GROUP BY cm.sticker_id ORDER BY max(cm.created_at) DESC,max(cm.rowid) DESC`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for len(recent) < 24 && rows.Next() {
		var stickerID string
		if err := rows.Scan(&stickerID); err != nil {
			return nil, err
		}
		if sticker, ok := byID[stickerID]; ok {
			recent = append(recent, sticker)
		}
	}
	return recent, rows.Err()
}

func (a *app) adminStickers(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.requireInstanceAdmin(w, r); !ok {
		return
	}
	switch r.Method {
	case http.MethodGet:
		packs, _, err := a.stickerCollections(true)
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		jsonOut(w, http.StatusOK, map[string]any{"items": packs})
	case http.MethodPost:
		a.uploadStickers(w, r, "")
	default:
		jsonOut(w, http.StatusMethodNotAllowed, nil)
	}
}

const adminStickerPacksRoute = "/api/v1/admin/sticker-packs"

func (a *app) adminStickerPacks(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.requireInstanceAdmin(w, r); !ok {
		return
	}
	if r.URL.Path == adminStickerPacksRoute {
		if r.Method != http.MethodPost {
			jsonOut(w, http.StatusMethodNotAllowed, nil)
			return
		}
		a.updateStickerPack(w, r, "")
		return
	}
	path := strings.TrimPrefix(r.URL.Path, adminStickerPacksRoute+"/")
	packID, action, nested := strings.Cut(path, "/")
	switch {
	case packID != "" && !nested && (r.Method == http.MethodPatch || r.Method == http.MethodDelete):
		a.updateStickerPack(w, r, packID)
	case packID != "" && action == "stickers" && r.Method == http.MethodPost:
		a.uploadStickers(w, r, packID)
	default:
		jsonOut(w, http.StatusNotFound, nil)
	}
}

func (a *app) updateStickerPack(w http.ResponseWriter, r *http.Request, packID string) {
	var in struct {
		Name    *string `json:"name"`
		Enabled *bool   `json:"enabled"`
	}
	remove := r.Method == http.MethodDelete
	if !remove {
		r.Body = http.MaxBytesReader(w, r.Body, 4<<10)
		if !body(r, &in) || (in.Name == nil && (packID == "" || in.Enabled == nil)) {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "请输入集合名称或启用状态"})
			return
		}
		if in.Name != nil && !validateStickerText(in.Name, 60) {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "集合名称须为 1 至 60 字"})
			return
		}
	}

	a.stickerMu.Lock()
	defer a.stickerMu.Unlock()
	pack := stickerCollection{ID: packID, Enabled: true, Stickers: []stickerEntry{}}
	if packID != "" {
		err := a.db.QueryRow("SELECT name,enabled FROM sticker_packs WHERE id=? AND archived=0", packID).Scan(&pack.Name, &pack.Enabled)
		if err == sql.ErrNoRows {
			jsonOut(w, http.StatusNotFound, map[string]string{"error": "表情集合不存在"})
			return
		}
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
	}
	if in.Name != nil {
		var duplicate bool
		if err := a.db.QueryRow("SELECT EXISTS(SELECT 1 FROM sticker_packs WHERE name=? AND id<>? AND archived=0)", *in.Name, packID).Scan(&duplicate); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		if duplicate {
			jsonOut(w, http.StatusConflict, map[string]string{"error": "已有同名表情集合"})
			return
		}
		pack.Name = *in.Name
	}
	if in.Enabled != nil {
		pack.Enabled = *in.Enabled
	}
	if remove {
		pack.Enabled = false
	}

	var err error
	status := http.StatusOK
	if packID == "" {
		pack.ID = id("stickerpack")
		_, err = a.db.Exec("INSERT INTO sticker_packs(id,name,enabled,created_at) VALUES(?,?,?,?)", pack.ID, pack.Name, pack.Enabled, now())
		status = http.StatusCreated
	} else {
		_, err = a.db.Exec("UPDATE sticker_packs SET name=?,enabled=?,archived=? WHERE id=?", pack.Name, pack.Enabled, remove, pack.ID)
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	jsonOut(w, status, pack)
}

func validateStickerText(value *string, maxLength int) bool {
	*value = strings.TrimSpace(*value)
	return *value != "" && len([]rune(*value)) <= maxLength
}

type stickerUpload struct {
	name, altText string
	png           []byte
}

type stickerReplacement struct {
	id      string
	version int
}

const stickerReplacementConflict = "表情已变更，请刷新集合后再替换图片"

func readStickerUpload(file *multipart.FileHeader) ([]byte, error) {
	input, err := file.Open()
	if err != nil {
		return nil, err
	}
	defer input.Close()
	raw, err := io.ReadAll(io.LimitReader(input, stickerFileLimit+1))
	if err != nil || len(raw) == 0 || len(raw) > stickerFileLimit {
		return nil, fmt.Errorf("图片须为 1 MiB 以内的 JPG、PNG 或静态 WebP")
	}
	return sanitizeSticker(raw)
}

func (a *app) uploadStickers(w http.ResponseWriter, r *http.Request, packID string) {
	legacy := packID == ""
	limit := stickerPackLimit
	if legacy {
		limit = 1
	}
	r.Body = http.MaxBytesReader(w, r.Body, int64(limit*stickerFileLimit+(64<<10)))
	if err := r.ParseMultipartForm(2 << 20); err != nil {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "请选择 1 MiB 以内的图片，单次最多上传 30 张"})
		return
	}
	defer r.MultipartForm.RemoveAll()

	files := r.MultipartForm.File["file"]
	names := r.MultipartForm.Value["name"]
	alts := r.MultipartForm.Value["altText"]
	replaceIDs := r.MultipartForm.Value["replaceId"]
	replaceVersions := r.MultipartForm.Value["replaceVersion"]
	var replacement *stickerReplacement
	if len(replaceIDs) > 0 || len(replaceVersions) > 0 {
		if legacy || len(files) != 1 || len(replaceIDs) != 1 || len(replaceVersions) != 1 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "替换表情时需要一张图片及表情的当前版本"})
			return
		}
		version, err := strconv.Atoi(replaceVersions[0])
		if err != nil || version < 1 || strings.TrimSpace(replaceIDs[0]) == "" {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "表情 ID 或版本无效"})
			return
		}
		replacement = &stickerReplacement{id: replaceIDs[0], version: version}
	}
	packName := r.FormValue("packName")
	if len(files) == 0 || len(files) > limit ||
		(len(names) != 0 && len(names) != len(files)) || (len(alts) != 0 && len(alts) != len(files)) ||
		(legacy && (!validateStickerText(&packName, 60) || len(names) != 1 || len(alts) != 1)) {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "请选择图片并检查集合名称、表情名称和朗读说明"})
		return
	}

	namesUsed := map[string]bool{}
	uploads := make([]stickerUpload, 0, len(files))
	for i, file := range files {
		name := strings.TrimSpace(strings.TrimSuffix(file.Filename, filepath.Ext(file.Filename)))
		if name == "" {
			name = fmt.Sprintf("表情 %d", i+1)
		}
		if len(names) > 0 {
			name = names[i]
		} else if runes := []rune(name); len(runes) > 60 {
			name = string(runes[:60])
		}
		if !validateStickerText(&name, 60) {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "表情名称须为 1 至 60 字"})
			return
		}
		if namesUsed[name] {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": fmt.Sprintf("本次上传含有同名表情「%s」", name)})
			return
		}
		namesUsed[name] = true
		alt := name
		if len(alts) > 0 {
			alt = alts[i]
		}
		if !validateStickerText(&alt, 120) {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "朗读说明须为 1 至 120 字"})
			return
		}
		sanitized, err := readStickerUpload(file)
		if err != nil {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": fmt.Sprintf("「%s」%s", name, err.Error())})
			return
		}
		uploads = append(uploads, stickerUpload{name: name, altText: alt, png: sanitized})
	}
	items, status, err := a.storeStickers(packID, packName, uploads, legacy, replacement)
	if err != nil {
		if status == http.StatusInternalServerError {
			jsonOut(w, status, nil)
		} else {
			jsonOut(w, status, map[string]string{"error": err.Error()})
		}
		return
	}
	if legacy {
		s := items[0]
		jsonOut(w, status, map[string]any{"id": s.ID, "version": s.Version, "packId": s.PackID, "packName": s.Pack, "name": s.Name, "altText": s.AltText, "sha256": s.SHA256})
		return
	}
	jsonOut(w, status, map[string]any{"items": items})
}

func (a *app) storeStickers(packID, packName string, uploads []stickerUpload, legacy bool, replace *stickerReplacement) ([]stickerEntry, int, error) {
	a.stickerMu.Lock()
	defer a.stickerMu.Unlock()
	failure := http.StatusInternalServerError
	tx, err := a.db.Begin()
	if err != nil {
		return nil, failure, err
	}
	defer tx.Rollback()

	if legacy {
		err = tx.QueryRow("SELECT id FROM sticker_packs WHERE name=? AND archived=0 ORDER BY created_at,id LIMIT 1", packName).Scan(&packID)
		if err == sql.ErrNoRows {
			packID = id("stickerpack")
			_, err = tx.Exec("INSERT INTO sticker_packs(id,name,created_at) VALUES(?,?,?)", packID, packName, now())
		}
	} else {
		err = tx.QueryRow("SELECT name FROM sticker_packs WHERE id=? AND archived=0", packID).Scan(&packName)
		if err == sql.ErrNoRows {
			if replace != nil {
				return nil, http.StatusConflict, fmt.Errorf(stickerReplacementConflict)
			}
			return nil, http.StatusNotFound, fmt.Errorf("表情集合不存在")
		}
	}
	if err != nil {
		return nil, failure, err
	}

	current, err := currentStickers(tx, packID)
	if err != nil {
		return nil, failure, err
	}
	byName := make(map[string]stickerEntry, len(current))
	var target *stickerEntry
	for _, sticker := range current {
		byName[sticker.Name] = sticker
		if replace != nil && sticker.ID == replace.id && sticker.Version == replace.version {
			target = &sticker
		}
	}
	if replace != nil && target == nil {
		return nil, http.StatusConflict, fmt.Errorf(stickerReplacementConflict)
	}
	used, err := stickerBytesUsed(tx)
	if err != nil {
		return nil, failure, err
	}
	dir := filepath.Join(dataDirectory(), "media", "stickers")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, failure, err
	}
	paths := []string{}
	committed := false
	defer func() {
		if !committed {
			for _, path := range paths {
				_ = os.Remove(path)
			}
		}
	}()

	items := make([]stickerEntry, 0, len(uploads))
	count := len(current)
	for _, upload := range uploads {
		digest := sha256.Sum256(upload.png)
		sha := hex.EncodeToString(digest[:])
		sticker, exists := byName[upload.name]
		if target != nil {
			sticker, exists = *target, true
			upload.altText = target.AltText
		}
		if !legacy && exists && sticker.SHA256 == sha && sticker.AltText == upload.altText {
			items = append(items, sticker)
			continue
		}
		if !exists {
			count++
			sticker = stickerEntry{ID: id("sticker"), PackID: packID, Pack: packName, Name: upload.name, MimeType: "image/png", Enabled: true}
			if count > stickerPackLimit {
				return nil, http.StatusConflict, fmt.Errorf("每个集合最多包含 30 个表情")
			}
		} else if legacy {
			sticker.Enabled = true
		}
		used += int64(len(upload.png))
		if used > stickerStoreLimit {
			return nil, http.StatusInsufficientStorage, fmt.Errorf("实例表情总存储上限为 100 MiB")
		}
		sticker.Version++
		sticker.SHA256 = sha
		sticker.AltText = upload.altText
		sticker.setImageURL()
		path := filepath.Join(dir, fmt.Sprintf("%s-v%d.png", sticker.ID, sticker.Version))
		paths = append(paths, path)
		if err := os.WriteFile(path, upload.png, 0600); err != nil {
			return nil, failure, err
		}
		if _, err := tx.Exec(`INSERT INTO sticker_versions(sticker_id,version,pack_id,name,alt_text,mime_type,path,sha256,enabled,created_at)
			VALUES(?,?,?,?,?,?,?,?,?,?)`, sticker.ID, sticker.Version, packID, sticker.Name, sticker.AltText, sticker.MimeType, path, sha, sticker.Enabled, now()); err != nil {
			return nil, failure, err
		}
		items = append(items, sticker)
	}
	if err := tx.Commit(); err != nil {
		return nil, failure, err
	}
	committed = true
	return items, http.StatusCreated, nil
}

func currentStickers(tx *sql.Tx, packID string) ([]stickerEntry, error) {
	rows, err := tx.Query(`
		SELECT v.sticker_id,v.version,p.name,v.name,v.alt_text,v.mime_type,v.sha256,v.enabled
		FROM sticker_versions v JOIN sticker_packs p ON p.id=v.pack_id
		WHERE v.pack_id=? AND v.archived=0 AND `+latestStickerVersion+`
		ORDER BY v.created_at,v.sticker_id`, packID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var items []stickerEntry
	for rows.Next() {
		s := stickerEntry{PackID: packID}
		if err := rows.Scan(&s.ID, &s.Version, &s.Pack, &s.Name, &s.AltText, &s.MimeType, &s.SHA256, &s.Enabled); err != nil {
			return nil, err
		}
		s.setImageURL()
		items = append(items, s)
	}
	return items, rows.Err()
}

func stickerBytesUsed(tx *sql.Tx) (int64, error) {
	rows, err := tx.Query("SELECT DISTINCT path FROM sticker_versions")
	if err != nil {
		return 0, err
	}
	defer rows.Close()
	var used int64
	for rows.Next() {
		var path string
		if err := rows.Scan(&path); err != nil {
			return 0, err
		}
		if info, err := os.Stat(path); err == nil {
			used += info.Size()
		} else if !os.IsNotExist(err) {
			return 0, err
		}
	}
	return used, rows.Err()
}

func (a *app) adminStickerActions(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.requireInstanceAdmin(w, r); !ok {
		return
	}
	stickerID := strings.TrimPrefix(r.URL.Path, "/api/v1/admin/stickers/")
	remove := r.Method == http.MethodDelete
	if stickerID == "" || strings.Contains(stickerID, "/") || (!remove && r.Method != http.MethodPatch) {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	var in struct {
		Name    *string `json:"name"`
		AltText *string `json:"altText"`
		Enabled *bool   `json:"enabled"`
	}
	if !remove {
		r.Body = http.MaxBytesReader(w, r.Body, 4<<10)
		if !body(r, &in) || (in.Name == nil && in.AltText == nil && in.Enabled == nil) {
			jsonOut(w, http.StatusBadRequest, nil)
			return
		}
		if (in.Name != nil && !validateStickerText(in.Name, 60)) || (in.AltText != nil && !validateStickerText(in.AltText, 120)) {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "表情名称须为 1 至 60 字，朗读说明须为 1 至 120 字"})
			return
		}
	}

	a.stickerMu.Lock()
	defer a.stickerMu.Unlock()
	var sticker stickerEntry
	err := a.db.QueryRow(`
		SELECT v.pack_id,v.version,p.name,v.name,v.alt_text,v.mime_type,v.sha256,v.enabled
		FROM sticker_versions v JOIN sticker_packs p ON p.id=v.pack_id
		WHERE v.sticker_id=? AND v.archived=0 AND p.archived=0 AND `+latestStickerVersion, stickerID).
		Scan(&sticker.PackID, &sticker.Version, &sticker.Pack, &sticker.Name, &sticker.AltText, &sticker.MimeType, &sticker.SHA256, &sticker.Enabled)
	if err == sql.ErrNoRows {
		jsonOut(w, http.StatusNotFound, map[string]string{"error": "表情不存在"})
		return
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	nameChanged := in.Name != nil && sticker.Name != *in.Name
	altChanged := in.AltText != nil && sticker.AltText != *in.AltText
	if nameChanged {
		var duplicate bool
		err := a.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM sticker_versions v WHERE v.pack_id=? AND v.name=? AND v.archived=0 AND `+latestStickerVersion+`)`,
			sticker.PackID, *in.Name).Scan(&duplicate)
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		if duplicate {
			jsonOut(w, http.StatusConflict, map[string]string{"error": "集合中已有同名表情"})
			return
		}
		sticker.Name = *in.Name
	}
	if in.AltText != nil {
		sticker.AltText = *in.AltText
	}
	if in.Enabled != nil {
		sticker.Enabled = *in.Enabled
	}
	if remove {
		sticker.Enabled = false
	}
	if nameChanged || altChanged {
		_, err = a.db.Exec(`
			INSERT INTO sticker_versions(sticker_id,version,pack_id,name,alt_text,mime_type,path,sha256,enabled,created_at)
			SELECT sticker_id,version+1,pack_id,?,?,mime_type,path,sha256,?,?
			FROM sticker_versions WHERE sticker_id=? AND version=?`,
			sticker.Name, sticker.AltText, sticker.Enabled, now(), stickerID, sticker.Version)
		sticker.Version++
	} else {
		_, err = a.db.Exec("UPDATE sticker_versions SET enabled=?,archived=? WHERE sticker_id=? AND version=?",
			sticker.Enabled, remove, stickerID, sticker.Version)
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	sticker.ID = stickerID
	sticker.setImageURL()
	jsonOut(w, http.StatusOK, sticker)
}

func (a *app) stickerActions(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	parts := strings.Split(strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/stickers/"), "/"), "/")
	if len(parts) != 3 || parts[2] != "image" || r.Method != http.MethodGet {
		jsonOut(w, 404, nil)
		return
	}
	version, err := strconv.Atoi(parts[1])
	if err != nil || version < 1 {
		jsonOut(w, 404, nil)
		return
	}
	var path, mime string
	var enabled int
	err = a.db.QueryRow(`
		SELECT v.path,v.mime_type,CASE WHEN
			(p.archived=0 AND v.archived=0 AND `+latestStickerVersion+` AND ((p.enabled=1 AND v.enabled=1) OR ?))
			OR EXISTS(
				SELECT 1 FROM comments cm JOIN capsules c ON c.id=cm.capsule_id
				JOIN capsule_sync_state s ON s.capsule_id=c.id
				JOIN members m ON m.timeline_id=c.timeline_id
				WHERE cm.sticker_id=v.sticker_id AND cm.sticker_version=v.version AND s.deleted_at IS NULL
					AND m.user_id=? AND (c.visibility<>'private' OR c.author_id=?)
			) THEN 1 ELSE 0 END
		FROM sticker_versions v JOIN sticker_packs p ON p.id=v.pack_id
		WHERE v.sticker_id=? AND v.version=?`, u.Role == "administrator", u.ID, u.ID, parts[0], version).Scan(&path, &mime, &enabled)
	if err != nil || enabled == 0 {
		jsonOut(w, 404, nil)
		return
	}
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, max-age=300")
	http.ServeFile(w, r, path)
}
