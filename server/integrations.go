package main

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"
)

type webDAVSource struct {
	ID             string `json:"id"`
	Name           string `json:"name"`
	BaseURL        string `json:"baseUrl"`
	RootPath       string `json:"rootPath"`
	Username       string `json:"username"`
	PasswordSet    bool   `json:"passwordSet"`
	Enabled        bool   `json:"enabled"`
	PreviewEnabled bool   `json:"previewEnabled"`
	ScanHours      int    `json:"scanHours"`
	NextScanAt     *int64 `json:"nextScanAt,omitempty"` // Unix milliseconds; zero means the first scan is due.
	UpdatedAt      int64  `json:"updatedAt"`
}

func webDAVScanSchedule(enabled, previewEnabled bool, lastScan int64, hours int) *int64 {
	if !enabled || !previewEnabled {
		return nil
	}
	next := nextDAVPreviewScanAt(lastScan, hours)
	return &next
}

type webDAVInput struct {
	Name           string `json:"name"`
	BaseURL        string `json:"baseUrl"`
	RootPath       string `json:"rootPath"`
	Username       string `json:"username"`
	Password       string `json:"password"`
	Enabled        *bool  `json:"enabled"`
	PreviewEnabled *bool  `json:"previewEnabled"`
	ScanHours      int    `json:"scanHours"`
}

