package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"mime"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

func testApp(t *testing.T) (*app, *http.ServeMux) {
	t.Helper()
	db, err := sql.Open("sqlite", "file:test-"+id("db")+"?mode=memory&cache=shared&_pragma=busy_timeout(5000)")
	if err != nil {
		t.Fatal(err)
	}
	a := &app{db: db, key: bytes.Repeat([]byte{7}, 32)}
	if err := a.migrate(); err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/api/v1/auth/setup", a.setup)
	mux.HandleFunc("/api/v1/auth/login", a.login)
	mux.HandleFunc("/api/v1/auth/logout", a.logout)
	mux.HandleFunc("/api/v1/auth/me", a.me)
	mux.HandleFunc("/api/v1/auth/register", a.register)
	mux.HandleFunc("/api/v1/timelines", a.timelines)
	mux.HandleFunc("/api/v1/timelines/", a.timelineActions)
	mux.HandleFunc("/api/v1/search", a.searchCapsules)
	mux.HandleFunc("/api/v1/capsules", a.capsules)
	mux.HandleFunc("/api/v1/capsules/", a.capsuleActions)
	mux.HandleFunc("/api/v1/sync/operations", a.syncOperations)
	mux.HandleFunc("/api/v1/sync/changes", a.syncChanges)
	mux.HandleFunc("/api/v1/notifications", a.notifications)
	mux.HandleFunc("/api/v1/notifications/", a.notificationActions)
	mux.HandleFunc("/api/v1/invitations", a.invitations)
	mux.HandleFunc("/api/v1/invitations/accept", a.acceptInvitation)
	mux.HandleFunc("/api/v1/invitations/", a.invitationActions)
	mux.HandleFunc("/api/v1/shares", a.shares)
	mux.HandleFunc("/api/v1/shares/", a.shares)
	mux.HandleFunc("/api/v1/media-sources/webdav", a.webDAVBrowse)
	mux.HandleFunc("/api/v1/media-sources/webdav/", a.webDAVBrowse)
	mux.HandleFunc("/api/v1/media-sources/webdav-preview/", a.webDAVPreview)
	mux.HandleFunc(webDAVOriginalRoute, a.webDAVOriginal)
	mux.HandleFunc(webDAVVideoPreviewRoute, a.webDAVVideoPreview)
	mux.HandleFunc(webDAVHLSRoute, a.webDAVHLS)
	mux.HandleFunc(webDAVHLSAdminRoute, a.webDAVHLSAdmin)
	mux.HandleFunc("/api/v1/media-sources/ai-album/", a.aiAlbum)
	mux.HandleFunc("/api/v1/media/upload", a.mediaUpload)
	mux.HandleFunc("/api/v1/media/uploads", a.mediaUploadSessionCreate)
	mux.HandleFunc("/api/v1/media/uploads/", a.mediaUploadSessions)
	mux.HandleFunc("/api/v1/media/", a.mediaRead)
	mux.HandleFunc("/api/v1/ai/copy", a.generateAICopy)
	mux.HandleFunc("/api/v1/admin/integrations", a.integrationSettings)
	mux.HandleFunc("/api/v1/admin/integrations/", a.integrationActions)
	mux.HandleFunc("/api/v1/admin/system", a.adminSystemStatus)
	mux.HandleFunc("/api/v1/admin/security/", a.adminLoginSecurity)
	mux.HandleFunc("/api/v1/admin/backups", a.adminBackups)
	mux.HandleFunc("/api/v1/admin/backups/", a.adminBackupActions)
	mux.HandleFunc("/api/v1/admin/tasks", a.adminTasks)
	mux.HandleFunc("/api/v1/admin/tasks/", a.adminTaskActions)
	mux.HandleFunc("/api/v1/admin/stickers", a.adminStickers)
	mux.HandleFunc("/api/v1/admin/stickers/", a.adminStickerActions)
	mux.HandleFunc(adminStickerPacksRoute, a.adminStickerPacks)
	mux.HandleFunc(adminStickerPacksRoute+"/", a.adminStickerPacks)
	mux.HandleFunc("/api/v1/stickers", a.stickers)
	mux.HandleFunc("/api/v1/stickers/", a.stickerActions)
	mux.HandleFunc("/api/v1/admin/settings/share-statistics", a.adminShareStatisticsSettings)
	mux.HandleFunc("/api/v1/ai/copy/tasks", a.aiCopyTasks)
	mux.HandleFunc("/api/v1/ai/copy/tasks/", a.aiCopyTaskStatus)
	mux.HandleFunc("/api/v1/admin/settings/", a.adminSettings)
	mux.HandleFunc("/s/", a.publicShare)
	mux.HandleFunc("/tc/person", a.legacyPerson)
	mux.HandleFunc("/tc/capsule/page", a.legacyCapsules)
	return a, mux
}

func (a *app) createSession(userID string) (string, error) {
	token := id("sess")
	_, err := a.db.Exec("INSERT INTO sessions VALUES(?,?,?)", token, userID, now()+30*24*3600*1000)
	return token, err
}

func TestDownloadOriginalMedia(t *testing.T) {
	a, mux := testApp(t)
	original := []byte{0, 1, 2, 3, 4}
	path := filepath.Join(t.TempDir(), "stored")
	if err := os.WriteFile(path, original, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO users VALUES('owner','owner','Owner','','member',0)"); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO media_files VALUES('video','owner','旅行.mkv',?,?,0)", path, len(original)); err != nil {
		t.Fatal(err)
	}
	token, err := a.createSession("owner")
	if err != nil {
		t.Fatal(err)
	}
	const url = "/api/v1/media/video?download=1"
	anonymous := httptest.NewRecorder()
	mux.ServeHTTP(anonymous, httptest.NewRequest(http.MethodGet, url, nil))
	if anonymous.Code != http.StatusUnauthorized || anonymous.Header().Get("Content-Disposition") != "" {
		t.Fatalf("anonymous download returned %d, headers=%v", anonymous.Code, anonymous.Header())
	}

	req := httptest.NewRequest(http.MethodGet, url, nil)
	req.Header.Set("Authorization", "Bearer "+token)
	res := httptest.NewRecorder()
	mux.ServeHTTP(res, req)
	kind, params, err := mime.ParseMediaType(res.Header().Get("Content-Disposition"))
	if res.Code != http.StatusOK || !bytes.Equal(res.Body.Bytes(), original) ||
		res.Header().Get("Content-Type") != "video/x-matroska" ||
		err != nil || kind != "attachment" || params["filename"] != "旅行.mkv" {
		t.Fatalf("original download status=%d bytes=%v headers=%v", res.Code, res.Body.Bytes(), res.Header())
	}

	req = httptest.NewRequest(http.MethodGet, "/api/v1/media/video", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	res = httptest.NewRecorder()
	mux.ServeHTTP(res, req)
	if res.Code != http.StatusOK || res.Header().Get("Content-Type") != "application/octet-stream" ||
		res.Header().Get("X-Content-Type-Options") != "nosniff" ||
		!strings.HasPrefix(res.Header().Get("Content-Disposition"), "attachment") {
		t.Fatalf("unrecognized original status=%d headers=%v", res.Code, res.Header())
	}
}

func TestMigrationsAreVersionedAndImmutable(t *testing.T) {
	a, _ := testApp(t)
	var count int
	if err := a.db.QueryRow("SELECT count(*) FROM schema_migrations").Scan(&count); err != nil || count != 34 {
		t.Fatalf("migration count=%d error=%v", count, err)
	}
	if err := a.migrate(); err != nil {
		t.Fatalf("reapplying migrations: %v", err)
	}
	var instanceID string
	if err := a.db.QueryRow("SELECT instance_uuid FROM instance WHERE id=1").Scan(&instanceID); err != nil || instanceID == "" {
		t.Fatalf("instance UUID=%q error=%v", instanceID, err)
	}
	if _, err := a.db.Exec("UPDATE schema_migrations SET checksum='tampered' WHERE version=2"); err != nil {
		t.Fatal(err)
	}
	if err := a.migrate(); err == nil || !strings.Contains(err.Error(), "migration 2 checksum or name mismatch") {
		t.Fatalf("tampered migration checksum error=%v", err)
	}
}

func TestConcurrentLoginsReturnPersistedSessions(t *testing.T) {
	a, mux := testApp(t)
	defer a.db.Close()
	passwordHash := hash("secret12")
	for i := 0; i < 10; i++ {
		login := fmt.Sprintf("concurrent-%02d", i)
		if _, err := a.db.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", id("usr"), login, login, passwordHash, "member", now()); err != nil {
			t.Fatal(err)
		}
	}

	var wg sync.WaitGroup
	errorsFound := make(chan error, 10)
	for i := 0; i < 10; i++ {
		login := fmt.Sprintf("concurrent-%02d", i)
		wg.Add(1)
		go func() {
			defer wg.Done()
			payload, _ := json.Marshal(map[string]string{"login": login, "password": "secret12", "client": "app"})
			request := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login", bytes.NewReader(payload))
			response := httptest.NewRecorder()
			mux.ServeHTTP(response, request)
			if response.Code != http.StatusOK {
				errorsFound <- fmt.Errorf("login %s returned %d: %s", login, response.Code, response.Body.String())
				return
			}
			var result struct {
				Token string `json:"token"`
			}
			if err := json.Unmarshal(response.Body.Bytes(), &result); err != nil || result.Token == "" {
				errorsFound <- fmt.Errorf("login %s returned no token: %v", login, err)
				return
			}
			request = httptest.NewRequest(http.MethodGet, "/api/v1/auth/me", nil)
			request.Header.Set("Authorization", "Bearer "+result.Token)
			response = httptest.NewRecorder()
			mux.ServeHTTP(response, request)
			if response.Code != http.StatusOK {
				errorsFound <- fmt.Errorf("login %s issued unusable session: /auth/me returned %d", login, response.Code)
			}
		}()
	}
	wg.Wait()
	close(errorsFound)
	for err := range errorsFound {
		t.Error(err)
	}
}

func TestAdminBackupIsolatedAndVerifiable(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	_, mux := testApp(t)
	if code, _ := call(t, mux, http.MethodPost, "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != http.StatusCreated {
		t.Fatalf("setup=%d", code)
	}
	_, login := call(t, mux, http.MethodPost, "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	token := login["token"].(string)
	if code, status := call(t, mux, http.MethodGet, "/api/v1/admin/system", token, nil); code != http.StatusOK || status["storage"] == nil || status["gpu"] == nil {
		t.Fatalf("system status=%d result=%v", code, status)
	}
	if code, backup := call(t, mux, http.MethodPost, "/api/v1/admin/backups", token, nil); code != http.StatusCreated {
		t.Fatalf("backup create=%d result=%v", code, backup)
	} else if code, verified := call(t, mux, http.MethodPost, "/api/v1/admin/backups/"+backup["id"].(string)+"/verify", token, nil); code != http.StatusOK || verified["valid"] != true {
		t.Fatalf("backup verify=%d result=%v", code, verified)
	}
}

func TestManualBackupCreatesVerifiedOffDeviceCopy(t *testing.T) {
	dataRoot := t.TempDir()
	target, err := os.MkdirTemp("/dev/shm", "clara-backup-copy-")
	if err != nil {
		t.Skipf("separate tmpfs unavailable: %v", err)
	}
	defer os.RemoveAll(target)
	t.Setenv("CLARA_DATA", dataRoot)
	t.Setenv("CLARA_BACKUP_COPY_DIR", target)
	t.Setenv("CLARA_BACKUP_RETENTION", "1")
	a, _ := testApp(t)
	defer a.db.Close()

	if _, err := a.createBackup(); err != nil {
		t.Fatalf("first manual backup: %v", err)
	}
	var id, path, digest, copyStatus string
	if err := a.db.QueryRow("SELECT id,path,sha256,copy_status FROM admin_backups ORDER BY created_at DESC LIMIT 1").Scan(&id, &path, &digest, &copyStatus); err != nil {
		t.Fatal(err)
	}
	if copyStatus != "verified" {
		t.Fatalf("copy status=%q", copyStatus)
	}
	copyPath := filepath.Join(target, id+".tar.gz")
	if _, err := os.Stat(copyPath); err != nil {
		t.Fatalf("off-device archive missing: %v", err)
	}
	if _, err := verifyBackup(copyPath, digest); err != nil {
		t.Fatalf("off-device archive verification: %v", err)
	}
	if _, err := a.createBackup(); err != nil {
		t.Fatalf("second manual backup: %v", err)
	}
	var count int
	if err := a.db.QueryRow("SELECT count(*) FROM admin_backups").Scan(&count); err != nil || count != 1 {
		t.Fatalf("backup count=%d error=%v", count, err)
	}
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expired local archive was not pruned: %v", err)
	}
	if _, err := os.Stat(copyPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expired off-device archive was not pruned: %v", err)
	}
}

