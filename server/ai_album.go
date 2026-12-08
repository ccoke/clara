package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

type aiAlbumConfig struct {
	DatabasePath   string `json:"databasePath"`
	NASUID         string `json:"nasUid"`
	MediaRoot      string `json:"mediaRoot"`
	WebDAVSourceID string `json:"webdavSourceId"`
}

type aiAlbumMedia struct {
	ID         string `json:"id"`
	PersonID   int64  `json:"personId"`
	Name       string `json:"name"`
	MediaType  string `json:"mediaType"`
	Date       string `json:"date,omitempty"`
	Path       string `json:"path"`
	PreviewURL string `json:"previewUrl,omitempty"`
}

func (a *app) aiAlbumConfig() (aiAlbumConfig, bool, error) {
	var enabled int
	var raw string
	if err := a.db.QueryRow("SELECT enabled,config_json FROM integration_configs WHERE kind='ai-album'").Scan(&enabled, &raw); err != nil {
		return aiAlbumConfig{}, false, err
	}
	var config aiAlbumConfig
	if err := json.Unmarshal([]byte(raw), &config); err != nil {
		return config, false, err
	}
	return config, enabled == 1, nil
}

func openFnNASPhotoDB(file string) (*sql.DB, error) {
	if !filepath.IsAbs(file) {
		return nil, fmt.Errorf("数据库路径必须是绝对路径")
	}
	uri := (&url.URL{Scheme: "file", Path: file}).String() + "?mode=ro&_pragma=query_only(1)"
	db, err := sql.Open("sqlite", uri)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	if err := db.Ping(); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("无法只读打开相册数据库")
	}
	return db, nil
}

func (a *app) probeAIAlbum(c aiAlbumConfig) (map[string]any, error) {
	if c.DatabasePath == "" || c.NASUID == "" || !filepath.IsAbs(c.MediaRoot) || c.WebDAVSourceID == "" {
		return nil, fmt.Errorf("配置不完整")
	}
	db, err := openFnNASPhotoDB(c.DatabasePath)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	var version, people, media, links int
	if err = db.QueryRow("SELECT MAX(version_code) FROM db_version").Scan(&version); err != nil || version != 1008 {
		return nil, fmt.Errorf("不支持此相册数据库版本（需要 1008）")
	}
	if err = db.QueryRow(`SELECT COUNT(*) FROM person p JOIN user u ON u.id=p.user_id WHERE u.nas_uid=? AND p.status=0`, c.NASUID).Scan(&people); err != nil {
		return nil, fmt.Errorf("缺少兼容的人物数据表")
	}
	if err = db.QueryRow(`SELECT COUNT(DISTINCT ph.id) FROM user u JOIN person p ON p.user_id=u.id JOIN face f ON f.person_id=p.id AND f.user_id=p.user_id JOIN user_photo up ON up.id=f.user_photo_id AND up.user_id=f.user_id JOIN photo ph ON ph.id=up.photo_id WHERE u.nas_uid=? AND p.status=0`, c.NASUID).Scan(&media); err != nil {
		return nil, fmt.Errorf("缺少兼容的人脸照片数据表")
	}
	if err = db.QueryRow(`SELECT COUNT(*) FROM (SELECT DISTINCT p.id,ph.id FROM user u JOIN person p ON p.user_id=u.id JOIN face f ON f.person_id=p.id AND f.user_id=p.user_id JOIN user_photo up ON up.id=f.user_photo_id AND up.user_id=f.user_id JOIN photo ph ON ph.id=up.photo_id WHERE u.nas_uid=? AND p.status=0)`, c.NASUID).Scan(&links); err != nil {
		return nil, fmt.Errorf("无法读取人物照片关联")
	}
	if people == 0 || media == 0 || links == 0 {
		return nil, fmt.Errorf("此 NAS UID 没有关联人物和照片，请核对 NAS UID")
	}
	var davEnabled int
	if err = a.db.QueryRow("SELECT enabled FROM webdav_sources WHERE id=?", c.WebDAVSourceID).Scan(&davEnabled); err != nil || davEnabled != 1 {
		return nil, fmt.Errorf("关联的 WebDAV 来源不存在或已停用")
	}
	return map[string]any{"schemaVersion": version, "people": people, "media": media, "personMediaLinks": links}, nil
}