func loadIntegrationKey(dir string) ([]byte, error) {
	file := path.Join(dir, "integration.key")
	if key, err := os.ReadFile(file); err == nil {
		if len(key) != 32 {
			return nil, errors.New("integration.key has an invalid length")
		}
		return key, nil
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(file, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		if os.IsExist(err) {
			return loadIntegrationKey(dir)
		}
		return nil, err
	}
	defer f.Close()
	if _, err = f.Write(key); err != nil {
		return nil, err
	}
	return key, nil
}

func (a *app) seal(plain string) (string, error) {
	block, err := aes.NewCipher(a.key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	return base64.RawStdEncoding.EncodeToString(gcm.Seal(nonce, nonce, []byte(plain), nil)), nil
}

func (a *app) open(ciphertext string) (string, error) {
	raw, err := base64.RawStdEncoding.DecodeString(ciphertext)
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(a.key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil || len(raw) < gcm.NonceSize() {
		return "", errors.New("invalid encrypted integration secret")
	}
	plain, err := gcm.Open(nil, raw[:gcm.NonceSize()], raw[gcm.NonceSize():], nil)
	return string(plain), err
}

func (a *app) integrationSettings(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.current(r); !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	u, _ := a.current(r)
	if u.Role != "administrator" {
		jsonOut(w, 403, map[string]string{"error": "仅实例管理员可配置集成"})
		return
	}
	if r.Method != http.MethodGet {
		jsonOut(w, 405, nil)
		return
	}
	rows, err := a.db.Query(`SELECT s.id,s.name,s.base_url,s.root_path,s.username,s.password_cipher,s.enabled,s.preview_enabled,s.scan_hours,s.updated_at,COALESCE(st.last_scan,0)
FROM webdav_sources s LEFT JOIN webdav_preview_state st ON st.source_id=s.id ORDER BY s.updated_at DESC`)
	if err != nil {
		jsonOut(w, 500, map[string]string{"error": "读取 WebDAV 配置失败"})
		return
	}
	defer rows.Close()
	sources := []webDAVSource{}
	for rows.Next() {
		var s webDAVSource
		var enabled, preview int
		var cipherText string
		var lastScan int64
		if err := rows.Scan(&s.ID, &s.Name, &s.BaseURL, &s.RootPath, &s.Username, &cipherText, &enabled, &preview, &s.ScanHours, &s.UpdatedAt, &lastScan); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		s.PasswordSet = cipherText != ""
		s.Enabled = enabled != 0
		s.PreviewEnabled = preview != 0
		s.NextScanAt = webDAVScanSchedule(s.Enabled, s.PreviewEnabled, lastScan, s.ScanHours)
		sources = append(sources, s)
	}
	jsonOut(w, 200, map[string]any{"webdav": sources, "aiAlbum": a.readIntegrationConfig("ai-album"), "aiCopy": a.readIntegrationConfig("ai-copy"), "feishuWebhook": a.readIntegrationConfig("feishu-webhook")})
}

func (a *app) readIntegrationConfig(kind string) map[string]any {
	var enabled int
	var raw, secret string
	err := a.db.QueryRow("SELECT enabled,config_json,secret_cipher FROM integration_configs WHERE kind=?", kind).Scan(&enabled, &raw, &secret)
	if err != nil {
		return map[string]any{"enabled": false, "configured": false}
	}
	var config map[string]any
	_ = json.Unmarshal([]byte(raw), &config)
	return map[string]any{"enabled": enabled != 0, "configured": true, "secretSet": secret != "", "config": config}
}

func (a *app) integrationActions(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	if u.Role != "administrator" {
		jsonOut(w, 403, map[string]string{"error": "仅实例管理员可配置集成"})
		return
	}
	parts := strings.Split(strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/admin/integrations/"), "/"), "/")
	if len(parts) == 2 && parts[0] == "ai-album" && parts[1] == "test" {
		a.testAIAlbum(w, r)
		return
	}
	if len(parts) == 2 && parts[0] == "ai-copy" && parts[1] == "test" {
		a.testAICopy(w, r)
		return
	}
	if len(parts) == 2 && parts[0] == "ai-album" && parts[1] == "discover" {
		a.discoverAIAlbum(w, r)
		return
	}
	if len(parts) == 1 && parts[0] == "webdav" {
		a.webDAVCollection(w, r)
		return
	}
	if len(parts) == 2 && parts[0] == "webdav" && parts[1] == "test" {
		a.webDAVTest(w, r)
		return
	}
	if len(parts) == 2 && parts[0] == "webdav" {
		a.webDAVItem(w, r, parts[1])
		return
	}
	if len(parts) == 1 && (parts[0] == "ai-album" || parts[0] == "ai-copy") {
		a.saveAIConfig(w, r, parts[0])
		return
	}
	if len(parts) == 2 && parts[0] == "feishu-webhook" && parts[1] == "test" {
		a.testFeishuWebhook(w, r)
		return
	}
	if len(parts) == 1 && parts[0] == "feishu-webhook" {
		if r.Method == http.MethodGet {
			a.readFeishuWebhook(w, r)
		} else {
			a.saveFeishuWebhook(w, r)
		}
		return
	}
	jsonOut(w, 404, map[string]string{"error": "集成接口不存在"})
}

func (a *app) adminSettings(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	if u.Role != "administrator" {
		jsonOut(w, 403, map[string]string{"error": "仅实例管理员可修改设置"})
		return
	}
	if strings.TrimPrefix(r.URL.Path, "/api/v1/admin/settings/") != "public-origin" {
		jsonOut(w, 404, nil)
		return
	}
	switch r.Method {
	case http.MethodGet:
		var configured string
		_ = a.db.QueryRow("SELECT value FROM settings WHERE key='public-origin'").Scan(&configured)
		env := strings.TrimRight(os.Getenv("CLARA_PUBLIC_ORIGIN"), "/")
		effective := configured
		source := "instance"
		if env != "" {
			effective = env
			source = "environment"
		}
		jsonOut(w, 200, map[string]any{"publicOrigin": configured, "effectiveOrigin": effective, "source": source, "locked": env != ""})
	case http.MethodPut:
		if os.Getenv("CLARA_PUBLIC_ORIGIN") != "" {
			jsonOut(w, 409, map[string]string{"error": "分享域名由部署环境变量锁定，请移除 CLARA_PUBLIC_ORIGIN 后再从页面修改"})
			return
		}
		var in struct {
			PublicOrigin string `json:"publicOrigin"`
		}
		if !body(r, &in) {
			jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
			return
		}
		origin, err := validatePublicOrigin(in.PublicOrigin)
		if err != nil {
			jsonOut(w, 400, map[string]string{"error": err.Error()})
			return
		}
		_, err = a.db.Exec(`INSERT INTO settings(key,value,updated_at) VALUES('public-origin',?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value,updated_at=excluded.updated_at`, origin, now())
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
		jsonOut(w, 200, map[string]string{"publicOrigin": origin})
	default:
		jsonOut(w, 405, nil)
	}
}

func validatePublicOrigin(value string) (string, error) {
	value = strings.TrimSpace(value)
	if value == "" {
		return "", nil
	}
	u, err := url.ParseRequestURI(value)
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return "", errors.New("分享域名只能包含协议和主机，不能包含账号、路径、查询参数或片段")
	}
	if u.Scheme != "https" {
		ip := net.ParseIP(u.Hostname())
		if u.Scheme != "http" || !(u.Hostname() == "localhost" || (ip != nil && ip.IsLoopback())) {
			return "", errors.New("公网分享地址必须使用 HTTPS；HTTP 仅允许本机回环地址")
		}
	}
	return strings.TrimRight(u.String(), "/"), nil
}

func (a *app) publicOrigin() string {
	if env := strings.TrimRight(os.Getenv("CLARA_PUBLIC_ORIGIN"), "/"); env != "" {
		return env
	}
	var origin string
	_ = a.db.QueryRow("SELECT value FROM settings WHERE key='public-origin'").Scan(&origin)
	return strings.TrimRight(origin, "/")
}

func validateWebDAV(in *webDAVInput) error {
	in.Name = strings.TrimSpace(in.Name)
	in.Username = strings.TrimSpace(in.Username)
	if in.Name == "" || in.Username == "" {
		return errors.New("来源名称和账号必填")
	}
	u, err := url.ParseRequestURI(strings.TrimSpace(in.BaseURL))
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return errors.New("地址必须是无账号密码、无查询参数的 HTTP(S) URL")
	}
	if in.RootPath == "" {
		in.RootPath = "/"
	}
	if !strings.HasPrefix(in.RootPath, "/") || path.Clean(in.RootPath) != in.RootPath || strings.Contains(in.RootPath, "..") {
		return errors.New("授权根目录必须是规范的绝对路径")
	}
	if in.ScanHours == 0 {
		in.ScanHours = 6
	}
	if in.ScanHours != 1 && in.ScanHours != 6 && in.ScanHours != 24 {
		return errors.New("扫描频率仅支持 1、6 或 24 小时")
	}
	return nil
}

func (a *app) webDAVCollection(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		jsonOut(w, 405, nil)
		return
	}
	var in webDAVInput
	if !body(r, &in) {
		jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
		return
	}
	if err := validateWebDAV(&in); err != nil {
		jsonOut(w, 400, map[string]string{"error": err.Error()})
		return
	}
	if in.Password == "" {
		jsonOut(w, 400, map[string]string{"error": "WebDAV 密码必填"})
		return
	}
	secret, err := a.seal(in.Password)
	if err != nil {
		jsonOut(w, 500, map[string]string{"error": "加密 WebDAV 凭证失败"})
		return
	}
	enabled, preview := 1, 0
	if in.Enabled != nil && !*in.Enabled {
		enabled = 0
	}
	if in.PreviewEnabled != nil && *in.PreviewEnabled {
		preview = 1
	}
	item := webDAVSource{ID: id("dav"), Name: in.Name, BaseURL: strings.TrimRight(in.BaseURL, "/"), RootPath: in.RootPath, Username: in.Username, PasswordSet: true, Enabled: enabled == 1, PreviewEnabled: preview == 1, ScanHours: in.ScanHours, UpdatedAt: now()}
	item.NextScanAt = webDAVScanSchedule(item.Enabled, item.PreviewEnabled, 0, item.ScanHours)
	_, err = a.db.Exec("INSERT INTO webdav_sources VALUES(?,?,?,?,?,?,?,?,?,?)", item.ID, item.Name, item.BaseURL, item.RootPath, item.Username, secret, enabled, preview, item.ScanHours, item.UpdatedAt)
	if err != nil {
		jsonOut(w, 500, map[string]string{"error": "保存 WebDAV 来源失败"})
		return
	}
	jsonOut(w, 201, item)
}

func (a *app) webDAVItem(w http.ResponseWriter, r *http.Request, id string) {
	switch r.Method {
	case http.MethodPut:
		var in webDAVInput
		if !body(r, &in) {
			jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
			return
		}
		if err := validateWebDAV(&in); err != nil {
			jsonOut(w, 400, map[string]string{"error": err.Error()})
			return
		}
		var oldCipher string
		if err := a.db.QueryRow("SELECT password_cipher FROM webdav_sources WHERE id=?", id).Scan(&oldCipher); err != nil {
			jsonOut(w, 404, nil)
			return
		}
		if in.Password != "" {
			var err error
			oldCipher, err = a.seal(in.Password)
			if err != nil {
				jsonOut(w, 500, nil)
				return
			}
		}
		enabled, preview := 1, 0
		if in.Enabled != nil && !(*in.Enabled) {
			enabled = 0
		}
		if in.PreviewEnabled != nil && *in.PreviewEnabled {
			preview = 1
		}
		var lastScan int64
		err := a.db.QueryRow(`UPDATE webdav_sources SET name=?,base_url=?,root_path=?,username=?,password_cipher=?,enabled=?,preview_enabled=?,scan_hours=?,updated_at=MAX(updated_at+1,?) WHERE id=?
RETURNING COALESCE((SELECT last_scan FROM webdav_preview_state WHERE source_id=webdav_sources.id),0)`, in.Name, strings.TrimRight(in.BaseURL, "/"), in.RootPath, in.Username, oldCipher, enabled, preview, in.ScanHours, now(), id).Scan(&lastScan)
		if errors.Is(err, sql.ErrNoRows) {
			jsonOut(w, 404, nil)
			return
		}
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
		jsonOut(w, 200, map[string]any{"id": id, "updated": true, "nextScanAt": webDAVScanSchedule(enabled == 1, preview == 1, lastScan, in.ScanHours)})
	case http.MethodDelete:
		previewRows, queryErr := a.db.Query("SELECT preview_path FROM webdav_previews WHERE source_id=?", id)
		if queryErr == nil {
			for previewRows.Next() {
				var previewPath string
				if previewRows.Scan(&previewPath) == nil {
					_ = os.Remove(previewPath)
				}
			}
			previewRows.Close()
		}
		_, _ = a.db.Exec("DELETE FROM webdav_previews WHERE source_id=?", id)
		_, _ = a.db.Exec("DELETE FROM webdav_preview_state WHERE source_id=?", id)
		res, err := a.db.Exec("DELETE FROM webdav_sources WHERE id=?", id)
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
		n, _ := res.RowsAffected()
		if n == 0 {
			jsonOut(w, 404, nil)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	default:
		jsonOut(w, 405, nil)
	}
}

func (a *app) webDAVTest(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		jsonOut(w, 405, nil)
		return
	}
	var in webDAVInput
	if !body(r, &in) {
		jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
		return
	}
	if err := validateWebDAV(&in); err != nil {
		jsonOut(w, 400, map[string]string{"error": err.Error()})
		return
	}
	if in.Password == "" {
		jsonOut(w, 400, map[string]string{"error": "测试连接需要密码"})
		return
	}
	if err := probeWebDAV(r.Context(), in); err != nil {
		jsonOut(w, 502, map[string]string{"error": "WebDAV 连通性测试失败：" + err.Error()})
		return
	}
	jsonOut(w, 200, map[string]any{"ok": true, "readOnly": true})
}

func probeWebDAV(ctx context.Context, in webDAVInput) error {
	endpoint := strings.TrimRight(in.BaseURL, "/") + in.RootPath
	req, err := http.NewRequestWithContext(ctx, "PROPFIND", endpoint, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Depth", "0")
	req.SetBasicAuth(in.Username, in.Password)
	client := &http.Client{Timeout: 8 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	if resp.StatusCode != 207 && resp.StatusCode != 200 {
		return fmt.Errorf("服务端返回 HTTP %d", resp.StatusCode)
	}
	return nil
}

func (a *app) saveAIConfig(w http.ResponseWriter, r *http.Request, kind string) {
	if r.Method != http.MethodPut {
		jsonOut(w, 405, nil)
		return
	}
	var in struct {
		Enabled        bool   `json:"enabled"`
		Provider       string `json:"provider"`
		Endpoint       string `json:"endpoint"`
		Model          string `json:"model"`
		APIKey         string `json:"apiKey"`
		NasURL         string `json:"nasUrl"`
		Account        string `json:"account"`
		Password       string `json:"password"`
		DatabasePath   string `json:"databasePath"`
		NASUID         string `json:"nasUid"`
		MediaRoot      string `json:"mediaRoot"`
		WebDAVSourceID string `json:"webdavSourceId"`
	}
	if !body(r, &in) {
		jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
		return
	}
	var config map[string]any
	var secret string
	switch kind {
	case "ai-copy":
		in.Endpoint = strings.TrimSpace(in.Endpoint)
		in.Model = strings.TrimSpace(in.Model)
		if err := validateAICopyConfig(in.Provider, in.Endpoint, in.Model); err != nil {
			jsonOut(w, 400, map[string]string{"error": err.Error()})
			return
		}
		var err error
		if strings.TrimSpace(in.APIKey) == "" {
			secret, err = a.savedAICopySecret(r.Context(), in.Provider, in.Endpoint)
			if err != nil {
				jsonOut(w, 400, map[string]string{"error": err.Error()})
				return
			}
		} else {
			secret, err = a.seal(in.APIKey)
			if err != nil {
				jsonOut(w, 500, nil)
				return
			}
		}
		config = map[string]any{"provider": in.Provider, "endpoint": in.Endpoint, "model": in.Model}
	case "ai-album":
		in.DatabasePath = strings.TrimSpace(in.DatabasePath)
		in.NASUID = strings.TrimSpace(in.NASUID)
		in.MediaRoot = filepath.Clean(strings.TrimSpace(in.MediaRoot))
		in.WebDAVSourceID = strings.TrimSpace(in.WebDAVSourceID)
		if in.Enabled || in.DatabasePath != "" || in.NASUID != "" || in.WebDAVSourceID != "" {
			if !filepath.IsAbs(in.DatabasePath) || !filepath.IsAbs(in.MediaRoot) || in.NASUID == "" || in.WebDAVSourceID == "" {
				jsonOut(w, 400, map[string]string{"error": "需填写容器内的绝对数据库路径、飞牛 NAS UID、媒体根目录和 WebDAV 来源"})
				return
			}
			probe := aiAlbumConfig{DatabasePath: in.DatabasePath, NASUID: in.NASUID, MediaRoot: in.MediaRoot, WebDAVSourceID: in.WebDAVSourceID}
			var unchangedDisabled bool
			if !in.Enabled {
				saved, _, err := a.aiAlbumConfig()
				unchangedDisabled = err == nil && saved == probe
			}
			if !unchangedDisabled {
				var enabled int
				if err := a.db.QueryRow("SELECT enabled FROM webdav_sources WHERE id=?", in.WebDAVSourceID).Scan(&enabled); err != nil || enabled == 0 {
					jsonOut(w, 400, map[string]string{"error": "请先配置并启用对应的只读 WebDAV 来源"})
					return
				}
				if _, err := a.probeAIAlbum(probe); err != nil {
					jsonOut(w, 400, map[string]string{"error": "飞牛相册数据库检查失败：" + err.Error()})
					return
				}
			}
		}
		config = map[string]any{"provider": "fnnas", "databasePath": in.DatabasePath, "nasUid": in.NASUID, "mediaRoot": in.MediaRoot, "webdavSourceId": in.WebDAVSourceID}
	}
	encoded, _ := json.Marshal(config)
	enabled := 0
	if in.Enabled {
		enabled = 1
	}
	_, err := a.db.Exec(`INSERT INTO integration_configs(kind,enabled,config_json,secret_cipher,updated_at) VALUES(?,?,?,?,?) ON CONFLICT(kind) DO UPDATE SET enabled=excluded.enabled,config_json=excluded.config_json,secret_cipher=CASE WHEN excluded.secret_cipher='' THEN integration_configs.secret_cipher ELSE excluded.secret_cipher END,updated_at=excluded.updated_at`, kind, enabled, string(encoded), secret, now())
	if err != nil {
		jsonOut(w, 500, map[string]string{"error": "保存集成配置失败"})
		return
	}
	jsonOut(w, 200, map[string]any{"saved": true, "enabled": in.Enabled, "secretSet": secret != ""})
}

func (a *app) decryptWebDAVPassword(id string) (string, error) {
	var value string
	if err := a.db.QueryRow("SELECT password_cipher FROM webdav_sources WHERE id=?", id).Scan(&value); err != nil {
		return "", err
	}
	return a.open(value)
}
