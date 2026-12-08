package main

import (
	"bytes"
	"encoding/json"
	"image"
	"image/jpeg"
	"image/png"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestSanitizeStickerAcceptsStaticWebP(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("ffmpeg is available in the Clara runtime image")
	}
	if _, err := exec.LookPath("ffprobe"); err != nil {
		t.Skip("ffprobe is available in the Clara runtime image")
	}
	var source bytes.Buffer
	if err := png.Encode(&source, image.NewRGBA(image.Rect(0, 0, 8, 8))); err != nil {
		t.Fatal(err)
	}
	command := exec.Command("ffmpeg", "-v", "error", "-f", "image2pipe", "-i", "pipe:0", "-frames:v", "1", "-c:v", "libwebp", "-lossless", "1", "-f", "webp", "pipe:1")
	command.Stdin = bytes.NewReader(source.Bytes())
	webp, err := command.Output()
	if err != nil {
		t.Fatalf("make test WebP: %v", err)
	}
	sanitized, err := sanitizeSticker(webp)
	if err != nil {
		t.Fatalf("sanitize static WebP: %v", err)
	}
	config, format, err := image.DecodeConfig(bytes.NewReader(sanitized))
	if err != nil || format != "png" || config.Width != 8 || config.Height != 8 {
		t.Fatalf("sanitized image format=%q dimensions=%dx%d err=%v", format, config.Width, config.Height, err)
	}
}