func TestBackupRetentionPreservesUnverifiedOffDeviceCopy(t *testing.T) {
	dataRoot := t.TempDir()
	target, err := os.MkdirTemp("/dev/shm", "clara-backup-retention-")
	if err != nil {
		t.Skipf("separate tmpfs unavailable: %v", err)
	}
	defer os.RemoveAll(target)
	t.Setenv("CLARA_DATA", dataRoot)
	t.Setenv("CLARA_BACKUP_COPY_DIR", target)
	t.Setenv("CLARA_BACKUP_RETENTION", "7")
	a, _ := testApp(t)
	defer a.db.Close()

	first, err := a.createBackupLocked()
	if err != nil {
		t.Fatalf("first backup: %v", err)
	}
	firstID := first["id"].(string)
	if _, err := a.db.Exec("UPDATE admin_backups SET copy_status='failed',created_at=? WHERE id=?", now()-int64((8*24*time.Hour)/time.Millisecond), firstID); err != nil {
		t.Fatal(err)
	}
	if _, err := a.createBackupLocked(); err != nil {
		t.Fatalf("second backup: %v", err)
	}
	if err := a.pruneBackupsLocked(1); err != nil {
		t.Fatalf("prune backups: %v", err)
	}
	var count int
	if err := a.db.QueryRow("SELECT count(*) FROM admin_backups WHERE id=? AND status='ready'", firstID).Scan(&count); err != nil || count != 1 {
		t.Fatalf("unverified backup record count=%d error=%v", count, err)
	}
	if _, err := os.Stat(filepath.Join(dataRoot, "backups", firstID+".tar.gz")); err != nil {
		t.Fatalf("unverified local archive was pruned: %v", err)
	}
	if _, err := os.Stat(filepath.Join(target, firstID+".tar.gz")); err != nil {
		t.Fatalf("unverified off-device archive was pruned: %v", err)
	}
}

