package main

import (
	"context"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"strings"
	"time"
)

type davMultiStatus struct {
	Responses []struct {
		Href  string `xml:"href"`
		Props []struct {
			ResourceType struct {
				Collection *struct{} `xml:"collection"`
			} `xml:"resourcetype"`
			Length      string `xml:"getcontentlength"`
			Modified    string `xml:"getlastmodified"`
			ContentType string `xml:"getcontenttype"`
		} `xml:"propstat>prop"`
	} `xml:"response"`
}

type davEntry struct {
	Name        string `json:"name"`
	Path        string `json:"path"`
	Directory   bool   `json:"directory"`
	Size        int64  `json:"size"`
	Modified    string `json:"modified,omitempty"`
	ContentType string `json:"contentType,omitempty"`
	PreviewURL  string `json:"previewUrl,omitempty"`
}

func (a *app) webDAVBrowse(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	if r.Method == http.MethodGet {
		if r.URL.Path == "/api/v1/media-sources/webdav" {
			rows, err := a.db.Query("SELECT id,name,preview_enabled FROM webdav_sources WHERE enabled=1 ORDER BY name")
			if err != nil {
				jsonOut(w, 500, nil)
				return
			}
			defer rows.Close()
			items := []map[string]any{}
			for rows.Next() {
				var id, name string
				var previewEnabled bool
				if rows.Scan(&id, &name, &previewEnabled) == nil {
					items = append(items, map[string]any{"id": id, "name": name, "previewEnabled": previewEnabled})
				}
			}
			jsonOut(w, 200, map[string]any{"items": items})
			return
		}
		if sourceID, suffix, found := strings.Cut(strings.TrimPrefix(r.URL.Path, "/api/v1/media-sources/webdav/"), "/"); found && suffix == "search" {
			a.webDAVSearch(w, r, u.ID, sourceID)
			return
		}
		id, rel, valid := parseDAVRoute(r.URL.Path)
		if !valid {
			jsonOut(w, 404, nil)
			return
		}
		if !a.canUseDAV(u.ID, id) {
			jsonOut(w, 403, map[string]string{"error": "无权访问此 WebDAV 来源"})
			return
		}
		entries, err := a.listDAV(r.Context(), id, rel)
		if err != nil {
			jsonOut(w, 502, map[string]string{"error": "读取 WebDAV 目录失败：" + err.Error()})
			return
		}
		if err := a.attachDAVPreviews(r.Context(), id, entries); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		jsonOut(w, 200, map[string]any{"path": rel, "items": entries})
		return
	}
	if r.Method != http.MethodPost {
		jsonOut(w, 405, nil)
		return
	}
	parts := strings.Split(strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/media-sources/webdav/"), "/"), "/")
	if len(parts) != 2 || parts[1] != "import" || parts[0] == "" || !a.canUseDAV(u.ID, parts[0]) {
		jsonOut(w, 403, map[string]string{"error": "无权访问此 WebDAV 来源"})
		return
	}
	sourceID := parts[0]
	var in struct {
		TimelineID string   `json:"timelineId"`
		Paths      []string `json:"paths"`
	}
	if !body(r, &in) || in.TimelineID == "" || len(in.Paths) == 0 || len(in.Paths) > 30 {
		jsonOut(w, 400, map[string]string{"error": "请选择时间线和 1 至 30 个文件"})
		return
	}
	role := a.memberRole(u.ID, in.TimelineID)
	if role != "owner" && role != "editor" {
		jsonOut(w, 403, map[string]string{"error": "只有时间线编辑者可以导入素材"})
		return
	}
	files := make([]davImportFile, 0, len(in.Paths))
	for _, rel := range in.Paths {
		clean, ok := cleanDAVRelative(rel)
		if !ok || clean == "" {
			jsonOut(w, 400, map[string]string{"error": "文件路径无效"})
			return
		}
		files = append(files, davImportFile{path: clean, name: path.Base(clean)})
	}
	a.importDAVFiles(w, r, u.ID, sourceID, files)
}

func parseDAVRoute(value string) (string, string, bool) {
	parts := strings.Split(strings.TrimPrefix(value, "/api/v1/media-sources/webdav/"), "/")
	if len(parts) < 2 || parts[0] == "" || parts[1] != "browse" {
		return "", "", false
	}
	rel := ""
	if len(parts) > 2 {
		rel = strings.Join(parts[2:], "/")
	}
	clean, ok := cleanDAVRelative(rel)
	return parts[0], clean, ok
}

func cleanDAVRelative(value string) (string, bool) {
	if len(value) > 4096 || strings.ContainsAny(value, "\\\x00\r\n") {
		return "", false
	}
	// HTTP and XML callers already provide decoded paths. Check escaped
	// traversal as well, since NAS proxies may apply another decoding pass.
	decoded := value
	for {
		for _, segment := range strings.Split(decoded, "/") {
			if segment == ".." {
				return "", false
			}
		}
		next, err := url.PathUnescape(decoded)
		if err != nil || next == decoded {
			break
		}
		if strings.ContainsAny(next, "\\\x00\r\n") {
			return "", false
		}
		decoded = next
	}
	return strings.TrimPrefix(path.Clean("/"+value), "/"), true
}

func (a *app) canUseDAV(userID, sourceID string) bool {
	var enabled int
	return a.db.QueryRow("SELECT enabled FROM webdav_sources WHERE id=?", sourceID).Scan(&enabled) == nil && enabled == 1 && a.db.QueryRow("SELECT id FROM users WHERE id=?", userID).Scan(new(string)) == nil
}

func (a *app) davCredentials(sourceID string) (webDAVInput, error) {
	var in webDAVInput
	var cipherText string
	var enabled int
	err := a.db.QueryRow("SELECT name,base_url,root_path,username,password_cipher,enabled FROM webdav_sources WHERE id=?", sourceID).Scan(&in.Name, &in.BaseURL, &in.RootPath, &in.Username, &cipherText, &enabled)
	if err != nil {
		return in, err
	}
	if enabled == 0 {
		return in, fmt.Errorf("来源已停用")
	}
	in.Password, err = a.open(cipherText)
	if err != nil {
		return in, fmt.Errorf("无法解密来源凭证")
	}
	return in, nil
}

func davURL(in webDAVInput, rel string) (string, error) {
	root := strings.TrimRight(in.BaseURL, "/") + in.RootPath
	base, err := url.Parse(root)
	if err != nil || (base.Scheme != "http" && base.Scheme != "https") || base.Host == "" || base.User != nil {
		return "", fmt.Errorf("WebDAV 地址无效")
	}
	if rel != "" {
		base.Path = path.Join(base.Path, rel)
	}
	return base.String(), nil
}

func (a *app) davRequest(ctx context.Context, in webDAVInput, method, rel string, depth string) (*http.Response, error) {
	endpoint, err := davURL(in, rel)
	if err != nil {
		return nil, err
	}
	var body io.Reader
	if method == "PROPFIND" {
		body = strings.NewReader(`<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getcontenttype/></d:prop></d:propfind>`)
	}
	req, err := http.NewRequestWithContext(ctx, method, endpoint, body)
	if err != nil {
		return nil, err
	}
	req.SetBasicAuth(in.Username, in.Password)
	if method == "PROPFIND" {
		req.Header.Set("Depth", depth)
		req.Header.Set("Content-Type", "application/xml; charset=utf-8")
	}
	client := http.Client{Timeout: 20 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	if (method == "PROPFIND" && resp.StatusCode != 207 && resp.StatusCode != 200) || (method == "GET" && resp.StatusCode != 200) {
		resp.Body.Close()
		return nil, fmt.Errorf("服务端返回 HTTP %d", resp.StatusCode)
	}
	return resp, nil
}

func (a *app) listDAV(ctx context.Context, sourceID, rel string) ([]davEntry, error) {
	in, err := a.davCredentials(sourceID)
	if err != nil {
		return nil, err
	}
	return a.listDAVDirectory(ctx, in, rel)
}

func (a *app) listDAVDirectory(ctx context.Context, in webDAVInput, rel string) ([]davEntry, error) {
	resp, err := a.davRequest(ctx, in, "PROPFIND", rel, "1")
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	var result davMultiStatus
	if err = xml.NewDecoder(io.LimitReader(resp.Body, 16<<20)).Decode(&result); err != nil {
		return nil, fmt.Errorf("WebDAV 响应格式无效")
	}
	current, _ := davURL(in, rel)
	currentURL, _ := url.Parse(current)
	currentURL.Path = strings.TrimRight(currentURL.Path, "/") + "/"
	rootURL, _ := url.Parse(strings.TrimRight(in.BaseURL, "/") + in.RootPath)
	rootPrefix := strings.TrimRight(rootURL.Path, "/") + "/"
	entries := []davEntry{}
	for _, item := range result.Responses {
		href, err := url.Parse(item.Href)
		if err != nil {
			continue
		}
		if !href.IsAbs() {
			href = currentURL.ResolveReference(href)
		}
		if strings.TrimRight(href.Path, "/") == strings.TrimRight(currentURL.Path, "/") {
			continue
		}
		if !strings.HasPrefix(href.Path, rootPrefix) {
			continue
		}
		clean, ok := cleanDAVRelative(strings.TrimPrefix(href.Path, rootPrefix))
		if !ok || clean == "" || strings.TrimSuffix(path.Dir("/"+clean), "/") != strings.TrimSuffix("/"+rel, "/") {
			continue
		}
		var prop struct {
			ResourceType struct {
				Collection *struct{} `xml:"collection"`
			} `xml:"resourcetype"`
			Length      string `xml:"getcontentlength"`
			Modified    string `xml:"getlastmodified"`
			ContentType string `xml:"getcontenttype"`
		}
		if len(item.Props) > 0 {
			p := item.Props[0]
			prop.ResourceType = p.ResourceType
			prop.Length = p.Length
			prop.Modified = p.Modified
			prop.ContentType = p.ContentType
		}
		var size int64
		_, _ = fmt.Sscan(prop.Length, &size)
		name := path.Base(clean)
		entries = append(entries, davEntry{Name: name, Path: clean, Directory: prop.ResourceType.Collection != nil, Size: size, Modified: prop.Modified, ContentType: prop.ContentType})
	}
	return entries, nil
}
