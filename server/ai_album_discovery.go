package main

import (
	"context"
	"database/sql"
	"errors"
	"io"
	"net/http"
	"net/url"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const (
	defaultAIAlbumDatabasePath = "/fnnas/photo.db"
	aiAlbumDiscoveryMaxOptions = 12
	aiAlbumDiscoveryTimeout    = 15 * time.Second
)

const aiAlbumIndexedPhotoJoin = `
	FROM user u
	JOIN person p ON p.user_id=u.id AND p.status=0
	JOIN face f ON f.person_id=p.id AND f.user_id=p.user_id
	JOIN user_photo up ON up.id=f.user_photo_id AND up.user_id=f.user_id
	JOIN photo ph ON ph.id=up.photo_id
`

type aiAlbumCandidate struct {
	aiAlbumConfig
	WebDAVSourceName string `json:"webdavSourceName"`
}

func (a *app) discoverAIAlbum(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		jsonOut(w, 405, nil)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 16<<10)
	var in aiAlbumConfig
	if !body(r, &in) {
		jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
		return
	}
	in.DatabasePath = strings.TrimSpace(in.DatabasePath)
	in.NASUID = strings.TrimSpace(in.NASUID)
	in.MediaRoot = strings.TrimSpace(in.MediaRoot)
	in.WebDAVSourceID = strings.TrimSpace(in.WebDAVSourceID)
	if in.DatabasePath == "" {
		in.DatabasePath = defaultAIAlbumDatabasePath
	}
	if !filepath.IsAbs(in.DatabasePath) || (in.MediaRoot != "" && !filepath.IsAbs(in.MediaRoot)) {
		jsonOut(w, 400, map[string]string{"error": "数据库路径和照片本地根目录必须是绝对路径"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), aiAlbumDiscoveryTimeout)
	defer cancel()
	candidates, err := a.findAIAlbumCandidates(ctx, in)
	if ctx.Err() == context.DeadlineExceeded {
		jsonOut(w, 504, map[string]string{"error": "检测超时，请在高级设置中选择 WebDAV 来源或手动填写"})
		return
	}
	if err != nil {
		jsonOut(w, 400, map[string]string{"error": err.Error()})
		return
	}
	jsonOut(w, 200, map[string]any{"candidates": candidates})
}

func (a *app) findAIAlbumCandidates(ctx context.Context, in aiAlbumConfig) ([]aiAlbumCandidate, error) {
	db, err := openFnNASPhotoDB(in.DatabasePath)
	if err != nil {
		return nil, errors.New("无法只读打开相册数据库，请确认已挂载飞牛照片数据库")
	}
	defer db.Close()

	var version int
	if err := db.QueryRowContext(ctx, "SELECT MAX(version_code) FROM db_version").Scan(&version); err != nil || version != 1008 {
		return nil, errors.New("不支持此相册数据库版本（需要 1008）")
	}
	uids, err := aiAlbumDiscoveryOptions(ctx, db,
		"SELECT DISTINCT CAST(u.nas_uid AS TEXT) AS uid"+aiAlbumIndexedPhotoJoin+
			"WHERE u.nas_uid IS NOT NULL AND CAST(u.nas_uid AS TEXT)<>'' AND (?='' OR u.nas_uid=?) ORDER BY uid LIMIT ?",
		in.NASUID, in.NASUID)
	if err != nil {
		return nil, errors.New("无法读取人物照片索引")
	}
	if len(uids) == 0 {
		return nil, errors.New("相册数据库中没有可用的人物照片索引")
	}
	if len(uids) > aiAlbumDiscoveryMaxOptions {
		return nil, errors.New("飞牛相册账号较多，请在高级设置中填写 NAS UID")
	}
	sourceIDs, err := aiAlbumDiscoveryOptions(ctx, a.db,
		"SELECT id FROM webdav_sources WHERE enabled=1 AND (?='' OR id=?) ORDER BY name,id LIMIT ?",
		in.WebDAVSourceID, in.WebDAVSourceID)
	if err != nil {
		return nil, errors.New("读取 WebDAV 配置失败")
	}
	if len(sourceIDs) == 0 {
		return nil, errors.New("请先配置并启用对应的 WebDAV 来源")
	}
	if len(sourceIDs) > aiAlbumDiscoveryMaxOptions {
		return nil, errors.New("WebDAV 来源较多，请在高级设置中选择对应来源")
	}
	sources := make(map[string]webDAVInput, len(sourceIDs))
	for _, id := range sourceIDs {
		source, err := a.davCredentials(id)
		if err == nil {
			sources[id] = source
		}
	}

	var candidates []aiAlbumCandidate
	for _, uid := range uids {
		paths, err := aiAlbumSamplePaths(ctx, db, uid, in.MediaRoot)
		if err != nil {
			return nil, errors.New("无法读取相册文件路径")
		}
		for _, id := range sourceIDs {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			source, ok := sources[id]
			if !ok {
				continue
			}
			roots := aiAlbumDiscoveryRoots(paths, in.MediaRoot, source)
			for _, root := range roots {
				if aiAlbumVerifyRoot(ctx, source, root, paths) {
					candidates = append(candidates, aiAlbumCandidate{
						aiAlbumConfig:    aiAlbumConfig{DatabasePath: in.DatabasePath, NASUID: uid, MediaRoot: root, WebDAVSourceID: id},
						WebDAVSourceName: source.Name,
					})
					break
				}
			}
		}
	}
	if len(candidates) == 0 {
		return nil, errors.New("未找到可读取相册素材的 WebDAV 来源，请在高级设置中核对来源和照片根目录")
	}
	return candidates, nil
}

func aiAlbumDiscoveryOptions(ctx context.Context, db *sql.DB, query, match, compare string) ([]string, error) {
	rows, err := db.QueryContext(ctx, query, match, compare, aiAlbumDiscoveryMaxOptions+1)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var values []string
	for rows.Next() {
		var value string
		if err := rows.Scan(&value); err != nil {
			return nil, err
		}
		values = append(values, value)
	}
	return values, rows.Err()
}

func aiAlbumSamplePaths(ctx context.Context, db *sql.DB, uid, root string) ([]string, error) {
	seen := map[string]bool{}
	var paths []string
	prefix := ""
	if root != "" {
		prefix = strings.TrimRight(filepath.Clean(root), "/") + "/"
	}
	// Sample both ends of the index so a burst of photos from a new location
	// doesn't prevent detection of an older, matching source.
	for _, order := range []string{"DESC", "ASC"} {
		rows, err := db.QueryContext(ctx, `SELECT DISTINCT ph.file_path,ph.file_name,ph.file_type`+aiAlbumIndexedPhotoJoin+
			`WHERE u.nas_uid=? AND ph.file_path IS NOT NULL AND (?='' OR substr(ph.file_path,1,length(?))=?) ORDER BY ph.id `+order+` LIMIT 48`, uid, prefix, prefix, prefix)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var file, name, kind string
			if err := rows.Scan(&file, &name, &kind); err != nil {
				_ = rows.Close()
				return nil, err
			}
			if _, valid := cleanDAVRelative(file); valid && filepath.IsAbs(file) && filepath.Clean(file) == file && albumMediaType(name, kind) != "" && !seen[file] {
				seen[file] = true
				paths = append(paths, file)
			}
		}
		_ = rows.Close()
		if err := rows.Err(); err != nil {
			return nil, err
		}
	}
	return paths, nil
}