func (a *app) testAIAlbum(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		jsonOut(w, 405, nil)
		return
	}
	var in aiAlbumConfig
	if !body(r, &in) {
		jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
		return
	}
	result, err := a.probeAIAlbum(in)
	if err != nil {
		jsonOut(w, 400, map[string]string{"error": err.Error()})
		return
	}
	jsonOut(w, 200, map[string]any{"status": "ok", "result": result})
}

func (a *app) aiAlbum(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	c, enabled, err := a.aiAlbumConfig()
	if err != nil || !enabled {
		jsonOut(w, 409, map[string]string{"error": "实例管理员尚未配置并启用飞牛 AI 相册"})
		return
	}
	if !a.canUseDAV(u.ID, c.WebDAVSourceID) {
		jsonOut(w, 409, map[string]string{"error": "AI 相册关联的 WebDAV 来源不可用"})
		return
	}
	if r.Method == http.MethodGet {
		switch strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/media-sources/ai-album/"), "/") {
		case "people":
			a.aiAlbumPeople(w, r, u.ID, c)
		case "media":
			a.aiAlbumMediaList(w, r, u.ID, c)
		default:
			jsonOut(w, 404, nil)
		}
		return
	}
	if r.Method == http.MethodPost && strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/media-sources/ai-album/"), "/") == "import" {
		a.aiAlbumImport(w, r, u.ID, c)
		return
	}
	jsonOut(w, 405, nil)
}

func (a *app) aiAlbumPeople(w http.ResponseWriter, r *http.Request, userID string, c aiAlbumConfig) {
	timelineID := r.URL.Query().Get("timelineId")
	if timelineID == "" || a.memberRole(userID, timelineID) == "" {
		jsonOut(w, 403, map[string]string{"error": "无权访问此时间线"})
		return
	}
	db, err := openFnNASPhotoDB(c.DatabasePath)
	if err != nil {
		jsonOut(w, 503, map[string]string{"error": err.Error()})
		return
	}
	defer db.Close()
	rows, err := db.QueryContext(r.Context(), `
		SELECT p.id, p.name, COUNT(DISTINCT ph.id) AS media_count
		FROM person p JOIN user u ON u.id=p.user_id
		LEFT JOIN face f ON f.person_id=p.id AND f.user_id=p.user_id
		LEFT JOIN user_photo up ON up.id=f.user_photo_id AND up.user_id=f.user_id
		LEFT JOIN photo ph ON ph.id=up.photo_id
		WHERE u.nas_uid=? AND p.status=0 AND p.name IS NOT NULL
		GROUP BY p.id,p.name
		ORDER BY media_count DESC,p.name,p.id`, c.NASUID)
	if err != nil {
		jsonOut(w, 503, map[string]string{"error": "读取飞牛人物列表失败"})
		return
	}
	defer rows.Close()
	items := []map[string]any{}
	for rows.Next() {
		var id int64
		var name string
		var count int
		if err = rows.Scan(&id, &name, &count); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		if name = strings.TrimSpace(name); name != "" {
			items = append(items, map[string]any{"id": id, "name": name, "mediaCount": count})
		}
	}
	if err = rows.Err(); err != nil {
		jsonOut(w, 503, map[string]string{"error": "读取飞牛人物列表失败"})
		return
	}
	bound := []int64{}
	bindings, err := a.db.Query("SELECT person_id FROM timeline_ai_people WHERE timeline_id=? ORDER BY person_id", timelineID)
	if err == nil {
		defer bindings.Close()
		for bindings.Next() {
			var id int64
			if bindings.Scan(&id) == nil {
				bound = append(bound, id)
			}
		}
	}
	if r.URL.Query().Get("manage") != "1" {
		allowed := make(map[int64]bool, len(bound))
		for _, id := range bound {
			allowed[id] = true
		}
		filtered := items[:0]
		for _, item := range items {
			if allowed[item["id"].(int64)] {
				filtered = append(filtered, item)
			}
		}
		items = filtered
	}
	jsonOut(w, 200, map[string]any{"items": items, "boundPersonIds": bound})
}