func TestCommentsCanBeListedAndRepliedTo(t *testing.T) {
	_, mux := testApp(t)
	if code, _ := call(t, mux, http.MethodPost, "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != http.StatusCreated {
		t.Fatalf("setup=%d", code)
	}
	_, login := call(t, mux, http.MethodPost, "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	token := login["token"].(string)
	_, timeline := call(t, mux, http.MethodPost, "/api/v1/timelines", token, map[string]string{"name": "家庭"})
	_, capsule := call(t, mux, http.MethodPost, "/api/v1/capsules", token, map[string]any{"timelineId": timeline["id"], "title": "回忆", "eventDate": "2026-01-01"})
	path := "/api/v1/capsules/" + capsule["id"].(string) + "/comments"
	if code, _ := call(t, mux, http.MethodPost, path, token, map[string]string{"body": "第一条"}); code != http.StatusCreated {
		t.Fatalf("comment create=%d", code)
	}
	code, listed := call(t, mux, http.MethodGet, path, token, nil)
	items := listed["items"].([]any)
	parentID := items[0].(map[string]any)["id"].(string)
	if code != http.StatusOK || len(items) != 1 {
		t.Fatalf("comment list=%d result=%v", code, listed)
	}
	if code, _ = call(t, mux, http.MethodPost, path, token, map[string]string{"body": "跟进回复", "parentId": parentID}); code != http.StatusCreated {
		t.Fatalf("comment reply=%d", code)
	}
	_, listed = call(t, mux, http.MethodGet, path, token, nil)
	items = listed["items"].([]any)
	if len(items) != 2 || items[1].(map[string]any)["parentId"] != parentID {
		t.Fatalf("reply not linked: %v", listed)
	}
	capsulePath := "/api/v1/capsules/" + capsule["id"].(string)
	syncPath := "/api/v1/sync/changes?includeEngagement=true&timelineId=" + timeline["id"].(string)
	_, before := call(t, mux, http.MethodGet, syncPath, token, nil)
	if code, _ := call(t, mux, http.MethodPost, path, token, map[string]string{"body": "游标之后的评论"}); code != http.StatusCreated {
		t.Fatalf("comment after cursor=%d", code)
	}
	if code, _ := call(t, mux, http.MethodPost, capsulePath+"/like", token, nil); code != http.StatusOK {
		t.Fatalf("like=%d", code)
	}
	if code, _ := call(t, mux, http.MethodPost, capsulePath+"/like", token, nil); code != http.StatusOK {
		t.Fatalf("repeat like=%d", code)
	}
	syncURL := fmt.Sprintf("%s&since=%.0f", syncPath, before["cursor"].(float64))
	if code, updated := call(t, mux, http.MethodGet, syncURL, token, nil); code != http.StatusOK ||
		len(updated["items"].([]any)) != 0 || updated["cursor"] != before["cursor"] {
		t.Fatalf("engagement advanced content cursor: %d %v", code, updated)
	} else {
		counts := updated["engagement"].(map[string]any)[capsule["id"].(string)].(map[string]any)
		if counts["likes"] != float64(1) || counts["comments"] != float64(3) {
			t.Fatalf("incorrect engagement: %v", counts)
		}
	}
	if code, updated := call(t, mux, http.MethodGet, capsulePath, token, nil); code != http.StatusOK ||
		updated["likes"] != float64(1) || updated["comments"] != float64(3) || updated["version"] != capsule["version"] {
		t.Fatalf("incorrect capsule totals: %d %v", code, updated)
	}
}

func TestAIJobsAreDurableAndOwnedByRequestingUser(t *testing.T) {
	a, mux := testApp(t)
	if code, _ := call(t, mux, http.MethodPost, "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != http.StatusCreated {
		t.Fatalf("setup=%d", code)
	}
	_, login := call(t, mux, http.MethodPost, "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	token := login["token"].(string)
	if _, err := a.db.Exec("INSERT INTO integration_configs(kind,enabled,config_json,secret_cipher,updated_at) VALUES('ai-copy',1,'{}','',?)", now()); err != nil {
		t.Fatal(err)
	}
	code, accepted := call(t, mux, http.MethodPost, "/api/v1/ai/copy/tasks", token, map[string]string{"context": "测试素材"})
	if code != http.StatusAccepted {
		t.Fatalf("AI task create=%d result=%v", code, accepted)
	}
	if code, status := call(t, mux, http.MethodGet, "/api/v1/ai/copy/tasks/"+accepted["id"].(string), token, nil); code != http.StatusOK || status["status"] != "pending" {
		t.Fatalf("AI task status=%d result=%v", code, status)
	}
}

func TestFeishuBackgroundTaskCancelsAfterIntegrationDisabled(t *testing.T) {
	a, _ := testApp(t)
	a.notifyFeishu("comment", "test")
	a.processNextBackgroundTask()
	var status string
	if err := a.db.QueryRow("SELECT status FROM background_tasks WHERE kind='feishu_webhook'").Scan(&status); err != nil || status != "cancelled" {
		t.Fatalf("disabled integration task status=%q error=%v", status, err)
	}
}

func TestShareVisitCountsOnlyDeduplicatedEligibleEvents(t *testing.T) {
	a, mux := testApp(t)
	if code, _ := call(t, mux, http.MethodPost, "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != http.StatusCreated {
		t.Fatalf("setup=%d", code)
	}
	_, login := call(t, mux, http.MethodPost, "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	token := login["token"].(string)
	_, timeline := call(t, mux, http.MethodPost, "/api/v1/timelines", token, map[string]string{"name": "家庭"})
	_, capsule := call(t, mux, http.MethodPost, "/api/v1/capsules", token, map[string]any{"timelineId": timeline["id"], "title": "公开记录", "eventDate": "2026-01-01"})
	_, link := call(t, mux, http.MethodPost, "/api/v1/shares", token, map[string]any{"timelineId": timeline["id"], "capsuleIds": []string{capsule["id"].(string)}, "create": true})
	var shareID string
	if err := a.db.QueryRow("SELECT id FROM shares WHERE token=?", link["token"]).Scan(&shareID); err != nil {
		t.Fatal(err)
	}
	visitPath := "/s/" + link["token"].(string) + "/visit"
	if code, _ := call(t, mux, http.MethodPost, visitPath, "", map[string]string{"eventId": "browser-event-001"}); code != http.StatusAccepted {
		t.Fatalf("visit=%d", code)
	}
	if code, _ := call(t, mux, http.MethodPost, visitPath, "", map[string]string{"eventId": "browser-event-001"}); code != http.StatusNoContent {
		t.Fatalf("duplicate visit=%d", code)
	}
	if code, stats := call(t, mux, http.MethodGet, "/api/v1/shares/"+shareID+"/stats?days=7", token, nil); code != http.StatusOK || stats["total"] != float64(1) {
		t.Fatalf("stats=%d result=%v", code, stats)
	}
	if code, _ := call(t, mux, http.MethodPatch, "/api/v1/shares/"+shareID+"/stats", token, map[string]bool{"enabled": false}); code != http.StatusOK {
		t.Fatalf("disable share stats=%d", code)
	}
	if code, _ := call(t, mux, http.MethodPost, "/s/"+link["token"].(string)+"/visit", "", map[string]string{"eventId": "browser-event-002"}); code != http.StatusNoContent {
		t.Fatalf("disabled stats visit=%d", code)
	}
}

func TestPlaybackTokenIsBoundToMediaAndExpires(t *testing.T) {
	a, _ := testApp(t)
	token, _, err := a.newPlaybackToken("media-1", "user-1", "rendition")
	if err != nil {
		t.Fatal(err)
	}
	if claims, ok := a.verifyPlaybackToken(token, "media-1"); !ok || claims.UserID != "user-1" || claims.Version != "rendition" {
		t.Fatalf("valid token rejected: claims=%+v ok=%v", claims, ok)
	}
	if _, ok := a.verifyPlaybackToken(token, "media-2"); ok {
		t.Fatal("token accepted for another media item")
	}
	claims := playbackClaims{MediaID: "media-1", UserID: "user-1", Expires: time.Now().Add(-time.Minute).Unix()}
	body, _ := json.Marshal(claims)
	encoded := base64.RawURLEncoding.EncodeToString(body)
	mac := hmac.New(sha256.New, a.key)
	_, _ = mac.Write([]byte(encoded))
	expired := encoded + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	if _, ok := a.verifyPlaybackToken(expired, "media-1"); ok {
		t.Fatal("expired token accepted")
	}
}

func TestPublicShareExposesOnlyCurrentMediaAndRevocationStopsAccess(t *testing.T) {
	a, mux := testApp(t)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != 201 {
		t.Fatalf("setup=%d", code)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	ownerToken := login["token"].(string)
	code, timeline := call(t, mux, "POST", "/api/v1/timelines", ownerToken, map[string]any{"name": "Family", "startDate": "2020-01-01"})
	if code != 201 {
		t.Fatalf("timeline=%d", code)
	}
	timelineID := timeline["id"].(string)
	mediaPath := filepath.Join(t.TempDir(), "clip.mp4")
	if err := os.WriteFile(mediaPath, []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO media_files(id,owner_id,name,path,size,created_at) VALUES(?,?,?,?,?,?)", "media-video", login["user"].(map[string]any)["id"], "clip.mp4", mediaPath, 7, now()); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO capsules(id,timeline_id,author_id,title,body,event_date,milestone,visibility,created_at) VALUES(?,?,?,?,?,?,?,?,?)", "capsule-video", timelineID, login["user"].(map[string]any)["id"], "Video", "Memory", "2026-11-28", 0, "timeline", now()); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO capsule_sync_state(capsule_id,version) VALUES(?,1)", "capsule-video"); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO capsule_media(capsule_id,media_id,position) VALUES(?,?,0)", "capsule-video", "media-video"); err != nil {
		t.Fatal(err)
	}
	shareID, shareToken := "share-one", "share-token"
	if _, err := a.db.Exec("INSERT INTO shares(id,timeline_id,token,created_at) VALUES(?,?,?,?)", shareID, timelineID, shareToken, now()); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO share_items(share_id,capsule_id) VALUES(?,?)", shareID, "capsule-video"); err != nil {
		t.Fatal(err)
	}
	status, data := call(t, mux, "GET", "/s/"+shareToken+"?data=1", "", nil)
	if status != 200 || len(data["capsules"].([]any)) != 1 {
		t.Fatalf("share response status=%d data=%v", status, data)
	}
	if _, _, _, err := a.authorizedSharedVideoPath("media-video", shareID); err != nil {
		t.Fatalf("authorized media rejected: %v", err)
	}
	request := httptest.NewRequest("GET", "/s/"+shareToken+"/media/media-video", nil)
	response := httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	if response.Code != http.StatusNotFound {
		t.Fatalf("shared file response=%d", response.Code)
	}
	if _, err := a.db.Exec("DELETE FROM shares WHERE id=?", shareID); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := a.authorizedSharedVideoPath("media-video", shareID); err == nil {
		t.Fatal("revoked share still authorizes video")
	}
	request = httptest.NewRequest("GET", "/s/"+shareToken+"/media/media-video", nil)
	response = httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	if response.Code != http.StatusNotFound {
		t.Fatalf("revoked media response=%d", response.Code)
	}
}

func TestPrivateCapsulesAreFilteredAcrossCurrentAndLegacyRoutes(t *testing.T) {
	a, mux := testApp(t)
	nowAt := now()
	ownerID, editorID, timelineID := "fixture-owner", "fixture-editor", "fixture-timeline"
	for _, row := range []struct{ id, login string }{{ownerID, "owner"}, {editorID, "editor"}} {
		if _, err := a.db.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", row.id, row.login, row.login, hash("secret12"), "member", nowAt); err != nil {
			t.Fatal(err)
		}
		if _, err := a.db.Exec("INSERT INTO sessions VALUES(?,?,?)", row.id+"-session", row.id, nowAt+3600000); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := a.db.Exec("INSERT INTO timelines VALUES(?,?,?,?,?)", timelineID, "Family", "2020-01-01", 0, nowAt); err != nil {
		t.Fatal(err)
	}
	for _, member := range []struct{ id, role string }{{ownerID, "owner"}, {editorID, "editor"}} {
		if _, err := a.db.Exec("INSERT INTO members VALUES(?,?,?)", timelineID, member.id, member.role); err != nil {
			t.Fatal(err)
		}
	}
	for _, item := range []struct{ id, author, visibility, title string }{
		{"public-cap", ownerID, "timeline", "Visible"},
		{"private-cap", ownerID, "private", "Owner private title"},
		{"private-then-public", ownerID, "timeline", "Now public"},
	} {
		if _, err := a.db.Exec("INSERT INTO capsules VALUES(?,?,?,?,?,?,?,?,?)", item.id, timelineID, item.author, item.title, "body", "2026-11-28", 0, item.visibility, nowAt); err != nil {
			t.Fatal(err)
		}
		if _, err := a.db.Exec("INSERT INTO capsule_sync_state(capsule_id,version) VALUES(?,1)", item.id); err != nil {
			t.Fatal(err)
		}
		payload, _ := json.Marshal(map[string]any{"id": item.id, "title": item.title, "visibility": item.visibility})
		if _, err := a.db.Exec("INSERT INTO sync_changes(timeline_id,capsule_id,version,kind,payload_json,created_at) VALUES(?,?,?,?,?,?)", timelineID, item.id, 1, "created", string(payload), nowAt); err != nil {
			t.Fatal(err)
		}
	}
	privatePayload := `{"id":"private-then-public","title":"Previously private title","visibility":"private"}`
	publicPayload := `{"id":"private-then-public","title":"Now public","visibility":"timeline"}`
	if _, err := a.db.Exec("INSERT INTO sync_changes(timeline_id,capsule_id,version,kind,payload_json,created_at) VALUES(?,?,?,?,?,?)", timelineID, "private-then-public", 1, "created", privatePayload, nowAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO sync_changes(timeline_id,capsule_id,version,kind,payload_json,created_at) VALUES(?,?,?,?,?,?)", timelineID, "private-then-public", 2, "updated", publicPayload, nowAt+1); err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest("GET", "/api/v1/capsules?timelineId="+timelineID, nil)
	request.Header.Set("Authorization", "Bearer "+editorID+"-session")
	response := httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	var visible []any
	if err := json.Unmarshal(response.Body.Bytes(), &visible); err != nil {
		t.Fatal(err)
	}
	if got := len(visible); got != 2 {
		t.Fatalf("editor current list returned %d capsules: %v", got, visible)
	}
	_, legacy := call(t, mux, "GET", "/tc/capsule/page", editorID+"-session", nil)
	legacyData := legacy["data"].(map[string]any)["records"].([]any)
	if got := len(legacyData); got != 2 {
		t.Fatalf("editor legacy list returned %d capsules: %v", got, legacy)
	}
	_, changes := call(t, mux, "GET", "/api/v1/sync/changes?timelineId="+timelineID+"&since=0", editorID+"-session", nil)
	changeItems := changes["items"].([]any)
	if len(changeItems) != 3 {
		t.Fatalf("private capsule leaked in sync changes: %v", changes)
	}
	for _, item := range changeItems {
		entry := item.(map[string]any)
		payload := entry["payload"].(map[string]any)
		if payload["title"] == "Previously private title" {
			t.Fatalf("old private sync payload leaked after visibility changed: %v", changes)
		}
	}
	status, _ := call(t, mux, "POST", "/api/v1/sync/operations", editorID+"-session", map[string]any{"operationId": "edit-private", "kind": "save_capsule", "timelineId": timelineID, "capsuleId": "private-cap", "baseVersion": 1, "capsule": map[string]any{"title": "stolen", "eventDate": "2026-11-28", "visibility": "private"}})
	if status != http.StatusForbidden {
		t.Fatalf("editor private update status=%d", status)
	}
	status, _ = call(t, mux, "POST", "/api/v1/capsules/private-cap/comments", editorID+"-session", map[string]string{"body": "should be hidden"})
	if status != http.StatusNotFound {
		t.Fatalf("private comment status=%d", status)
	}
}

func TestCapsuleSearchFiltersPermissionsAndPages(t *testing.T) {
	a, mux := testApp(t)
	nowAt := now()
	ownerID, viewerID, timelineID := "search-owner", "search-viewer", "search-timeline"
	for _, row := range []struct{ id, login string }{{ownerID, "owner"}, {viewerID, "viewer"}} {
		if _, err := a.db.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", row.id, row.login, row.login, hash("secret12"), "member", nowAt); err != nil {
			t.Fatal(err)
		}
		if _, err := a.db.Exec("INSERT INTO sessions VALUES(?,?,?)", row.id+"-session", row.id, nowAt+3600000); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := a.db.Exec("INSERT INTO timelines VALUES(?,?,?,?,?)", timelineID, "Family", "2020-01-01", 0, nowAt); err != nil {
		t.Fatal(err)
	}
	for _, row := range []struct{ id, role string }{{ownerID, "owner"}, {viewerID, "viewer"}} {
		if _, err := a.db.Exec("INSERT INTO members VALUES(?,?,?)", timelineID, row.id, row.role); err != nil {
			t.Fatal(err)
		}
	}
	for _, row := range []struct {
		id, title, body, visibility string
		deleted                     bool
	}{
		{"walk-one", "Family walk", "by the lake", "timeline", false},
		{"walk-two", "Weekend notes", "A WALK near home", "timeline", false},
		{"walk-private", "Private walk", "secret", "private", false},
		{"walk-deleted", "Deleted walk", "old", "timeline", true},
	} {
		if _, err := a.db.Exec("INSERT INTO capsules VALUES(?,?,?,?,?,?,?,?,?)", row.id, timelineID, ownerID, row.title, row.body, "2026-11-28", 0, row.visibility, nowAt); err != nil {
			t.Fatal(err)
		}
		var deleted any
		if row.deleted {
			deleted = nowAt
		}
		if _, err := a.db.Exec("INSERT INTO capsule_sync_state(capsule_id,version,deleted_at) VALUES(?,1,?)", row.id, deleted); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := a.db.Exec("INSERT INTO timelines VALUES(?,?,?,?,?)", "search-unjoined", "Other", "2020-01-01", 0, nowAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO members VALUES(?,?,?)", "search-unjoined", ownerID, "owner"); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO capsules VALUES(?,?,?,?,?,?,?,?,?)", "walk-unjoined", "search-unjoined", ownerID, "Another walk", "", "2026-11-28", 0, "timeline", nowAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO capsule_sync_state(capsule_id,version) VALUES(?,1)", "walk-unjoined"); err != nil {
		t.Fatal(err)
	}
	status, result := call(t, mux, http.MethodGet, "/api/v1/search?timelineId="+timelineID+"&q=WALK&limit=1", viewerID+"-session", nil)
	if status != http.StatusOK || result["total"] != float64(2) || result["limit"] != float64(1) || result["offset"] != float64(0) || result["nextOffset"] != float64(1) {
		t.Fatalf("viewer first page status=%d result=%v", status, result)
	}
	first := result["items"].([]any)
	if len(first) != 1 || first[0].(map[string]any)["id"] != "walk-two" {
		t.Fatalf("viewer first page items=%v", first)
	}
	status, result = call(t, mux, http.MethodGet, "/api/v1/search?timelineId="+timelineID+"&q=walk&limit=1&offset=1", viewerID+"-session", nil)
	second := result["items"].([]any)
	if status != http.StatusOK || len(second) != 1 || second[0].(map[string]any)["id"] != "walk-one" || result["nextOffset"] != nil {
		t.Fatalf("viewer second page status=%d result=%v", status, result)
	}
	status, page := call(t, mux, http.MethodGet, "/api/v1/capsules?timelineId="+timelineID+"&limit=1", viewerID+"-session", nil)
	pageItems, ok := page["items"].([]any)
	if status != http.StatusOK || !ok || page["total"] != float64(2) || len(pageItems) != 1 || page["nextOffset"] != float64(1) {
		t.Fatalf("timeline first page status=%d result=%v", status, page)
	}
	status, page = call(t, mux, http.MethodGet, "/api/v1/capsules?timelineId="+timelineID+"&limit=1&offset=1", viewerID+"-session", nil)
	pageItems, ok = page["items"].([]any)
	if status != http.StatusOK || !ok || page["total"] != float64(2) || len(pageItems) != 1 || page["nextOffset"] != nil {
		t.Fatalf("timeline second page status=%d result=%v", status, page)
	}
	status, _ = call(t, mux, http.MethodGet, "/api/v1/capsules?timelineId="+timelineID+"&limit=101", viewerID+"-session", nil)
	if status != http.StatusBadRequest {
		t.Fatalf("invalid timeline page limit status=%d", status)
	}
	status, detail := call(t, mux, http.MethodGet, "/api/v1/capsules/walk-one", viewerID+"-session", nil)
	if status != http.StatusOK || detail["id"] != "walk-one" {
		t.Fatalf("visible detail status=%d result=%v", status, detail)
	}
	status, _ = call(t, mux, http.MethodGet, "/api/v1/capsules/walk-private", viewerID+"-session", nil)
	if status != http.StatusNotFound {
		t.Fatalf("private detail must be hidden from another member, status=%d", status)
	}
	status, result = call(t, mux, http.MethodGet, "/api/v1/search?timelineId="+timelineID+"&q=walk", ownerID+"-session", nil)
	if status != http.StatusOK || result["total"] != float64(3) {
		t.Fatalf("owner should see own private result: status=%d result=%v", status, result)
	}
	status, result = call(t, mux, http.MethodGet, "/api/v1/search?q=walk", viewerID+"-session", nil)
	if status != http.StatusOK || result["total"] != float64(2) {
		t.Fatalf("global search should include only joined, visible records: status=%d result=%v", status, result)
	}
	for _, target := range []string{
		"/api/v1/search?timelineId=" + timelineID,
		"/api/v1/search?timelineId=" + timelineID + "&q=%25&limit=101",
		"/api/v1/search?timelineId=" + timelineID + "&q=%25&offset=-1",
		"/api/v1/search?timelineId=" + timelineID + "&q=%25&offset=1000001",
	} {
		status, _ = call(t, mux, http.MethodGet, target, viewerID+"-session", nil)
		if status != http.StatusBadRequest {
			t.Fatalf("invalid search %q status=%d", target, status)
		}
	}
	status, _ = call(t, mux, http.MethodGet, "/api/v1/search?timelineId="+timelineID+"&q=walk", "", nil)
	if status != http.StatusUnauthorized {
		t.Fatalf("unauthenticated search status=%d", status)
	}
}

func TestShareAppendRequiresExistingTargetAndOwnerAuthorization(t *testing.T) {
	a, mux := testApp(t)
	nowAt := now()
	ownerID, viewerID, timelineID := "share-owner", "share-viewer", "share-timeline"
	for _, row := range []struct{ id, login string }{{ownerID, "owner"}, {viewerID, "viewer"}} {
		if _, err := a.db.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", row.id, row.login, row.login, hash("secret12"), "member", nowAt); err != nil {
			t.Fatal(err)
		}
		if _, err := a.db.Exec("INSERT INTO sessions VALUES(?,?,?)", row.id+"-session", row.id, nowAt+3600000); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := a.db.Exec("INSERT INTO timelines VALUES(?,?,?,?,?)", timelineID, "Family", "", 0, nowAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO members VALUES(?,?,?)", timelineID, ownerID, "owner"); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO members VALUES(?,?,?)", timelineID, viewerID, "viewer"); err != nil {
		t.Fatal(err)
	}
	for _, item := range []struct{ id, author, visibility string }{{"share-public", ownerID, "timeline"}, {"share-private", ownerID, "private"}} {
		if _, err := a.db.Exec("INSERT INTO capsules VALUES(?,?,?,?,?,?,?,?,?)", item.id, timelineID, item.author, item.id, "", "2026-11-28", 0, item.visibility, nowAt); err != nil {
			t.Fatal(err)
		}
		if _, err := a.db.Exec("INSERT INTO capsule_sync_state(capsule_id,version) VALUES(?,1)", item.id); err != nil {
			t.Fatal(err)
		}
	}
	status, _ := call(t, mux, "POST", "/api/v1/shares", ownerID+"-session", map[string]any{"timelineId": timelineID, "capsuleIds": []string{"share-public"}})
	if status != http.StatusNotFound {
		t.Fatalf("implicit share creation status=%d", status)
	}
	status, _ = call(t, mux, "POST", "/api/v1/shares", viewerID+"-session", map[string]any{"timelineId": timelineID, "capsuleIds": []string{"share-public"}, "create": true})
	if status != http.StatusForbidden {
		t.Fatalf("viewer share creation status=%d", status)
	}
	status, _ = call(t, mux, "POST", "/api/v1/shares", ownerID+"-session", map[string]any{"timelineId": timelineID, "capsuleIds": []string{"share-private"}, "create": true})
	if status != http.StatusForbidden {
		t.Fatalf("private capsule share status=%d", status)
	}
}

func TestShareExpiresAndRenewalKeepsTheOriginalURL(t *testing.T) {
	a, mux := testApp(t)
	if status, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); status != http.StatusCreated {
		t.Fatalf("setup=%d", status)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	token := login["token"].(string)
	_, timeline := call(t, mux, "POST", "/api/v1/timelines", token, map[string]string{"name": "Family"})
	timelineID := timeline["id"].(string)
	_, capsule := call(t, mux, "POST", "/api/v1/capsules", token, map[string]any{"timelineId": timelineID, "title": "Public memory", "eventDate": "2026-11-28", "visibility": "timeline"})
	capsuleID := capsule["id"].(string)
	status, created := call(t, mux, "POST", "/api/v1/shares", token, map[string]any{"timelineId": timelineID, "capsuleIds": []string{capsuleID}, "create": true, "expiresInDays": 1})
	if status != http.StatusCreated {
		t.Fatalf("create share=%d %v", status, created)
	}
	shareToken := created["token"].(string)
	var shareID string
	if err := a.db.QueryRow("SELECT id FROM shares WHERE token=?", shareToken).Scan(&shareID); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("UPDATE shares SET expires_at=? WHERE id=?", now()-1, shareID); err != nil {
		t.Fatal(err)
	}
	if status, _ := call(t, mux, "GET", "/s/"+shareToken+"?data=1", "", nil); status != http.StatusGone {
		t.Fatalf("expired share status=%d", status)
	}
	status, renewed := call(t, mux, "POST", "/api/v1/shares/"+shareID+"/renew", token, map[string]any{"expiresInDays": 30})
	if status != http.StatusOK || renewed["token"] != shareToken || !strings.HasSuffix(renewed["url"].(string), "/s/"+shareToken) {
		t.Fatalf("renewal changed the original URL: status=%d result=%v", status, renewed)
	}
	if status, data := call(t, mux, "GET", "/s/"+shareToken+"?data=1", "", nil); status != http.StatusOK || data["status"] != "active" {
		t.Fatalf("renewed share status=%d data=%v", status, data)
	}
	var expiresAt int64
	if err := a.db.QueryRow("SELECT expires_at FROM shares WHERE id=?", shareID).Scan(&expiresAt); err != nil || expiresAt <= now() {
		t.Fatalf("renewed expiry=%d error=%v", expiresAt, err)
	}
}

func TestConcurrentSetupCreatesOneAdministratorAndLogoutRevokesSession(t *testing.T) {
	a, mux := testApp(t)
	a.captchaRequired = true
	const attempts = 8
	remote := "192.0.2.12:4000"
	start := make(chan struct{})
	statuses := make(chan int, attempts)
	var wg sync.WaitGroup
	for i := 0; i < attempts; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			payload, _ := json.Marshal(map[string]string{"login": "first", "password": "secret12", "name": "Owner"})
			request := httptest.NewRequest("POST", "/api/v1/auth/setup", bytes.NewReader(payload))
			request.RemoteAddr = remote
			request.Header.Set("Content-Type", "application/json")
			response := httptest.NewRecorder()
			mux.ServeHTTP(response, request)
			statuses <- response.Code
		}()
	}
	close(start)
	wg.Wait()
	close(statuses)
	successes := 0
	for status := range statuses {
		if status == http.StatusCreated {
			successes++
		}
	}
	var users, owners, timelines int
	_ = a.db.QueryRow("SELECT count(*) FROM users").Scan(&users)
	_ = a.db.QueryRow("SELECT count(*) FROM users WHERE role='administrator'").Scan(&owners)
	_ = a.db.QueryRow("SELECT count(*) FROM timelines").Scan(&timelines)
	if successes != 1 || users != 1 || owners != 1 || timelines != 1 {
		t.Fatalf("setup results: success=%d users=%d admins=%d timelines=%d", successes, users, owners, timelines)
	}
	loginToken := testCaptchaToken(t, a, "login", remote)
	loginBody, _ := json.Marshal(map[string]string{"login": "first", "password": "secret12", "client": "app", "captchaToken": loginToken})
	loginResponse := testCaptchaCall(t, a.login, http.MethodPost, "/api/v1/auth/login", string(loginBody), remote)
	var login map[string]any
	if err := json.Unmarshal(loginResponse.Body.Bytes(), &login); err != nil || loginResponse.Code != http.StatusOK {
		t.Fatalf("login status=%d body=%s err=%v", loginResponse.Code, loginResponse.Body.String(), err)
	}
	token := login["token"].(string)
	if status, _ := call(t, mux, "GET", "/api/v1/auth/me", token, nil); status != http.StatusOK {
		t.Fatalf("session before logout=%d", status)
	}
	if status, _ := call(t, mux, "POST", "/api/v1/auth/logout", token, nil); status != http.StatusOK {
		t.Fatalf("logout=%d", status)
	}
	if status, _ := call(t, mux, "GET", "/api/v1/auth/me", token, nil); status != http.StatusUnauthorized {
		t.Fatalf("session after logout=%d", status)
	}
}

func TestSetupCreatesOwnerAndWebCookieWritesRequireCSRF(t *testing.T) {
	_, mux := testApp(t)
	setupRequest := httptest.NewRequest("POST", "/api/v1/auth/setup", strings.NewReader(`{"login":"first","password":"secret12","name":"Owner"}`))
	setupRequest.Header.Set("Content-Type", "application/json")
	setupRequest.AddCookie(&http.Cookie{Name: "clara_session", Value: "stale-session"})
	setupResponse := httptest.NewRecorder()
	cors(mux).ServeHTTP(setupResponse, setupRequest)
	if setupResponse.Code != http.StatusCreated {
		t.Fatalf("bootstrap setup with stale session cookie status=%d body=%s", setupResponse.Code, setupResponse.Body.String())
	}
	if status, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "second", "password": "secret12", "name": "Owner"}); status != http.StatusConflict {
		t.Fatalf("second setup status=%d", status)
	}

	webLogin := httptest.NewRequest("POST", "/api/v1/auth/login", strings.NewReader(`{"login":"first","password":"secret12"}`))
	webLogin.Header.Set("Content-Type", "application/json")
	webResponse := httptest.NewRecorder()
	mux.ServeHTTP(webResponse, webLogin)
	var loginBody map[string]any
	_ = json.Unmarshal(webResponse.Body.Bytes(), &loginBody)
	if loginBody["token"] != nil {
		t.Fatal("web login exposed the session token in JSON")
	}
	var sessionCookie, csrfCookie *http.Cookie
	for _, cookie := range webResponse.Result().Cookies() {
		if cookie.Name == "clara_session" {
			sessionCookie = cookie
		}
		if cookie.Name == "clara_csrf" {
			csrfCookie = cookie
		}
	}
	if sessionCookie == nil || csrfCookie == nil || !sessionCookie.HttpOnly || sessionCookie.SameSite != http.SameSiteStrictMode {
		t.Fatalf("web cookies missing security attributes: session=%v csrf=%v", sessionCookie, csrfCookie)
	}
	protected := cors(mux)
	request := httptest.NewRequest("POST", "/api/v1/timelines", strings.NewReader(`{"name":"Family"}`))
	request.AddCookie(sessionCookie)
	denied := httptest.NewRecorder()
	protected.ServeHTTP(denied, request)
	if denied.Code != http.StatusForbidden {
		t.Fatalf("cookie write without CSRF status=%d", denied.Code)
	}
	request = httptest.NewRequest("POST", "/api/v1/timelines", strings.NewReader(`{"name":"Family"}`))
	request.AddCookie(sessionCookie)
	request.AddCookie(csrfCookie)
	request.Header.Set("X-Clara-CSRF", csrfCookie.Value)
	allowed := httptest.NewRecorder()
	protected.ServeHTTP(allowed, request)
	if allowed.Code != http.StatusCreated {
		t.Fatalf("cookie write with CSRF status=%d body=%s", allowed.Code, allowed.Body.String())
	}
}