func aiAlbumDiscoveryRoots(paths []string, explicit string, source webDAVInput) []string {
	if explicit != "" {
		return []string{filepath.Clean(explicit)}
	}
	count := map[string]int{}
	for _, file := range paths {
		for root := filepath.Dir(file); root != "/"; root = filepath.Dir(root) {
			count[root]++
		}
	}
	var roots []string
	for root := range count {
		roots = append(roots, root)
	}
	// A matching suffix is a hint for ranking only. Each candidate is tested
	// against the WebDAV server before it can be offered to the administrator.
	ranks := map[string]int{}
	endpoint, err := davURL(source, "")
	if err == nil {
		if remote, err := url.Parse(endpoint); err == nil {
			segments := strings.Split(strings.Trim(remote.Path, "/"), "/")
			for _, root := range roots {
				remaining := root
				for i := len(segments) - 1; i >= 0 && strings.EqualFold(segments[i], filepath.Base(remaining)); i-- {
					ranks[root]++
					remaining = filepath.Dir(remaining)
				}
			}
		}
	}
	sort.Slice(roots, func(i, j int) bool {
		left, right := roots[i], roots[j]
		if ranks[left] != ranks[right] {
			return ranks[left] > ranks[right]
		}
		if count[left] != count[right] {
			return count[left] > count[right]
		}
		if len(left) != len(right) {
			return len(left) > len(right)
		}
		return left < right
	})
	if len(roots) > 16 {
		return roots[:16]
	}
	return roots
}

func aiAlbumVerifyRoot(ctx context.Context, source webDAVInput, root string, paths []string) bool {
	prefix := strings.TrimRight(root, "/") + "/"
	var matches []string
	for _, file := range paths {
		if rel, ok := strings.CutPrefix(file, prefix); ok && rel != "" {
			matches = append(matches, rel)
		}
	}
	if len(matches) > 2 {
		// Check another directory early, when available, rather than only
		// validating a sequence of related photos in the same folder.
		for i := 1; i < len(matches); i++ {
			if filepath.Dir(matches[i]) != filepath.Dir(matches[0]) {
				matches[1], matches[i] = matches[i], matches[1]
				break
			}
		}
	}
	required := min(2, len(matches))
	found := 0
	for _, rel := range matches[:min(5, len(matches))] {
		if ctx.Err() != nil {
			break
		}
		if aiAlbumProbeDAVFile(ctx, source, rel) {
			found++
			if found == required {
				return true
			}
		}
	}
	return false
}

func aiAlbumProbeDAVFile(ctx context.Context, source webDAVInput, rel string) bool {
	endpoint, err := davURL(source, rel)
	if err != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return false
	}
	req.SetBasicAuth(source.Username, source.Password)
	req.Header.Set("Range", "bytes=0-0")
	req.Header.Set("Accept-Encoding", "identity")
	resp, err := davStreamingClient.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
		return false
	}
	kind := strings.ToLower(strings.TrimSpace(strings.SplitN(resp.Header.Get("Content-Type"), ";", 2)[0]))
	if kind != "" && kind != "application/octet-stream" && !strings.HasPrefix(kind, "image/") && !strings.HasPrefix(kind, "video/") {
		return false
	}
	var first [1]byte
	_, err = io.ReadFull(resp.Body, first[:])
	return err == nil
}