func (a *app) aiAlbumMediaList(w http.ResponseWriter, r *http.Request, userID string, c aiAlbumConfig) {
	query := r.URL.Query()
	timelineID := query.Get("timelineId")
	personID, parseErr := strconv.ParseInt(query.Get("personId"), 10, 64)
	if timelineID == "" || a.memberRole(userID, timelineID) == "" || parseErr != nil || personID < 1 {
		jsonOut(w, 400, map[string]string{"error": "请选择有效的时间线和人物"})
		return
	}
	var bindingCount, bound int
	_ = a.db.QueryRow("SELECT COUNT(*) FROM timeline_ai_people WHERE timeline_id=?", timelineID).Scan(&bindingCount)
	_ = a.db.QueryRow("SELECT COUNT(*) FROM timeline_ai_people WHERE timeline_id=? AND person_id=?", timelineID, personID).Scan(&bound)
	if bindingCount == 0 {
		jsonOut(w, 403, map[string]string{"error": "请先在时间线管理中关联 AI 相册人物"})
		return
	}
	if bound == 0 {
		jsonOut(w, 403, map[string]string{"error": "该人物未关联到当前时间线"})
		return
	}
	kind := query.Get("kind")
	if kind != "" && kind != "all" && kind != "image" && kind != "video" {
		jsonOut(w, 400, map[string]string{"error": "素材类型无效"})
		return
	}
	var date time.Time
	if value := query.Get("date"); value != "" {
		var err error
		date, err = time.Parse(time.DateOnly, value)
		if err != nil || date.Year() < 1 || date.Format(time.DateOnly) != value {
			jsonOut(w, 400, map[string]string{"error": "筛选日期无效"})
			return
		}
	}
	offset, limit := 0, 500
	if value := query.Get("offset"); value != "" {
		var err error
		offset, err = strconv.Atoi(value)
		if err != nil || offset < 0 {
			jsonOut(w, 400, map[string]string{"error": "分页位置无效"})
			return
		}
	}
	if value := query.Get("limit"); value != "" {
		var err error
		limit, err = strconv.Atoi(value)
		if err != nil || limit < 1 || limit > 500 {
			jsonOut(w, 400, map[string]string{"error": "分页大小必须在 1 到 500 之间"})
			return
		}
	}
	db, err := openFnNASPhotoDB(c.DatabasePath)
	if err != nil {
		jsonOut(w, 503, map[string]string{"error": err.Error()})
		return
	}
	defer db.Close()
	rows, err := queryAIAlbumMedia(r.Context(), db, c.NASUID, personID, date, offset)
	if err != nil {
		jsonOut(w, 503, map[string]string{"error": "读取飞牛相册媒体失败"})
		return
	}
	defer rows.Close()
	var previewEnabled bool
	if err = a.db.QueryRowContext(r.Context(), "SELECT preview_enabled FROM webdav_sources WHERE id=? AND enabled=1", c.WebDAVSourceID).Scan(&previewEnabled); err != nil {
		jsonOut(w, 409, map[string]string{"error": "AI 相册关联的 WebDAV 来源不可用"})
		return
	}
	items := make([]aiAlbumMedia, 0, limit)
	var nextOffset *int
	for rows.Next() {
		rowOffset := offset
		offset++
		var item aiAlbumMedia
		var fileType, date, fullPath string
		if err = rows.Scan(&item.ID, &item.Name, &fileType, &date, &fullPath); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		rel, relErr := filepath.Rel(filepath.Clean(c.MediaRoot), filepath.Clean(fullPath))
		if relErr != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
			continue
		}
		item.Path, item.Date, item.PersonID = filepath.ToSlash(rel), date, personID
		item.MediaType = albumMediaType(item.Name, fileType)
		if item.MediaType == "" || (kind != "" && kind != "all" && item.MediaType != kind) {
			continue
		}
		if len(items) == limit {
			nextOffset = &rowOffset
			break
		}
		if previewEnabled {
			var version int64
			if a.db.QueryRowContext(r.Context(), "SELECT updated_at FROM webdav_previews WHERE source_id=? AND remote_path=?", c.WebDAVSourceID, item.Path).Scan(&version) == nil {
				item.PreviewURL = "/api/v1/media-sources/webdav-preview/" + c.WebDAVSourceID + "?path=" + url.QueryEscape(item.Path) + "&v=" + strconv.FormatInt(version, 10)
			}
		}
		items = append(items, item)
	}
	if err = rows.Err(); err != nil {
		jsonOut(w, 503, map[string]string{"error": "读取飞牛相册媒体失败"})
		return
	}
	jsonOut(w, 200, map[string]any{
		"items": items, "limit": limit, "nextOffset": nextOffset,
		"source": map[string]any{"id": c.WebDAVSourceID, "previewEnabled": previewEnabled},
	})
}