func TestPublicShareServesMetadataStrippedImageDerivative(t *testing.T) {
	a, mux := testApp(t)
	nowAt := now()
	ownerID, timelineID := "image-owner", "image-timeline"
	if _, err := a.db.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", ownerID, "owner", "Owner", hash("secret12"), "member", nowAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO sessions VALUES(?,?,?)", ownerID+"-session", ownerID, nowAt+3600000); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO timelines VALUES(?,?,?,?,?)", timelineID, "Family", "", 0, nowAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO members VALUES(?,?,?)", timelineID, ownerID, "owner"); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO capsules VALUES(?,?,?,?,?,?,?,?,?)", "image-cap", timelineID, ownerID, "Photo", "", "2026-11-28", 0, "timeline", nowAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO capsule_sync_state(capsule_id,version) VALUES(?,1)", "image-cap"); err != nil {
		t.Fatal(err)
	}
	source := filepath.Join(t.TempDir(), "photo.png")
	file, err := os.Create(source)
	if err != nil {
		t.Fatal(err)
	}
	if err = png.Encode(file, image.NewRGBA(image.Rect(0, 0, 12, 8))); err != nil {
		t.Fatal(err)
	}
	if err = file.Close(); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(source)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO media_files VALUES(?,?,?,?,?,?)", "image-media", ownerID, "photo.png", source, info.Size(), nowAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO capsule_media VALUES(?,?,0)", "image-cap", "image-media"); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO shares(id,timeline_id,token,created_at) VALUES(?,?,?,?)", "image-share", timelineID, "image-token", nowAt); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO share_items VALUES(?,?)", "image-share", "image-cap"); err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest("GET", "/s/image-token/media/image-media", nil)
	response := httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	if response.Code != http.StatusOK || response.Header().Get("Content-Type") != "image/jpeg" {
		t.Fatalf("derived image response=%d %q", response.Code, response.Header().Get("Content-Type"))
	}
	if _, format, err := image.Decode(bytes.NewReader(response.Body.Bytes())); err != nil || format != "jpeg" {
		t.Fatalf("response isn't a JPEG derivative: format=%q error=%v", format, err)
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(source), ".clara-share")); err != nil {
		t.Fatalf("share derivative was not materialized: %v", err)
	}
}