func TestSanitizeStickerAcceptsJPEG(t *testing.T) {
	var source bytes.Buffer
	if err := jpeg.Encode(&source, image.NewRGBA(image.Rect(0, 0, 12, 8)), nil); err != nil {
		t.Fatal(err)
	}
	pngBytes, err := sanitizeSticker(source.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	info, err := png.DecodeConfig(bytes.NewReader(pngBytes))
	if err != nil || info.Width != 12 || info.Height != 8 {
		t.Fatalf("sanitized JPEG dimensions=%dx%d err=%v", info.Width, info.Height, err)
	}
}

func TestStickerCollectionLifecycle(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	a, mux := testApp(t)
	admin := stickerTestSession(t, a, "owner", "administrator")
	member := stickerTestSession(t, a, "member", "member")
	outsider := stickerTestSession(t, a, "other", "member")
	const catalog = "/api/v1/stickers"
	const adminCatalog = "/api/v1/admin/stickers"
	if code, _ := call(t, mux, http.MethodPost, adminStickerPacksRoute, member, map[string]string{"name": "动物"}); code != http.StatusForbidden {
		t.Fatalf("member created collection: %d", code)
	}
	code, created := call(t, mux, http.MethodPost, adminStickerPacksRoute, admin, map[string]string{"name": " 动物 "})
	if code != http.StatusCreated || created["name"] != "动物" || created["enabled"] != true {
		t.Fatalf("create collection: %d %v", code, created)
	}
	packID := created["id"].(string)
	packPath := adminStickerPacksRoute + "/" + packID
	if code, _ := call(t, mux, http.MethodPost, adminStickerPacksRoute, admin, map[string]string{"name": "动物"}); code != http.StatusConflict {
		t.Fatalf("duplicate collection: %d", code)
	}

	raw := testStickerPNG(t)
	code, legacy := postStickerImages(t, mux, adminCatalog, admin,
		map[string][]string{"packName": {"动物"}, "name": {"小猫"}, "altText": {"小猫点头"}},
		map[string][]byte{"cat.png": raw})
	if code != http.StatusCreated || legacy["packId"] != packID {
		t.Fatalf("legacy upload: %d %v", code, legacy)
	}
	stickerID := legacy["id"].(string)
	code, _ = postStickerImages(t, mux, packPath+"/stickers", admin,
		nil, map[string][]byte{"小狗.png": raw, "小兔.png": raw})
	if code != http.StatusCreated {
		t.Fatalf("batch upload: %d", code)
	}
	code, listed := call(t, mux, http.MethodGet, catalog, member, nil)
	if code != http.StatusOK || len(listed["packs"].([]any)) != 1 || len(listed["items"].([]any)) != 3 {
		t.Fatalf("collection catalog: %d %v", code, listed)
	}
	if len(listed["recent"].([]any)) != 0 {
		t.Fatalf("initial recent stickers: %v", listed["recent"])
	}
	_, timeline := call(t, mux, http.MethodPost, "/api/v1/timelines", admin, map[string]string{"name": "家庭"})
	if _, err := a.db.Exec("INSERT INTO members(timeline_id,user_id,role) VALUES(?,'member','member')", timeline["id"]); err != nil {
		t.Fatal(err)
	}
	_, capsule := call(t, mux, http.MethodPost, "/api/v1/capsules", admin,
		map[string]any{"timelineId": timeline["id"], "title": "回忆", "eventDate": "2026-12-05"})
	comments := "/api/v1/capsules/" + capsule["id"].(string) + "/comments"
	if code, result := call(t, mux, http.MethodPost, comments, member, map[string]any{"stickerId": stickerID, "stickerVersion": 1}); code != http.StatusCreated {
		t.Fatalf("post sticker: %d %v", code, result)
	}
	action := adminCatalog + "/" + stickerID
	if code, version := call(t, mux, http.MethodPatch, action, admin, map[string]string{"name": "点头", "altText": "点头的小猫"}); code != http.StatusOK || version["version"] != float64(2) {
		t.Fatalf("update sticker: %d %v", code, version)
	}
	if code, result := call(t, mux, http.MethodPost, comments, member, map[string]any{"stickerId": stickerID, "stickerVersion": 1}); code != http.StatusConflict {
		t.Fatalf("stale version accepted: %d %v", code, result)
	}
	if code, result := call(t, mux, http.MethodGet, comments, member, nil); code != http.StatusOK ||
		result["items"].([]any)[0].(map[string]any)["stickerAlt"] != "小猫点头" {
		t.Fatalf("old comment lost description: %d %v", code, result)
	}
	if code, result := call(t, mux, http.MethodPatch, packPath, admin, map[string]string{"name": "宠物"}); code != http.StatusOK || result["id"] != packID {
		t.Fatalf("rename collection: %d %v", code, result)
	}
	code, listed = call(t, mux, http.MethodGet, catalog, member, nil)
	recent := listed["recent"].([]any)
	if code != http.StatusOK || len(recent) != 1 {
		t.Fatalf("recent stickers: %d %v", code, listed)
	}
	if latest := recent[0].(map[string]any); latest["id"] != stickerID || latest["version"] != float64(2) ||
		latest["packId"] != packID || latest["pack"] != "宠物" {
		t.Fatalf("recent sticker lost collection or version: %v", latest)
	}
	if _, other := call(t, mux, http.MethodGet, catalog, outsider, nil); len(other["recent"].([]any)) != 0 {
		t.Fatalf("another account saw members's recents: %v", other["recent"])
	}

	if code, result := call(t, mux, http.MethodPatch, packPath, admin, map[string]bool{"enabled": false}); code != http.StatusOK || result["enabled"] != false {
		t.Fatalf("disable collection: %d %v", code, result)
	}
	if code, result := call(t, mux, http.MethodGet, catalog, member, nil); code != http.StatusOK ||
		len(result["packs"].([]any)) != 0 || len(result["items"].([]any)) != 0 || len(result["recent"].([]any)) != 0 {
		t.Fatalf("disabled collection leaked into selector: %d %v", code, result)
	}
	if code, result := call(t, mux, http.MethodPost, comments, member, map[string]any{"stickerId": stickerID, "stickerVersion": 2}); code != http.StatusConflict {
		t.Fatalf("disabled sticker accepted: %d %v", code, result)
	}
	if code, _ := call(t, mux, http.MethodGet, catalog+"/"+stickerID+"/2/image", admin, nil); code != http.StatusOK {
		t.Fatalf("admin cannot preview disabled collection image: %d", code)
	}
	if code, _ := call(t, mux, http.MethodGet, catalog+"/"+stickerID+"/1/image", outsider, nil); code != http.StatusNotFound {
		t.Fatalf("outsider could read disabled historical sticker image: %d", code)
	}
	if code, _ := call(t, mux, http.MethodDelete, packPath, admin, nil); code != http.StatusOK {
		t.Fatalf("remove collection: %d", code)
	}
	if code, result := call(t, mux, http.MethodGet, adminCatalog, admin, nil); code != http.StatusOK || len(result["items"].([]any)) != 0 {
		t.Fatalf("removed collection remains in admin: %d %v", code, result)
	}
	if code, _ := call(t, mux, http.MethodGet, catalog+"/"+stickerID+"/1/image", member, nil); code != http.StatusOK {
		t.Fatalf("historical comment image lost after deletion: %d", code)
	}
}

func TestStickerBatchRollsBackAndCanBeRetried(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	a, mux := testApp(t)
	admin := stickerTestSession(t, a, "owner", "administrator")
	_, pack := call(t, mux, http.MethodPost, adminStickerPacksRoute, admin, map[string]string{"name": "测试"})
	packID := pack["id"].(string)
	path := adminStickerPacksRoute + "/" + packID + "/stickers"
	raw := testStickerPNG(t)
	files := map[string][]byte{"ok.png": raw, "bad.png": []byte("not a picture")}
	if code, _ := postStickerImages(t, mux, path, admin, nil, files); code != http.StatusBadRequest {
		t.Fatalf("invalid batch: %d", code)
	}
	var count int
	if err := a.db.QueryRow("SELECT count(*) FROM sticker_versions").Scan(&count); err != nil || count != 0 {
		t.Fatalf("invalid batch persisted %d rows: %v", count, err)
	}

	delete(files, "bad.png")
	code, first := postStickerImages(t, mux, path, admin, nil, files)
	if code != http.StatusCreated {
		t.Fatalf("first batch: %d %v", code, first)
	}
	code, retry := postStickerImages(t, mux, path, admin, nil, files)
	if code != http.StatusCreated {
		t.Fatalf("retried batch: %d %v", code, retry)
	}
	retryItem := retry["items"].([]any)[0].(map[string]any)
	if retryItem["version"] != float64(1) || retryItem["id"] != first["items"].([]any)[0].(map[string]any)["id"] {
		t.Fatalf("batch retry created a new version: %v", retry)
	}

	if _, err := a.db.Exec(`
		WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<28)
		INSERT INTO sticker_versions(sticker_id,version,pack_id,name,alt_text,mime_type,path,sha256,enabled,created_at)
		SELECT 'fixture'||i,1,?,'fixture'||i,'fixture','image/png','missing-test-image','',1,0 FROM n`, packID); err != nil {
		t.Fatal(err)
	}
	files = map[string][]byte{"new.png": raw, "overflow.png": raw}
	if code, _ := postStickerImages(t, mux, path, admin, nil, files); code != http.StatusConflict {
		t.Fatalf("batch exceeded collection size: %d", code)
	}
	if err := a.db.QueryRow("SELECT count(*) FROM sticker_versions").Scan(&count); err != nil || count != 29 {
		t.Fatalf("collection limit did not roll back, %d rows: %v", count, err)
	}
	if images, err := os.ReadDir(filepath.Join(dataDirectory(), "media", "stickers")); err != nil || len(images) != 1 {
		t.Fatalf("batch rollback leaked files: %v %v", images, err)
	}
}

func stickerTestSession(t *testing.T, a *app, userID, role string) string {
	t.Helper()
	if _, err := a.db.Exec("INSERT INTO users(id,login,name,password,role,created_at) VALUES(?,?,?,'',?,0)", userID, userID, userID, role); err != nil {
		t.Fatal(err)
	}
	token, err := a.createSession(userID)
	if err != nil {
		t.Fatal(err)
	}
	return token
}

func testStickerPNG(t *testing.T) []byte {
	t.Helper()
	var buf bytes.Buffer
	if err := png.Encode(&buf, image.NewRGBA(image.Rect(0, 0, 8, 8))); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func postStickerImages(t *testing.T, mux http.Handler, path, token string, fields map[string][]string, files map[string][]byte) (int, map[string]any) {
	t.Helper()
	var buf bytes.Buffer
	writer := multipart.NewWriter(&buf)
	for key, values := range fields {
		for _, value := range values {
			if err := writer.WriteField(key, value); err != nil {
				t.Fatal(err)
			}
		}
	}
	for name, data := range files {
		part, err := writer.CreateFormFile("file", name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := part.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodPost, path, &buf)
	req.Header.Set("Content-Type", writer.FormDataContentType())
	req.Header.Set("Authorization", "Bearer "+token)
	res := httptest.NewRecorder()
	mux.ServeHTTP(res, req)
	var result map[string]any
	if err := json.Unmarshal(res.Body.Bytes(), &result); err != nil {
		t.Fatalf("decode returned JSON: %v (%s)", err, res.Body.String())
	}
	return res.Code, result
}

func TestReplaceStickerImageRequiresCurrentIDAndVersion(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	a, mux := testApp(t)
	admin := stickerTestSession(t, a, "owner", "administrator")
	_, pack := call(t, mux, http.MethodPost, adminStickerPacksRoute, admin, map[string]string{"name": "测试"})
	path := adminStickerPacksRoute + "/" + pack["id"].(string) + "/stickers"
	code, created := postStickerImages(t, mux, path, admin,
		map[string][]string{"name": {"原名"}, "altText": {"挥手的猫"}},
		map[string][]byte{"old.png": testStickerPNG(t)})
	if code != http.StatusCreated {
		t.Fatalf("create sticker: %d %v", code, created)
	}
	stickerID := created["items"].([]any)[0].(map[string]any)["id"].(string)
	action := "/api/v1/admin/stickers/" + stickerID
	if code, result := call(t, mux, http.MethodPatch, action, admin, map[string]string{"name": "新名字"}); code != http.StatusOK {
		t.Fatalf("rename sticker: %d %v", code, result)
	}

	var imageBytes bytes.Buffer
	if err := png.Encode(&imageBytes, image.NewRGBA(image.Rect(0, 0, 12, 9))); err != nil {
		t.Fatal(err)
	}
	image := map[string][]byte{"new.png": imageBytes.Bytes()}
	fields := map[string][]string{"replaceId": {stickerID}, "replaceVersion": {"1"}}
	if code, result := postStickerImages(t, mux, path, admin, fields, image); code != http.StatusConflict {
		t.Fatalf("stale replacement after rename: %d %v", code, result)
	}
	fields["replaceVersion"] = []string{"2"}
	code, replaced := postStickerImages(t, mux, path, admin, fields, image)
	if code != http.StatusCreated {
		t.Fatalf("replace sticker: %d %v", code, replaced)
	}
	got := replaced["items"].([]any)[0].(map[string]any)
	if got["id"] != stickerID || got["version"] != float64(3) || got["name"] != "新名字" || got["altText"] != "挥手的猫" {
		t.Fatalf("replacement changed sticker identity or metadata: %v", got)
	}
	if code, result := call(t, mux, http.MethodDelete, action, admin, nil); code != http.StatusOK {
		t.Fatalf("remove sticker: %d %v", code, result)
	}
	fields["replaceVersion"] = []string{"3"}
	if code, result := postStickerImages(t, mux, path, admin, fields, image); code != http.StatusConflict {
		t.Fatalf("stale replacement after removal: %d %v", code, result)
	}
	var count, versions int
	if err := a.db.QueryRow("SELECT count(DISTINCT sticker_id),count(*) FROM sticker_versions").Scan(&count, &versions); err != nil || count != 1 || versions != 3 {
		t.Fatalf("replacement produced extra stickers or versions: %d %d %v", count, versions, err)
	}
}