func queryAIAlbumMedia(ctx context.Context, db *sql.DB, uid string, personID int64, date time.Time, offset int) (*sql.Rows, error) {
	query := `SELECT ph.id, ph.file_name, COALESCE(ph.file_type,''), MAX(COALESCE(up.date_time,'')), ph.file_path` +
		aiAlbumIndexedPhotoJoin + `
		WHERE u.nas_uid=? AND p.id=? AND ph.file_path IS NOT NULL AND ph.file_name IS NOT NULL`
	args := []any{uid, personID}
	if !date.IsZero() {
		var columns int
		if err := db.QueryRowContext(ctx, "SELECT COUNT(*) FROM pragma_table_info('user_photo') WHERE name IN ('year','month','day')").Scan(&columns); err != nil {
			return nil, err
		}
		const rawDate = "replace(substr(up.date_time,1,10),':','-')=?"
		if columns == 3 {
			// fnOS stores the local calendar day separately from the raw
			// timestamp. Prefer it when available, including around midnight.
			query += ` AND ((up.year=? AND up.month=? AND up.day=?) OR
				((COALESCE(up.year,0)<1 OR COALESCE(up.month,0) NOT BETWEEN 1 AND 12
				   OR COALESCE(up.day,0) NOT BETWEEN 1 AND 31) AND ` + rawDate + `))`
			args = append(args, date.Year(), int(date.Month()), date.Day())
		} else {
			query += " AND " + rawDate
		}
		args = append(args, date.Format(time.DateOnly))
	}
	// The offset counts raw candidates. The caller classifies and checks
	// paths before applying the page size to selectable results.
	query += ` GROUP BY ph.id, ph.file_name, ph.file_type, ph.file_path
		ORDER BY MAX(COALESCE(up.date_time,'')) DESC, ph.id DESC LIMIT -1 OFFSET ?`
	return db.QueryContext(ctx, query, append(args, offset)...)
}

func albumMediaType(name, fileType string) string {
	ext := strings.ToLower(strings.TrimPrefix(filepath.Ext(name), "."))
	if strings.Contains(" jpg jpeg png heic heif webp gif bmp tif tiff raw dng ", " "+ext+" ") {
		return "image"
	}
	if strings.Contains(" mp4 mov m4v avi mkv 3gp mts m2ts webm ", " "+ext+" ") {
		return "video"
	}
	if fileType == "video" && ext != "" {
		return "video"
	}
	return ""
}

func (a *app) aiAlbumImport(w http.ResponseWriter, r *http.Request, userID string, c aiAlbumConfig) {
	var in struct {
		TimelineID string   `json:"timelineId"`
		PersonID   int64    `json:"personId"`
		MediaIDs   []string `json:"mediaIds"`
	}
	if !body(r, &in) || in.TimelineID == "" || in.PersonID < 1 || len(in.MediaIDs) == 0 || len(in.MediaIDs) > 30 {
		jsonOut(w, 400, map[string]string{"error": "请选择时间线、人物和 1 至 30 个文件"})
		return
	}
	role := a.memberRole(userID, in.TimelineID)
	if role != "owner" && role != "editor" {
		jsonOut(w, 403, map[string]string{"error": "只有时间线所有者或编辑者可以导入"})
		return
	}
	var bindingCount, bound int
	_ = a.db.QueryRow("SELECT COUNT(*) FROM timeline_ai_people WHERE timeline_id=?", in.TimelineID).Scan(&bindingCount)
	_ = a.db.QueryRow("SELECT COUNT(*) FROM timeline_ai_people WHERE timeline_id=? AND person_id=?", in.TimelineID, in.PersonID).Scan(&bound)
	if bindingCount == 0 {
		jsonOut(w, 403, map[string]string{"error": "请先在时间线管理中关联 AI 相册人物"})
		return
	}
	if bound == 0 {
		jsonOut(w, 403, map[string]string{"error": "该人物未关联到当前时间线"})
		return
	}
	db, err := openFnNASPhotoDB(c.DatabasePath)
	if err != nil {
		jsonOut(w, 503, map[string]string{"error": err.Error()})
		return
	}
	defer db.Close()
	files := make([]davImportFile, 0, len(in.MediaIDs))
	for _, mediaID := range in.MediaIDs {
		var name, fullPath string
		var fileType string
		err = db.QueryRow(`SELECT ph.file_name,ph.file_type,ph.file_path FROM user u JOIN person p ON p.user_id=u.id JOIN face f ON f.person_id=p.id AND f.user_id=p.user_id JOIN user_photo up ON up.id=f.user_photo_id AND up.user_id=f.user_id JOIN photo ph ON ph.id=up.photo_id WHERE u.nas_uid=? AND p.status=0 AND p.id=? AND ph.id=? LIMIT 1`, c.NASUID, in.PersonID, mediaID).Scan(&name, &fileType, &fullPath)
		if err != nil {
			jsonOut(w, 404, map[string]string{"error": "部分照片已不在所选人物相册中，请刷新列表"})
			return
		}
		rel, relErr := filepath.Rel(filepath.Clean(c.MediaRoot), filepath.Clean(fullPath))
		if relErr != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
			jsonOut(w, 400, map[string]string{"error": "照片不在配置的飞牛媒体根目录内"})
			return
		}
		if albumMediaType(name, fileType) == "" {
			continue
		}
		clean, pathOK := cleanDAVRelative(filepath.ToSlash(rel))
		if !pathOK || clean == "" {
			jsonOut(w, 400, map[string]string{"error": "照片路径无效"})
			return
		}
		files = append(files, davImportFile{path: clean, name: name})
	}
	a.importDAVFiles(w, r, userID, c.WebDAVSourceID, files)
}