func TestResumableUploadContinuesFromTheConfirmedOffset(t *testing.T) {
	a, mux := testApp(t)
	dataDir := t.TempDir()
	t.Setenv("CLARA_DATA", dataDir)
	if status, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); status != http.StatusCreated {
		t.Fatalf("setup=%d", status)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	token := login["token"].(string)
	uploadID := "resume-upload-1"
	status, created := call(t, mux, "POST", "/api/v1/media/uploads", token, map[string]any{"uploadId": uploadID, "name": "clip.bin", "size": 6})
	if status != http.StatusCreated || created["offset"] != float64(0) {
		t.Fatalf("create session status=%d result=%v", status, created)
	}
	putChunk := func(start, end int, contents string) (int, map[string]any) {
		req := httptest.NewRequest(http.MethodPut, "/api/v1/media/uploads/"+uploadID, strings.NewReader(contents))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Range", fmt.Sprintf("bytes %d-%d/6", start, end))
		response := httptest.NewRecorder()
		mux.ServeHTTP(response, req)
		var result map[string]any
		_ = json.Unmarshal(response.Body.Bytes(), &result)
		return response.Code, result
	}
	status, first := putChunk(0, 2, "abc")
	if status != http.StatusAccepted || first["offset"] != float64(3) {
		t.Fatalf("first chunk status=%d result=%v", status, first)
	}
	status, resumed := call(t, mux, "GET", "/api/v1/media/uploads/"+uploadID, token, nil)
	if status != http.StatusOK || resumed["offset"] != float64(3) {
		t.Fatalf("confirmed resume offset status=%d result=%v", status, resumed)
	}
	if status, mismatch := putChunk(0, 2, "abc"); status != http.StatusConflict || mismatch["expectedOffset"] != float64(3) {
		t.Fatalf("stale retry status=%d result=%v", status, mismatch)
	}
	status, completed := putChunk(3, 5, "def")
	if status != http.StatusCreated || completed["status"] != "stored" {
		t.Fatalf("final chunk status=%d result=%v", status, completed)
	}
	var path string
	if err := a.db.QueryRow("SELECT path FROM media_files WHERE id=?", completed["id"]).Scan(&path); err != nil {
		t.Fatal(err)
	}
	contents, err := os.ReadFile(path)
	if err != nil || string(contents) != "abcdef" {
		t.Fatalf("resumed file=%q error=%v", contents, err)
	}
	status, stored := call(t, mux, "GET", "/api/v1/media/uploads/"+uploadID, token, nil)
	if status != http.StatusOK || stored["id"] != completed["id"] || stored["status"] != "stored" {
		t.Fatalf("completed upload lookup status=%d result=%v", status, stored)
	}
}

func TestMediaUploadIsIdempotentByUploadID(t *testing.T) {
	a, mux := testApp(t)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != 201 {
		t.Fatalf("setup=%d", code)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	token := login["token"].(string)
	data := t.TempDir()
	t.Setenv("CLARA_DATA", data)
	upload := func(contents string) (int, map[string]any) {
		var body bytes.Buffer
		writer := multipart.NewWriter(&body)
		_ = writer.WriteField("uploadId", "stable-upload-1")
		file, err := writer.CreateFormFile("file", "photo.jpg")
		if err != nil {
			t.Fatal(err)
		}
		_, _ = file.Write([]byte(contents))
		_ = writer.Close()
		req := httptest.NewRequest("POST", "/api/v1/media/upload", &body)
		req.Header.Set("Content-Type", writer.FormDataContentType())
		req.Header.Set("Authorization", "Bearer "+token)
		response := httptest.NewRecorder()
		mux.ServeHTTP(response, req)
		var result map[string]any
		_ = json.Unmarshal(response.Body.Bytes(), &result)
		return response.Code, result
	}
	code, first := upload("image-data")
	if code != 201 {
		t.Fatalf("first upload status=%d result=%v", code, first)
	}
	code, second := upload("image-data")
	if code != 200 || second["id"] != first["id"] {
		t.Fatalf("retry status=%d first=%v second=%v", code, first, second)
	}
	code, changed := upload("different-content")
	if code != 409 {
		t.Fatalf("same upload ID with different file status=%d result=%v", code, changed)
	}
	var count int
	if err := a.db.QueryRow("SELECT count(*) FROM media_files").Scan(&count); err != nil || count != 1 {
		t.Fatalf("media count=%d error=%v", count, err)
	}
}

func TestSyncOperationsAreIdempotentVersionedAndCursorReadable(t *testing.T) {
	a, mux := testApp(t)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != 201 {
		t.Fatalf("setup=%d", code)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	token := login["token"].(string)
	_, timeline := call(t, mux, "POST", "/api/v1/timelines", token, map[string]string{"name": "家庭"})
	tid := timeline["id"].(string)
	var ownerID string
	if err := a.db.QueryRow("SELECT id FROM users WHERE login='owner'").Scan(&ownerID); err != nil {
		t.Fatal(err)
	}
	mediaIDs := []string{"media-1", "media-2", "media-3", "media-4", "media-5", "media-6"}
	for _, mediaID := range mediaIDs {
		if _, err := a.db.Exec("INSERT INTO media_files VALUES(?,?,?,?,?,?)", mediaID, ownerID, mediaID+".jpg", "", 1, now()); err != nil {
			t.Fatal(err)
		}
	}
	operation := map[string]any{"operationId": "op-1", "kind": "save_capsule", "timelineId": tid, "capsuleId": "local-cap-1", "baseVersion": 0, "capsule": map[string]any{"id": "local-cap-1", "title": "离线添加", "body": "queued", "eventDate": "2026-01-02", "milestone": false, "visibility": "timeline", "mediaIds": mediaIDs}}
	if code, result := call(t, mux, "POST", "/api/v1/sync/operations", token, operation); code != 200 || result["version"] != float64(1) {
		t.Fatalf("first operation status=%d result=%v", code, result)
	}
	if code, result := call(t, mux, "POST", "/api/v1/sync/operations", token, operation); code != 200 || result["version"] != float64(1) {
		t.Fatalf("idempotent retry status=%d result=%v", code, result)
	}
	var count int
	if err := a.db.QueryRow("SELECT count(*) FROM capsules WHERE id='local-cap-1'").Scan(&count); err != nil || count != 1 {
		t.Fatalf("capsule count after retry=%d error=%v", count, err)
	}
	if code, changes := call(t, mux, "GET", "/api/v1/sync/changes?timelineId="+tid+"&since=0", token, nil); code != 200 || len(changes["items"].([]any)) != 1 || changes["cursor"] == float64(0) {
		t.Fatalf("initial change feed status=%d result=%v", code, changes)
	}
	reorderedMediaIDs := []string{"media-6", "media-1", "media-2", "media-3", "media-4", "media-5"}
	update := map[string]any{"operationId": "op-2", "kind": "save_capsule", "timelineId": tid, "capsuleId": "local-cap-1", "baseVersion": 1, "capsule": map[string]any{"id": "local-cap-1", "title": "修订", "body": "updated", "eventDate": "2026-01-02", "milestone": true, "visibility": "timeline", "mediaIds": reorderedMediaIDs}}
	if code, result := call(t, mux, "POST", "/api/v1/sync/operations", token, update); code != 200 || result["version"] != float64(2) {
		t.Fatalf("update status=%d result=%v", code, result)
	}
	rows, err := a.db.Query("SELECT media_id FROM capsule_media WHERE capsule_id=? ORDER BY position", "local-cap-1")
	if err != nil {
		t.Fatal(err)
	}
	var persistedMediaIDs []string
	for rows.Next() {
		var mediaID string
		if err := rows.Scan(&mediaID); err != nil {
			rows.Close()
			t.Fatal(err)
		}
		persistedMediaIDs = append(persistedMediaIDs, mediaID)
	}
	rows.Close()
	if strings.Join(persistedMediaIDs, ",") != strings.Join(reorderedMediaIDs, ",") {
		t.Fatalf("reordered media IDs were not persisted: got %v want %v", persistedMediaIDs, reorderedMediaIDs)
	}
	update["operationId"] = "op-stale"
	if code, result := call(t, mux, "POST", "/api/v1/sync/operations", token, update); code != 409 || result["currentVersion"] != float64(2) {
		t.Fatalf("stale update status=%d result=%v", code, result)
	}
	if code, changes := call(t, mux, "GET", "/api/v1/sync/changes?timelineId="+tid+"&since=1", token, nil); code != 200 || len(changes["items"].([]any)) != 1 || changes["cursor"] == float64(1) {
		t.Fatalf("incremental feed status=%d result=%v", code, changes)
	}
	if code, reset := call(t, mux, "GET", "/api/v1/sync/changes?timelineId="+tid+"&since=99999", token, nil); code != 200 || reset["resetRequired"] != true || reset["historyGeneration"] == nil || reset["permissionRevision"] == nil {
		t.Fatalf("expired cursor reset status=%d result=%v", code, reset)
	}
	_, otherTimeline := call(t, mux, "POST", "/api/v1/timelines", token, map[string]string{"name": "另一条时间线"})
	update["timelineId"] = otherTimeline["id"]
	update["operationId"] = "op-cross-timeline"
	update["baseVersion"] = 2
	if code, _ := call(t, mux, "POST", "/api/v1/sync/operations", token, update); code != 404 {
		t.Fatalf("cross-timeline capsule update=%d", code)
	}
	remove := map[string]any{"operationId": "op-delete", "kind": "delete_capsule", "timelineId": tid, "capsuleId": "local-cap-1", "baseVersion": 2}
	if code, result := call(t, mux, "POST", "/api/v1/sync/operations", token, remove); code != 200 || result["version"] != float64(3) || result["status"] != "deleted" {
		t.Fatalf("offline delete status=%d result=%v", code, result)
	}
	if code, result := call(t, mux, "POST", "/api/v1/sync/operations", token, remove); code != 200 || result["version"] != float64(3) {
		t.Fatalf("offline delete retry status=%d result=%v", code, result)
	}
	restore := map[string]any{"operationId": "op-restore", "kind": "restore_capsule", "timelineId": tid, "capsuleId": "local-cap-1", "baseVersion": 3}
	if code, result := call(t, mux, "POST", "/api/v1/sync/operations", token, restore); code != 200 || result["version"] != float64(4) || result["status"] != "restored" {
		t.Fatalf("offline restore status=%d result=%v", code, result)
	}
}

func TestCapsuleDeleteMovesToTrashAndRestorePublishesSyncChanges(t *testing.T) {
	a, mux := testApp(t)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != 201 {
		t.Fatalf("setup=%d", code)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	token := login["token"].(string)
	_, timeline := call(t, mux, "POST", "/api/v1/timelines", token, map[string]string{"name": "家庭"})
	tid := timeline["id"].(string)
	_, created := call(t, mux, "POST", "/api/v1/capsules", token, map[string]any{"timelineId": tid, "title": "first", "eventDate": "2026-01-02", "body": "kept"})
	cid := created["id"].(string)
	if code, _ := call(t, mux, http.MethodDelete, "/api/v1/capsules/"+cid, token, nil); code != http.StatusOK {
		t.Fatalf("delete=%d", code)
	}
	var deletedAt sql.NullInt64
	var version int64
	if err := a.db.QueryRow("SELECT deleted_at,version FROM capsule_sync_state WHERE capsule_id=?", cid).Scan(&deletedAt, &version); err != nil || !deletedAt.Valid || version != 2 {
		t.Fatalf("after delete: deletedAt=%v version=%d err=%v", deletedAt, version, err)
	}
	request := httptest.NewRequest("GET", "/api/v1/capsules?timelineId="+tid, nil)
	request.Header.Set("Authorization", "Bearer "+token)
	response := httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	var active []capsule
	if err := json.Unmarshal(response.Body.Bytes(), &active); err != nil || len(active) != 0 {
		t.Fatalf("active list status=%d items=%v err=%v", response.Code, active, err)
	}
	request = httptest.NewRequest("GET", "/api/v1/capsules?timelineId="+tid+"&includeDeleted=true", nil)
	request.Header.Set("Authorization", "Bearer "+token)
	response = httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	var trash []capsule
	if err := json.Unmarshal(response.Body.Bytes(), &trash); err != nil || len(trash) != 1 || !trash[0].Deleted {
		t.Fatalf("trash list status=%d items=%v err=%v", response.Code, trash, err)
	}
	if code, result := call(t, mux, http.MethodPost, "/api/v1/capsules/"+cid+"/restore", token, nil); code != http.StatusOK || result["status"] != "restored" {
		t.Fatalf("restore status=%d result=%v", code, result)
	}
	if err := a.db.QueryRow("SELECT deleted_at,version FROM capsule_sync_state WHERE capsule_id=?", cid).Scan(&deletedAt, &version); err != nil || deletedAt.Valid || version != 3 {
		t.Fatalf("after restore: deletedAt=%v version=%d err=%v", deletedAt, version, err)
	}
	var changes int
	if err := a.db.QueryRow("SELECT count(*) FROM sync_changes WHERE capsule_id=? AND kind IN ('deleted','restored')", cid).Scan(&changes); err != nil || changes != 2 {
		t.Fatalf("lifecycle sync changes=%d err=%v", changes, err)
	}
}

func TestTimelineMembersHaveEnforcedRolesAndTransferOwnership(t *testing.T) {
	a, mux := testApp(t)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != 201 {
		t.Fatalf("setup=%d", code)
	}
	_, ownerLogin := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	ownerToken := ownerLogin["token"].(string)
	_, created := call(t, mux, "POST", "/api/v1/timelines", ownerToken, map[string]string{"name": "家庭"})
	tid := created["id"].(string)
	_, invitation := call(t, mux, "POST", "/api/v1/invitations", ownerToken, map[string]string{"timelineId": tid, "role": "viewer"})
	if code, _ := call(t, mux, "POST", "/api/v1/auth/register", "", map[string]string{"login": "member", "password": "secret12", "name": "Member", "inviteToken": invitation["token"].(string)}); code != 201 {
		t.Fatalf("register member=%d", code)
	}
	_, memberLogin := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "member", "password": "secret12", "client": "app"})
	memberToken := memberLogin["token"].(string)
	var memberID string
	if err := a.db.QueryRow("SELECT id FROM users WHERE login='member'").Scan(&memberID); err != nil {
		t.Fatal(err)
	}
	if code, members := call(t, mux, "GET", "/api/v1/timelines/"+tid+"/members", ownerToken, nil); code != 200 || len(members["items"].([]any)) != 2 {
		t.Fatalf("list members status=%d result=%v", code, members)
	}
	if code, _ := call(t, mux, "GET", "/api/v1/timelines/"+tid+"/members", memberToken, nil); code != 403 {
		t.Fatalf("non-owner member listing=%d", code)
	}
	if code, _ := call(t, mux, "POST", "/api/v1/capsules", memberToken, map[string]any{"timelineId": tid, "title": "拒绝发布", "eventDate": "2026-01-01"}); code != 403 {
		t.Fatalf("viewer capsule create=%d", code)
	}
	if code, _ := call(t, mux, "PATCH", "/api/v1/timelines/"+tid+"/members/"+memberID, ownerToken, map[string]string{"role": "editor"}); code != 200 {
		t.Fatalf("promote editor=%d", code)
	}
	if code, _ := call(t, mux, "POST", "/api/v1/capsules", memberToken, map[string]any{"timelineId": tid, "title": "允许发布", "eventDate": "2026-01-01"}); code != 201 {
		t.Fatalf("editor capsule create=%d", code)
	}
	if code, result := call(t, mux, "POST", "/api/v1/timelines/"+tid+"/members/"+memberID+"/owner", ownerToken, nil); code != 200 || result["status"] != "transferred" {
		t.Fatalf("transfer ownership status=%d result=%v", code, result)
	}
	if code, _ := call(t, mux, "DELETE", "/api/v1/timelines/"+tid+"/members/"+memberID, ownerToken, nil); code != 403 {
		t.Fatalf("former owner can remove new owner=%d", code)
	}
	if code, _ := call(t, mux, "DELETE", "/api/v1/timelines/"+tid+"/members/"+memberID, memberToken, nil); code != 409 {
		t.Fatalf("last owner can be removed=%d", code)
	}
	if a.memberRole(memberID, tid) != "owner" || a.memberRole(ownerLogin["user"].(map[string]any)["id"].(string), tid) != "editor" {
		t.Fatalf("unexpected post-transfer roles: new owner=%q old owner=%q", a.memberRole(memberID, tid), a.memberRole(ownerLogin["user"].(map[string]any)["id"].(string), tid))
	}
}

func TestInvitationsCanBeListedRevokedAndAcceptedOnlyOnce(t *testing.T) {
	a, mux := testApp(t)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"login": "owner", "password": "secret12", "name": "Owner"}); code != 201 {
		t.Fatalf("setup=%d", code)
	}
	_, ownerLogin := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "owner", "password": "secret12", "client": "app"})
	ownerToken := ownerLogin["token"].(string)
	_, created := call(t, mux, "POST", "/api/v1/timelines", ownerToken, map[string]string{"name": "家庭"})
	tid := created["id"].(string)
	_, first := call(t, mux, "POST", "/api/v1/invitations", ownerToken, map[string]string{"timelineId": tid, "role": "viewer"})
	firstToken := first["token"].(string)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/register", "", map[string]string{"login": "member", "password": "secret12", "name": "Member", "inviteToken": firstToken}); code != 201 {
		t.Fatalf("register from invite=%d", code)
	}
	_, memberLogin := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"login": "member", "password": "secret12", "client": "app"})
	memberToken := memberLogin["token"].(string)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/register", "", map[string]string{"login": "duplicate", "password": "secret12", "name": "Duplicate", "inviteToken": firstToken}); code != 400 {
		t.Fatalf("used invite registration=%d", code)
	}
	_, second := call(t, mux, "POST", "/api/v1/invitations", ownerToken, map[string]any{"timelineId": tid, "role": "editor", "expireHours": 24})
	secondToken := second["token"].(string)
	if code, _ := call(t, mux, "GET", "/api/v1/invitations?timelineId="+tid, memberToken, nil); code != 403 {
		t.Fatalf("member invite listing=%d", code)
	}
	if code, _ := call(t, mux, "DELETE", "/api/v1/invitations/"+secondToken, memberToken, nil); code != 403 {
		t.Fatalf("member revoke invite=%d", code)
	}
	if code, listed := call(t, mux, "GET", "/api/v1/invitations?timelineId="+tid, ownerToken, nil); code != 200 || len(listed["items"].([]any)) != 2 {
		t.Fatalf("owner list invitations status=%d result=%v", code, listed)
	}
	var expiresAt int64
	if err := a.db.QueryRow("SELECT expires_at FROM invitations WHERE token=?", secondToken).Scan(&expiresAt); err != nil {
		t.Fatal(err)
	}
	if expiresAt-now() < 23*3600*1000 {
		t.Fatalf("24-hour expiry unexpectedly short: remaining=%d", expiresAt-now())
	}
	if code, _ := call(t, mux, "DELETE", "/api/v1/invitations/"+secondToken, ownerToken, nil); code != 200 {
		t.Fatalf("owner revoke invitation=%d", code)
	}
	if code, _ := call(t, mux, "POST", "/api/v1/auth/register", "", map[string]string{"login": "revoked", "password": "secret12", "name": "Revoked", "inviteToken": secondToken}); code != 400 {
		t.Fatalf("revoked invite registration=%d", code)
	}
	if code, _ := call(t, mux, "PATCH", "/api/v1/timelines/"+tid, ownerToken, map[string]any{"archived": true}); code != 200 {
		t.Fatalf("archive timeline=%d", code)
	}
	if code, _ := call(t, mux, "POST", "/api/v1/invitations", ownerToken, map[string]string{"timelineId": tid}); code != 404 {
		t.Fatalf("invite archived timeline=%d", code)
	}
}

func TestAdminIntegrationConfigRedactsAndEncryptsSecrets(t *testing.T) {
	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	owner := login["token"].(string)
	input := map[string]any{"name": "家庭 NAS", "baseUrl": "https://nas.example:5006/dav", "rootPath": "/photos", "username": "clara", "password": "nas-password", "previewEnabled": true, "scanHours": 24}
	if code, _ := call(t, mux, "POST", "/api/v1/admin/integrations/webdav", owner, input); code != 201 {
		t.Fatalf("create WebDAV=%d", code)
	}
	var cipherText string
	if err := a.db.QueryRow("SELECT password_cipher FROM webdav_sources").Scan(&cipherText); err != nil {
		t.Fatal(err)
	}
	if cipherText == "" || strings.Contains(cipherText, "nas-password") {
		t.Fatalf("password not encrypted: %q", cipherText)
	}
	if plain, err := a.open(cipherText); err != nil || plain != "nas-password" {
		t.Fatalf("decrypt password=%q err=%v", plain, err)
	}
	code, settings := call(t, mux, "GET", "/api/v1/admin/integrations", owner, nil)
	if code != 200 {
		t.Fatalf("settings=%d", code)
	}
	b, _ := json.Marshal(settings)
	if strings.Contains(string(b), "nas-password") || !strings.Contains(string(b), `"passwordSet":true`) {
		t.Fatalf("secret leaked or redaction flag missing: %s", b)
	}
	if code, _ := call(t, mux, "GET", "/api/v1/admin/integrations", "", nil); code != 401 {
		t.Fatalf("unauthenticated settings=%d", code)
	}
	if code, _ := call(t, mux, "PUT", "/api/v1/admin/integrations/ai-copy", owner, map[string]any{"enabled": true, "provider": "openai", "endpoint": "https://api.openai.com/v1", "model": "gpt-test", "apiKey": "test-key"}); code != 200 {
		t.Fatalf("save AI config=%d", code)
	}
	code, settings = call(t, mux, "GET", "/api/v1/admin/integrations", owner, nil)
	if code != 200 || settings["aiCopy"].(map[string]any)["secretSet"] != true {
		t.Fatalf("AI config status=%d settings=%v", code, settings)
	}
	if code, _ := call(t, mux, "PUT", "/api/v1/admin/integrations/ai-copy", owner, map[string]any{"enabled": true, "provider": "chatgpt", "model": "chatgpt"}); code != 400 {
		t.Fatalf("unconfigured ChatGPT OAuth=%d", code)
	}
}