func (a *app) timelineAIPeople(w http.ResponseWriter, r *http.Request, userID, timelineID string) {
	if a.memberRole(userID, timelineID) != "owner" {
		jsonOut(w, 403, map[string]string{"error": "只有时间线所有者可以绑定相册人物"})
		return
	}
	if r.Method == http.MethodGet {
		c, enabled, err := a.aiAlbumConfig()
		if err != nil || !enabled {
			jsonOut(w, 409, map[string]string{"error": "请先配置并启用飞牛 AI 相册"})
			return
		}
		if !a.canUseDAV(userID, c.WebDAVSourceID) {
			jsonOut(w, 409, map[string]string{"error": "AI 相册 WebDAV 来源不可用"})
			return
		}
		w.Header().Set("Content-Type", "application/json")
		query := r.URL.Query()
		query.Set("timelineId", timelineID)
		query.Set("manage", "1")
		r.URL.RawQuery = query.Encode()
		a.aiAlbumPeople(w, r, userID, c)
		return
	}
	if r.Method != http.MethodPut {
		jsonOut(w, 405, nil)
		return
	}
	c, enabled, err := a.aiAlbumConfig()
	if err != nil || !enabled {
		jsonOut(w, 409, map[string]string{"error": "请先配置并启用飞牛 AI 相册"})
		return
	}
	var in struct {
		PersonIDs []int64 `json:"personIds"`
	}
	if !body(r, &in) || len(in.PersonIDs) > 200 {
		jsonOut(w, 400, map[string]string{"error": "人物列表无效"})
		return
	}
	db, err := openFnNASPhotoDB(c.DatabasePath)
	if err != nil {
		jsonOut(w, 503, map[string]string{"error": err.Error()})
		return
	}
	defer db.Close()
	for _, personID := range in.PersonIDs {
		var count int
		if personID < 1 || db.QueryRow(`SELECT COUNT(*) FROM person p JOIN user u ON u.id=p.user_id WHERE u.nas_uid=? AND p.id=? AND p.status=0`, c.NASUID, personID).Scan(&count) != nil || count != 1 {
			jsonOut(w, 400, map[string]string{"error": "人物列表包含无效项目"})
			return
		}
	}
	tx, err := a.db.Begin()
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer tx.Rollback()
	if _, err = tx.Exec("DELETE FROM timeline_ai_people WHERE timeline_id=?", timelineID); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	for _, personID := range in.PersonIDs {
		if _, err = tx.Exec("INSERT INTO timeline_ai_people(timeline_id,person_id) VALUES(?,?)", timelineID, personID); err != nil {
			jsonOut(w, 500, nil)
			return
		}
	}
	if err = tx.Commit(); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 200, map[string]any{"saved": true, "personIds": in.PersonIDs})
}