func TestFNOSAIAlbumReadOnlyBrowseBindAndImport(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/photos/2026/jan.jpg" || r.Method != http.MethodGet {
			http.NotFound(w, r)
			return
		}
		if user, pass, ok := r.BasicAuth(); !ok || user != "dav" || pass != "secret" {
			http.Error(w, "unauthorized", 401)
			return
		}
		w.Header().Set("Content-Type", "image/jpeg")
		_, _ = w.Write([]byte("jpeg-payload"))
	}))
	defer server.Close()
	photoDB := t.TempDir() + "/photo.db"
	sourceDB, err := sql.Open("sqlite", photoDB)
	if err != nil {
		t.Fatal(err)
	}
	_, err = sourceDB.Exec(`CREATE TABLE db_version(version_code INTEGER); INSERT INTO db_version VALUES(1008);
	CREATE TABLE user(id INTEGER,nas_uid TEXT); INSERT INTO user VALUES(1,'uid-1');
	CREATE TABLE person(id INTEGER,user_id INTEGER,name TEXT,status INTEGER); INSERT INTO person VALUES(7,1,'Family',0);
	INSERT INTO person VALUES(8,1,'Earlier name',0),(9,1,char(9,32,12288),0),(10,1,NULL,0);
	CREATE TABLE face(id INTEGER,person_id INTEGER,user_id INTEGER,user_photo_id INTEGER); INSERT INTO face VALUES(1,7,1,11);
	CREATE TABLE user_photo(id INTEGER,photo_id INTEGER,user_id INTEGER,date_time TEXT); INSERT INTO user_photo VALUES(11,21,1,'2026-01-02');
	CREATE TABLE photo(id INTEGER,file_path TEXT,file_name TEXT,file_type TEXT); INSERT INTO photo VALUES(21,'/mnt/fn/2026/jan.jpg','jan.jpg','image');`)
	if err != nil {
		t.Fatal(err)
	}
	_ = sourceDB.Close()
	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	token := login["token"].(string)
	password, _ := a.seal("secret")
	sourceID := id("dav")
	if _, err = a.db.Exec("INSERT INTO webdav_sources VALUES(?,?,?,?,?,?,?,?,?,?)", sourceID, "FNOS", server.URL, "/photos", "dav", password, 1, 0, 6, now()); err != nil {
		t.Fatal(err)
	}
	config := map[string]any{"enabled": true, "provider": "fnnas", "databasePath": photoDB, "nasUid": "uid-1", "mediaRoot": "/mnt/fn", "webdavSourceId": sourceID}
	if code, data := call(t, mux, "POST", "/api/v1/admin/integrations/ai-album/test", token, config); code != 200 {
		t.Fatalf("probe=%d %v", code, data)
	}
	if code, data := call(t, mux, "PUT", "/api/v1/admin/integrations/ai-album", token, config); code != 200 {
		t.Fatalf("save=%d %v", code, data)
	}
	_, tl := call(t, mux, "POST", "/api/v1/timelines", token, map[string]string{"Name": "Family", "StartDate": "2026-01-01"})
	timelineID := tl["id"].(string)
	code, people := call(t, mux, "GET", "/api/v1/timelines/"+timelineID+"/ai-people", token, nil)
	items, ok := people["items"].([]any)
	if code != 200 || !ok || len(items) != 2 ||
		items[0].(map[string]any)["id"] != float64(7) ||
		items[1].(map[string]any)["id"] != float64(8) {
		t.Fatalf("expected named people ordered by descending media count, got %d %v", code, people)
	}
	if code, people := call(t, mux, "GET", "/api/v1/media-sources/ai-album/people?timelineId="+timelineID, token, nil); code != 200 || len(people["items"].([]any)) != 0 {
		t.Fatalf("unbound people visible=%d %v", code, people)
	}
	if code, _ := call(t, mux, "GET", "/api/v1/media-sources/ai-album/media?timelineId="+timelineID+"&personId=7", token, nil); code != 403 {
		t.Fatalf("unbound person media=%d", code)
	}
	if code, _ := call(t, mux, "PUT", "/api/v1/timelines/"+timelineID+"/ai-people", token, map[string]any{"personIds": []int{7}}); code != 200 {
		t.Fatalf("bind person=%d", code)
	}
	if code, people := call(t, mux, "GET", "/api/v1/media-sources/ai-album/people?timelineId="+timelineID, token, nil); code != 200 || len(people["items"].([]any)) != 1 {
		t.Fatalf("bound people visible=%d %v", code, people)
	}
	code, listed := call(t, mux, "GET", "/api/v1/media-sources/ai-album/media?timelineId="+timelineID+"&personId=7", token, nil)
	if code != 200 || len(listed["items"].([]any)) != 1 || listed["items"].([]any)[0].(map[string]any)["path"] != "2026/jan.jpg" {
		t.Fatalf("media list=%d %v", code, listed)
	}
	if code, dated := call(t, mux, "GET", "/api/v1/media-sources/ai-album/media?timelineId="+timelineID+"&personId=7&date=2026-01-02", token, nil); code != 200 || len(dated["items"].([]any)) != 1 {
		t.Fatalf("date filter without calendar columns=%d %v", code, dated)
	}
	code, imported := call(t, mux, "POST", "/api/v1/media-sources/ai-album/import", token, map[string]any{"timelineId": timelineID, "personId": 7, "mediaIds": []string{"21"}})
	if code != 201 || len(imported["items"].([]any)) != 1 {
		t.Fatalf("import=%d %v", code, imported)
	}
	var mediaPath string
	mediaID := imported["items"].([]any)[0].(map[string]any)["id"].(string)
	if err = a.db.QueryRow("SELECT path FROM media_files WHERE id=?", mediaID).Scan(&mediaPath); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(mediaPath)
	if err != nil || string(got) != "jpeg-payload" {
		t.Fatalf("imported media=%q err=%v", got, err)
	}
	if err = sourceDBCheckReadOnly(photoDB); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(photoDB); err != nil {
		t.Fatal(err)
	}
	config["enabled"] = false
	if code, data := call(t, mux, "PUT", "/api/v1/admin/integrations/ai-album", token, config); code != 200 {
		t.Fatalf("disable with unavailable database=%d %v", code, data)
	}
	config["enabled"] = true
	if code, data := call(t, mux, "PUT", "/api/v1/admin/integrations/ai-album", token, config); code != 400 {
		t.Fatalf("enable with unavailable database=%d %v", code, data)
	}
}

func sourceDBCheckReadOnly(file string) error {
	db, err := openFnNASPhotoDB(file)
	if err != nil {
		return err
	}
	defer db.Close()
	_, err = db.Exec("CREATE TABLE should_not_exist(id INTEGER)")
	if err == nil {
		return fmt.Errorf("photo database adapter allowed a write")
	}
	return nil
}

func TestPublicShareOriginValidationAndAdminPersistence(t *testing.T) {
	t.Setenv("CLARA_PUBLIC_ORIGIN", "")
	if _, err := validatePublicOrigin("http://example.com"); err == nil {
		t.Fatal("public HTTP origin accepted")
	}
	if _, err := validatePublicOrigin("https://example.com/path"); err == nil {
		t.Fatal("path component accepted")
	}
	if got, err := validatePublicOrigin("http://127.0.0.1:18555/"); err != nil || got != "http://127.0.0.1:18555" {
		t.Fatalf("loopback origin=%q err=%v", got, err)
	}
	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	token := login["token"].(string)
	if code, _ := call(t, mux, "PUT", "/api/v1/admin/settings/public-origin", token, map[string]string{"publicOrigin": "https://family.example.com"}); code != 200 {
		t.Fatalf("save origin=%d", code)
	}
	if got := a.publicOrigin(); got != "https://family.example.com" {
		t.Fatalf("effective origin=%q", got)
	}
	if code, _ := call(t, mux, "GET", "/api/v1/admin/settings/public-origin", token, nil); code != 200 {
		t.Fatalf("read origin=%d", code)
	}
}

func TestWebDAVProbeUsesReadOnlyRequestAndBasicAuth(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "PROPFIND" {
			t.Errorf("method=%s", r.Method)
		}
		if r.Header.Get("Depth") != "0" {
			t.Errorf("Depth=%q", r.Header.Get("Depth"))
		}
		username, password, ok := r.BasicAuth()
		if !ok || username != "clara" || password != "secret" {
			t.Errorf("BasicAuth=%q %q %v", username, password, ok)
		}
		w.WriteHeader(207)
	}))
	defer server.Close()
	in := webDAVInput{BaseURL: server.URL, RootPath: "/photos", Username: "clara", Password: "secret"}
	if err := probeWebDAV(context.Background(), in); err != nil {
		t.Fatalf("read-only probe failed: %v", err)
	}
}

func TestWebDAVBrowseAndImportIntoTimeline(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "PROPFIND" {
			if r.Header.Get("Depth") != "1" {
				t.Errorf("Depth=%q", r.Header.Get("Depth"))
			}
			w.WriteHeader(207)
			_, _ = w.Write([]byte(`<?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>/photos/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response><d:response><d:href>/photos/first.jpg</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>7</d:getcontentlength></d:prop></d:propstat></d:response></d:multistatus>`))
			return
		}
		if r.Method == http.MethodGet && r.URL.Path == "/photos/first.jpg" {
			_, _ = w.Write([]byte("picture"))
			return
		}
		http.NotFound(w, r)
	}))
	defer server.Close()
	t.Setenv("CLARA_DATA", t.TempDir())
	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	token := login["token"].(string)
	_, timeline := call(t, mux, "POST", "/api/v1/timelines", token, map[string]string{"Name": "家庭", "StartDate": "2020-01-01"})
	password, _ := a.seal("secret")
	sourceID := id("dav")
	_, err := a.db.Exec("INSERT INTO webdav_sources VALUES(?,?,?,?,?,?,?,?,?,?)", sourceID, "NAS", server.URL, "/photos", "clara", password, 1, 0, 6, now())
	if err != nil {
		t.Fatal(err)
	}
	code, browse := call(t, mux, "GET", "/api/v1/media-sources/webdav/"+sourceID+"/browse", token, nil)
	items, ok := browse["items"].([]any)
	if code != 200 || !ok || len(items) != 1 {
		t.Fatalf("browse=%d %v", code, browse)
	}
	code, result := call(t, mux, "POST", "/api/v1/media-sources/webdav/"+sourceID+"/import", token, map[string]any{"timelineId": timeline["id"], "paths": []string{"first.jpg"}})
	imports, ok := result["items"].([]any)
	if code != 201 || !ok || len(imports) != 1 {
		t.Fatalf("import=%d %v", code, result)
	}
	var name string
	var size int64
	if err := a.db.QueryRow("SELECT name,size FROM media_files WHERE id=?", imports[0].(map[string]any)["id"]).Scan(&name, &size); err != nil || name != "first.jpg" || size != 7 {
		t.Fatalf("media row name=%s size=%d err=%v", name, size, err)
	}
	if code, _ = call(t, mux, "POST", "/api/v1/media-sources/webdav/"+sourceID+"/import", token, map[string]any{"timelineId": timeline["id"], "paths": []string{"../../etc/passwd"}}); code != 400 {
		t.Fatalf("traversal import=%d", code)
	}
}

func TestAICopyUsesConfiguredOpenAICompatibleProvider(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/chat/completions" {
			t.Errorf("path=%s", r.URL.Path)
		}
		if r.Header.Get("Authorization") != "Bearer test-secret" {
			t.Errorf("authorization leaked or missing")
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"那天，我们一起看见了第一场雪。"}}]}`))
	}))
	defer server.Close()
	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	token := login["token"].(string)
	secret, _ := a.seal("test-secret")
	config, _ := json.Marshal(map[string]string{"provider": "openai", "endpoint": server.URL + "/v1", "model": "test-model"})
	_, err := a.db.Exec("INSERT INTO integration_configs(kind,enabled,config_json,secret_cipher,updated_at) VALUES('ai-copy',1,?,?,?)", string(config), secret, now())
	if err != nil {
		t.Fatal(err)
	}
	code, result := call(t, mux, "POST", "/api/v1/ai/copy", token, map[string]string{"context": "第一次下雪", "tone": "温暖"})
	if code != 200 || result["text"] != "那天，我们一起看见了第一场雪。" {
		t.Fatalf("AI copy=%d %v", code, result)
	}
	if code, _ = call(t, mux, "POST", "/api/v1/ai/copy", "", map[string]string{"context": "x"}); code != 401 {
		t.Fatalf("unauthenticated AI copy=%d", code)
	}
}

func TestFeishuWebhookEncryptsUrlAndSubscribesSelectedEvents(t *testing.T) {
	messages := make(chan map[string]any, 4)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		messages <- payload
		if r.URL.Path == "/rejected" {
			fmt.Fprint(w, `{"code":19024,"msg":"Key Words Not Found"}`)
			return
		}
		fmt.Fprint(w, `{"code":0,"msg":"success"}`)
	}))
	defer server.Close()
	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	token := login["token"].(string)
	input := map[string]any{"enabled": true, "url": server.URL, "events": []string{"new_capsule", "like"}}
	if code, _ := call(t, mux, "PUT", "/api/v1/admin/integrations/feishu-webhook", token, input); code != 200 {
		t.Fatalf("save Feishu=%d", code)
	}
	var encrypted string
	if err := a.db.QueryRow("SELECT secret_cipher FROM integration_configs WHERE kind='feishu-webhook'").Scan(&encrypted); err != nil || encrypted == server.URL {
		t.Fatalf("webhook url not encrypted: %q %v", encrypted, err)
	}
	code, settings := call(t, mux, "GET", "/api/v1/admin/integrations", token, nil)
	feishu := settings["feishuWebhook"].(map[string]any)
	if code != 200 || feishu["secretSet"] != true || feishu["configured"] != true {
		t.Fatalf("Feishu state=%d %v", code, feishu)
	}
	const route = "/api/v1/admin/integrations/feishu-webhook"
	if code, _ := call(t, mux, "GET", route, "", nil); code != 401 {
		t.Fatalf("unauthenticated webhook read=%d", code)
	}
	if code, _ := call(t, mux, "POST", route+"/test", "", map[string]string{"url": server.URL}); code != 401 {
		t.Fatalf("unauthenticated webhook test=%d", code)
	}
	draftURL := server.URL + "/draft"
	if code, _ := call(t, mux, "POST", route+"/test", token, map[string]string{"url": draftURL}); code != 200 {
		t.Fatalf("webhook draft test=%d", code)
	}
	select {
	case payload := <-messages:
		content := payload["content"].(map[string]any)
		if content["text"] != "清来 Clara · 飞书通知测试" {
			t.Fatalf("test message=%v", payload)
		}
	default:
		t.Fatal("missing test delivery")
	}
	if code, result := call(t, mux, "POST", route+"/test", token, map[string]string{"url": server.URL + "/rejected"}); code != 502 || !strings.Contains(fmt.Sprint(result["error"]), "19024") {
		t.Fatalf("rejected webhook test=%d, %v", code, result)
	}
	<-messages
	if code, result := call(t, mux, "GET", route, token, nil); code != 200 || result["url"] != server.URL {
		t.Fatalf("test changed saved webhook: %d", code)
	}
	a.notifyFeishu("comment", "ignored event")
	a.processNextBackgroundTask()
	select {
	case <-messages:
		t.Fatal("unsubscribed event was delivered")
	case <-time.After(50 * time.Millisecond):
	}
	a.notifyFeishu("like", "点赞测试")
	a.processNextBackgroundTask()
	select {
	case payload := <-messages:
		content := payload["content"].(map[string]any)
		if payload["msg_type"] != "text" || !strings.Contains(content["text"].(string), "点赞测试") {
			t.Fatalf("payload=%v", payload)
		}
	case <-time.After(time.Second):
		t.Fatal("subscribed event was not delivered")
	}
	if code, _ := call(t, mux, "PUT", "/api/v1/admin/integrations/feishu-webhook", token, map[string]any{"enabled": true, "events": []string{}}); code != 400 {
		t.Fatalf("enabled without webhook/events=%d", code)
	}
}

func TestWebDAVPreviewOnlyServesCachedAuthorizedSourceFile(t *testing.T) {
	t.Setenv("CLARA_DATA", t.TempDir())
	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	token := login["token"].(string)
	sourceID := id("dav")
	password, _ := a.seal("secret")
	_, err := a.db.Exec("INSERT INTO webdav_sources VALUES(?,?,?,?,?,?,?,?,?,?)", sourceID, "NAS", "https://nas.example", "/photos", "clara", password, 1, 1, 6, now())
	if err != nil {
		t.Fatal(err)
	}
	preview := t.TempDir() + "/preview.jpg"
	if err = os.WriteFile(preview, []byte("jpeg-preview"), 0600); err != nil {
		t.Fatal(err)
	}
	_, err = a.db.Exec("INSERT INTO webdav_previews(source_id,remote_path,preview_path,updated_at) VALUES(?,?,?,?)", sourceID, "album/photo.jpg", preview, now())
	if err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest("GET", "/api/v1/media-sources/webdav-preview/"+sourceID+"?path=album%2Fphoto.jpg", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, req)
	if w.Code != 200 || w.Body.String() != "jpeg-preview" || w.Header().Get("Content-Type") != "image/jpeg" {
		t.Fatalf("preview status=%d body=%q headers=%v", w.Code, w.Body.String(), w.Header())
	}
	if code, _ := call(t, mux, "GET", "/api/v1/media-sources/webdav-preview/unknown?path=album%2Fphoto.jpg", token, nil); code != 404 {
		t.Fatalf("unknown preview=%d", code)
	}
}

func TestWebDAVScheduledPreviewCreatesImageThumbnail(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("ffmpeg is installed in the server image, not this test runner")
	}
	var pngBytes bytes.Buffer
	img := image.NewRGBA(image.Rect(0, 0, 24, 24))
	for y := 0; y < 24; y++ {
		for x := 0; x < 24; x++ {
			img.Set(x, y, color.RGBA{R: 220, G: 80, B: 60, A: 255})
		}
	}
	if err := png.Encode(&pngBytes, img); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "PROPFIND" {
			w.WriteHeader(207)
			_, _ = w.Write([]byte(`<?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>/photos/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response><d:response><d:href>/photos/photo.png</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>100</d:getcontentlength></d:prop></d:propstat></d:response></d:multistatus>`))
			return
		}
		_, _ = w.Write(pngBytes.Bytes())
	}))
	defer server.Close()
	t.Setenv("CLARA_DATA", t.TempDir())
	a, _ := testApp(t)
	secret, _ := a.seal("secret")
	sourceID := id("dav")
	_, err := a.db.Exec("INSERT INTO webdav_sources VALUES(?,?,?,?,?,?,?,?,?,?)", sourceID, "NAS", server.URL, "/photos", "clara", secret, 1, 1, 6, now())
	if err != nil {
		t.Fatal(err)
	}
	if err := a.scanWebDAVSource(context.Background(), sourceID); err != nil {
		t.Fatal(err)
	}
	var preview string
	if err := a.db.QueryRow("SELECT preview_path FROM webdav_previews WHERE source_id=? AND remote_path='photo.png'", sourceID).Scan(&preview); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(preview)
	if err != nil || info.Size() == 0 {
		t.Fatalf("thumbnail=%q stat=%v err=%v", preview, info, err)
	}
}
func call(t *testing.T, mux http.Handler, method, path, token string, in any) (int, map[string]any) {
	t.Helper()
	b, _ := json.Marshal(in)
	r := httptest.NewRequest(method, path, bytes.NewReader(b))
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, r)
	var out map[string]any
	_ = json.Unmarshal(w.Body.Bytes(), &out)
	return w.Code, out
}
func TestCoreTimelineCapsuleNotificationsAndShare(t *testing.T) {
	a, mux := testApp(t)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"}); code != 201 {
		t.Fatalf("setup=%d", code)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	owner := login["token"].(string)
	_, tl := call(t, mux, "POST", "/api/v1/timelines", owner, map[string]string{"Name": "家庭", "StartDate": "2020-01-01"})
	tid := tl["id"].(string)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/register", "", map[string]string{"Login": "member", "Password": "secret12", "Name": "Member"}); code != 400 {
		t.Fatalf("registration without invite=%d", code)
	}
	_, inv := call(t, mux, "POST", "/api/v1/invitations", owner, map[string]string{"timelineId": tid})
	if code, _ := call(t, mux, "POST", "/api/v1/auth/register", "", map[string]string{"Login": "member", "Password": "secret12", "Name": "Member", "InviteToken": inv["token"].(string)}); code != 201 {
		t.Fatalf("registration with invite=%d", code)
	}
	_, ml := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "member", "Password": "secret12", "Client": "app"})
	member := ml["token"].(string)
	var membershipCount int
	if err := a.db.QueryRow("SELECT count(*) FROM members WHERE user_id=(SELECT id FROM users WHERE login='member') AND timeline_id=?", tid).Scan(&membershipCount); err != nil || membershipCount != 1 {
		t.Fatalf("invited member membership count=%d error=%v", membershipCount, err)
	}
	// The invited member is now part of the owner's timeline and can interact with its capsules.
	if code, _ := call(t, mux, "POST", "/api/v1/capsules", owner, map[string]any{"timelineId": tid, "title": "相册日", "body": "大家一起", "eventDate": "2024-01-01", "milestone": true}); code != 201 {
		t.Fatalf("capsule=%d", code)
	}
	if code, _ := call(t, mux, "GET", "/api/v1/notifications", member, nil); code != 200 {
		t.Fatalf("member notifications=%d", code)
	}
	var cid string
	if err := a.db.QueryRow("SELECT id FROM capsules WHERE timeline_id=?", tid).Scan(&cid); err != nil {
		t.Fatal(err)
	}
	if code, _ := call(t, mux, "POST", "/api/v1/capsules/"+cid+"/like", member, nil); code != 200 {
		t.Fatalf("like=%d", code)
	}
	if code, _ := call(t, mux, "POST", "/api/v1/capsules/"+cid+"/like", member, nil); code != 200 {
		t.Fatalf("repeat like=%d", code)
	}
	if code, _ := call(t, mux, "POST", "/api/v1/capsules/"+cid+"/comments", member, map[string]string{"body": "记下来了"}); code != 201 {
		t.Fatalf("comment=%d", code)
	}
	var likeNotes int
	_ = a.db.QueryRow("SELECT count(*) FROM notifications WHERE user_id=(SELECT id FROM users WHERE login='owner') AND kind='like'").Scan(&likeNotes)
	if likeNotes != 1 {
		t.Fatalf("duplicate like notifications=%d", likeNotes)
	}
	// Share requires a source capsule ID and exposes only that selected item.
	if code, _ := call(t, mux, "POST", "/api/v1/shares", owner, map[string]any{"timelineId": tid, "capsuleIds": []string{cid}, "create": true}); code != 201 {
		t.Fatalf("share=%d", code)
	}
	var token string
	_ = a.db.QueryRow("SELECT token FROM shares WHERE timeline_id=?", tid).Scan(&token)
	if code, public := call(t, mux, "GET", "/s/"+token, "", nil); code != 200 || public["timeline"] != "家庭" {
		t.Fatalf("public=%d", code)
	}
	if code, _ := call(t, mux, "PATCH", "/api/v1/timelines/"+tid, owner, map[string]any{"archived": true}); code != 200 {
		t.Fatalf("patch=%d", code)
	}
	if code, _ := call(t, mux, "GET", "/s/"+token, "", nil); code != 404 {
		t.Fatalf("archived timeline share status=%d, want 404", code)
	}
	if code, _ := call(t, mux, "DELETE", "/api/v1/timelines/"+tid, member, nil); code != 403 {
		t.Fatalf("member delete=%d", code)
	}
	if code, _ := call(t, mux, "DELETE", "/api/v1/timelines/"+tid, owner, nil); code != 400 {
		t.Fatalf("missing confirmation status=%d", code)
	}
	if code, _ := call(t, mux, "DELETE", "/api/v1/timelines/"+tid, owner, map[string]string{"confirmName": "wrong"}); code != 409 {
		t.Fatalf("incorrect confirmation status=%d", code)
	}
	var archived, retainedCapsules, retainedMembers, retainedComments int
	if err := a.db.QueryRow("SELECT archived FROM timelines WHERE id=?", tid).Scan(&archived); err != nil || archived != 1 {
		t.Fatalf("timeline archived=%d error=%v", archived, err)
	}
	for _, check := range []struct {
		query string
		arg   string
		count *int
	}{
		{"SELECT count(*) FROM capsules WHERE timeline_id=?", tid, &retainedCapsules},
		{"SELECT count(*) FROM members WHERE timeline_id=?", tid, &retainedMembers},
		{"SELECT count(*) FROM comments WHERE capsule_id=?", cid, &retainedComments},
	} {
		if err := a.db.QueryRow(check.query, check.arg).Scan(check.count); err != nil {
			t.Fatal(err)
		}
	}
	var remainingShares, remainingShareItems int
	_ = a.db.QueryRow("SELECT count(*) FROM shares WHERE timeline_id=?", tid).Scan(&remainingShares)
	_ = a.db.QueryRow("SELECT count(*) FROM share_items WHERE capsule_id=?", cid).Scan(&remainingShareItems)
	if retainedCapsules != 1 || retainedMembers != 2 || retainedComments != 1 || remainingShares != 0 || remainingShareItems != 0 {
		t.Fatalf("archive data: capsules=%d members=%d comments=%d shares=%d items=%d", retainedCapsules, retainedMembers, retainedComments, remainingShares, remainingShareItems)
	}
	if code, _ := call(t, mux, "POST", "/api/v1/timelines/"+tid+"/restore", owner, nil); code != 200 {
		t.Fatalf("restore=%d", code)
	}
	if code, list := call(t, mux, "GET", "/api/v1/timelines", owner, nil); code != 200 {
		t.Fatalf("restored timeline list status=%d list=%#v", code, list)
	}
	var activeCount int
	if err := a.db.QueryRow("SELECT count(*) FROM timelines WHERE id=? AND archived=0", tid).Scan(&activeCount); err != nil || activeCount != 1 {
		t.Fatalf("restored active timeline count=%d error=%v", activeCount, err)
	}
	if code, _ := call(t, mux, "GET", "/s/"+token, "", nil); code != 404 {
		t.Fatalf("old share revived after restore: status=%d", code)
	}
	if code, result := call(t, mux, "DELETE", "/api/v1/timelines/"+tid, owner, map[string]string{"confirmName": "家庭"}); code != 200 || result["status"] != "deleted" {
		t.Fatalf("confirmed delete status=%d result=%#v", code, result)
	}
	for _, check := range []struct{ query, key string }{
		{"SELECT count(*) FROM timelines WHERE id=?", tid},
		{"SELECT count(*) FROM members WHERE timeline_id=?", tid},
		{"SELECT count(*) FROM capsules WHERE timeline_id=?", tid},
		{"SELECT count(*) FROM comments WHERE capsule_id=?", cid},
	} {
		var count int
		if err := a.db.QueryRow(check.query, check.key).Scan(&count); err != nil || count != 0 {
			t.Fatalf("deleted timeline data remains: query=%s count=%d err=%v", check.query, count, err)
		}
	}
	_ = member
}
