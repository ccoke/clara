package main

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/draw"
	_ "image/gif"
	"image/jpeg"
	_ "image/png"
	"io"
	"log"
	"mime"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"golang.org/x/crypto/bcrypt"
	"modernc.org/sqlite"
)

type app struct {
	db              *sql.DB
	key             []byte
	loginMu         sync.Mutex
	loginProxies    []netip.Prefix
	hlsMu           sync.Mutex
	hlsRunning      map[string]bool
	hlsSourceMu     sync.Mutex
	hlsSourceHashes map[string]*hlsSourceHash
	davHLSWake      chan struct{}
	davBatchMu      sync.Mutex
	davBatchCancels map[string]*davBatchControl
	posterMu        sync.Mutex
	posterActive    map[string]struct{}
	posterSweepAt   time.Time
	thumbnailMu     sync.Mutex
	thumbnailActive map[string]struct{}
	uploadMu        sync.Mutex
	stickerMu       sync.Mutex
	backupMu        sync.Mutex
	captchaMu       sync.Mutex
	captchas        map[string]captchaChallenge
	captchaTokens   map[string]captchaToken
	captchaRates    map[string]captchaRate
	captchaRequired bool
}
type user struct {
	ID            string `json:"id"`
	Login         string `json:"login"`
	Name          string `json:"name"`
	Role          string `json:"role"`
	AvatarVersion string `json:"avatarVersion,omitempty"`
}
type timeline struct {
	ID        string  `json:"id"`
	Name      string  `json:"name"`
	Role      string  `json:"role"`
	StartDate *string `json:"startDate,omitempty"`
	Archived  bool    `json:"archived"`
	CreatedAt int64   `json:"createdAt"`
}
type capsule struct {
	Location   *capsuleLocation `json:"location"`
	ID         string           `json:"id"`
	TimelineID string           `json:"timelineId"`
	AuthorID   string           `json:"authorId"`
	Title      string           `json:"title"`
	Body       string           `json:"body"`
	EventDate  string           `json:"eventDate"`
	Milestone  bool             `json:"milestone"`
	Visibility string           `json:"visibility"`
	CreatedAt  int64            `json:"createdAt"`
	Likes      int              `json:"likes"`
	Comments   int              `json:"comments"`
	LikedByMe  bool             `json:"likedByMe"`
	MediaIDs   []string         `json:"mediaIds"`
	Version    int64            `json:"version"`
	Deleted    bool             `json:"deleted,omitempty"`
}

func main() {
	dataDir := dataDirectory()
	if len(os.Args) > 1 && os.Args[1] == "security" {
		if err := runLoginSecurityCommand(dataDir, os.Args[2:]); err != nil {
			log.Fatal(err)
		}
		return
	}
	proxies, err := loginTrustedProxies(os.Getenv("CLARA_TRUSTED_PROXIES"))
	if err != nil {
		log.Fatal(err)
	}
	_ = os.MkdirAll(dataDir, 0755)
	key, err := loadIntegrationKey(dataDir)
	if err != nil {
		log.Fatal(err)
	}
	db, err := sql.Open("sqlite", "file:"+dataDir+"/clara.db?_pragma=journal_mode(WAL)&_pragma=foreign_keys(ON)&_pragma=busy_timeout(5000)")
	if err != nil {
		log.Fatal(err)
	}
	a := &app{db: db, key: key, davHLSWake: make(chan struct{}, 1), loginProxies: proxies}
	if err := a.migrate(); err != nil {
		log.Fatal(err)
	}
	if err := a.recoverDAVBatches(); err != nil {
		log.Fatal(err)
	}

	var userCount int
	if err := db.QueryRow("SELECT count(*) FROM users").Scan(&userCount); err != nil {
		log.Fatal(err)
	}
	a.captchaRequired = true
	a.captchas = make(map[string]captchaChallenge)
	a.captchaTokens = make(map[string]captchaToken)
	if err := a.recoverHLSJobs(); err != nil {
		log.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", a.health)
	mux.HandleFunc("/api/v1/instance", a.instance)
	mux.HandleFunc("/api/v1/auth/setup", a.setup)
	mux.HandleFunc("/api/v1/auth/login", a.login)
	mux.HandleFunc("/api/v1/auth/captcha", a.captcha)
	mux.HandleFunc("/api/v1/auth/captcha/verify", a.verifyCaptcha)
	mux.HandleFunc("/api/v1/auth/logout", a.logout)
	mux.HandleFunc("/api/v1/auth/register", a.register)
	mux.HandleFunc("/api/v1/auth/me", a.me)
	mux.HandleFunc("/api/v1/auth/profile", a.profile)
	mux.HandleFunc("/api/v1/auth/profile/avatar", a.profileAvatar)
	mux.HandleFunc("/api/v1/auth/profile/password", a.profilePassword)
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
	mux.HandleFunc("/api/v1/media/upload", a.mediaUpload)
	mux.HandleFunc("/api/v1/media/uploads", a.mediaUploadSessionCreate)
	mux.HandleFunc("/api/v1/media/uploads/", a.mediaUploadSessions)
	mux.HandleFunc("/api/v1/media-sources/webdav", a.webDAVBrowse)
	mux.HandleFunc("/api/v1/media-sources/webdav-preview/", a.webDAVPreview)
	mux.HandleFunc(webDAVOriginalRoute, a.webDAVOriginal)
	mux.HandleFunc(webDAVVideoPreviewRoute, a.webDAVVideoPreview)
	mux.HandleFunc(webDAVHLSRoute, a.webDAVHLS)
	mux.HandleFunc(webDAVHLSAdminRoute, a.webDAVHLSAdmin)
	mux.HandleFunc("/api/v1/media-sources/ai-album/", a.aiAlbum)
	mux.HandleFunc("/api/v1/media-sources/webdav/", a.webDAVBrowse)
	mux.HandleFunc("/api/v1/media/", a.mediaRead)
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
	mux.HandleFunc("/api/v1/admin/settings/", a.adminSettings)
	mux.HandleFunc("/api/v1/ai/copy", a.generateAICopy)
	mux.HandleFunc("/api/v1/ai/copy/tasks", a.aiCopyTasks)
	mux.HandleFunc("/api/v1/ai/copy/tasks/", a.aiCopyTaskStatus)
	mux.HandleFunc("/s/", a.publicShare)
	// 兼容旧版 Clara 客户端的 tc 路径，统一返回 {code,msg,data} 包装。
	mux.HandleFunc("/tc/person", a.legacyPerson)
	mux.HandleFunc("/tc/capsule/page", a.legacyCapsules)
	mux.Handle("/", http.FileServer(http.Dir("/app/web")))
	addr := os.Getenv("CLARA_ADDR")
	if addr == "" {
		addr = ":8080"
	}
	log.Printf("Clara listening on %s", addr)
	go a.webDAVPreviewWorker()
	go a.runDAVHLSWorker()
	go a.webDAVSearchWorker()
	go a.backgroundTaskWorker()
	go a.runLoginSecurityCleanup()
	log.Fatal(http.ListenAndServe(addr, cors(a.guardOfflineIdentity(mux))))
}
func (a *app) legacyPerson(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]any{"code": 401, "msg": "未登录"})
		return
	}
	jsonOut(w, 200, map[string]any{"code": 0, "msg": "ok", "data": []any{map[string]any{"id": u.ID, "name": u.Name}}})
}
func (a *app) legacyCapsules(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]any{"code": 401, "msg": "未登录"})
		return
	}
	rows, e := a.db.Query(`SELECT c.id,c.timeline_id,c.author_id,c.title,c.body,c.event_date,c.milestone,c.visibility,c.created_at,(SELECT count(*) FROM reactions x WHERE x.capsule_id=c.id AND x.kind='like'),(SELECT count(*) FROM comments x WHERE x.capsule_id=c.id),coalesce((SELECT l.location_json FROM capsule_locations l WHERE l.capsule_id=c.id),''),EXISTS(SELECT 1 FROM reactions mine WHERE mine.capsule_id=c.id AND mine.user_id=? AND mine.kind='like') FROM capsules c JOIN members m ON m.timeline_id=c.timeline_id JOIN capsule_sync_state s ON s.capsule_id=c.id WHERE m.user_id=? AND s.deleted_at IS NULL AND (c.visibility<>'private' OR c.author_id=?) ORDER BY c.event_date DESC,c.created_at DESC`, u.ID, u.ID, u.ID)
	if e != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer rows.Close()
	out := []capsule{}
	for rows.Next() {
		var c capsule
		var mi int
		var locationRaw string
		_ = rows.Scan(&c.ID, &c.TimelineID, &c.AuthorID, &c.Title, &c.Body, &c.EventDate, &mi, &c.Visibility, &c.CreatedAt, &c.Likes, &c.Comments, &locationRaw, &c.LikedByMe)
		c.Milestone = mi > 0
		c.Location = decodeCapsuleLocation(locationRaw)
		out = append(out, c)
	}
	jsonOut(w, 200, map[string]any{"code": 0, "msg": "ok", "data": map[string]any{"records": out, "total": len(out)}})
}

func (a *app) migrate() error {
	if _, err := a.db.Exec(`CREATE TABLE IF NOT EXISTS schema_migrations(version INTEGER PRIMARY KEY,name TEXT NOT NULL,checksum TEXT NOT NULL,applied_at INTEGER NOT NULL)`); err != nil {
		return err
	}
	migrations := []struct {
		version int
		name    string
		sql     string
	}{
		{1, "core", `CREATE TABLE IF NOT EXISTS instance(id INTEGER PRIMARY KEY CHECK(id=1), name TEXT NOT NULL, initialized INTEGER NOT NULL DEFAULT 0); INSERT OR IGNORE INTO instance(id,name) VALUES(1,'清来 clara'); CREATE TABLE IF NOT EXISTS users(id TEXT PRIMARY KEY,login TEXT UNIQUE NOT NULL,name TEXT NOT NULL,password TEXT NOT NULL,role TEXT NOT NULL,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS sessions(token TEXT PRIMARY KEY,user_id TEXT NOT NULL,expires_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS timelines(id TEXT PRIMARY KEY,name TEXT NOT NULL,start_date TEXT,archived INTEGER NOT NULL DEFAULT 0,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS members(timeline_id TEXT NOT NULL,user_id TEXT NOT NULL,role TEXT NOT NULL,PRIMARY KEY(timeline_id,user_id)); CREATE TABLE IF NOT EXISTS invitations(token TEXT PRIMARY KEY,timeline_id TEXT NOT NULL,role TEXT NOT NULL,expires_at INTEGER NOT NULL,used_at INTEGER); CREATE TABLE IF NOT EXISTS capsules(id TEXT PRIMARY KEY,timeline_id TEXT NOT NULL,author_id TEXT NOT NULL,title TEXT NOT NULL,body TEXT NOT NULL,event_date TEXT NOT NULL,milestone INTEGER NOT NULL DEFAULT 0,visibility TEXT NOT NULL DEFAULT 'timeline',created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS reactions(capsule_id TEXT NOT NULL,user_id TEXT NOT NULL,kind TEXT NOT NULL,created_at INTEGER NOT NULL,PRIMARY KEY(capsule_id,user_id,kind)); CREATE TABLE IF NOT EXISTS comments(id TEXT PRIMARY KEY,capsule_id TEXT NOT NULL,user_id TEXT NOT NULL,body TEXT NOT NULL,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS notifications(id TEXT PRIMARY KEY,user_id TEXT NOT NULL,kind TEXT NOT NULL,body TEXT NOT NULL,read_at INTEGER,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS shares(id TEXT PRIMARY KEY,timeline_id TEXT NOT NULL,token TEXT UNIQUE NOT NULL,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS share_items(share_id TEXT NOT NULL,capsule_id TEXT NOT NULL,PRIMARY KEY(share_id,capsule_id)); CREATE TABLE IF NOT EXISTS media_files(id TEXT PRIMARY KEY,owner_id TEXT NOT NULL,name TEXT NOT NULL,path TEXT NOT NULL,size INTEGER NOT NULL,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS capsule_media(capsule_id TEXT NOT NULL,media_id TEXT NOT NULL,position INTEGER NOT NULL,PRIMARY KEY(capsule_id,media_id));`},
		{2, "ai_album_people", `CREATE TABLE IF NOT EXISTS timeline_ai_people(timeline_id TEXT NOT NULL,person_id INTEGER NOT NULL,PRIMARY KEY(timeline_id,person_id));`},
		{3, "integrations_and_previews", `CREATE TABLE IF NOT EXISTS webdav_sources(id TEXT PRIMARY KEY,name TEXT NOT NULL,base_url TEXT NOT NULL,root_path TEXT NOT NULL,username TEXT NOT NULL,password_cipher TEXT NOT NULL,enabled INTEGER NOT NULL DEFAULT 1,preview_enabled INTEGER NOT NULL DEFAULT 0,scan_hours INTEGER NOT NULL DEFAULT 6,updated_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS integration_configs(kind TEXT PRIMARY KEY,enabled INTEGER NOT NULL DEFAULT 0,config_json TEXT NOT NULL,secret_cipher TEXT NOT NULL DEFAULT '',updated_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY,value TEXT NOT NULL,updated_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS webdav_preview_state(source_id TEXT PRIMARY KEY,last_scan INTEGER NOT NULL,status TEXT NOT NULL DEFAULT '',message TEXT NOT NULL DEFAULT ''); CREATE TABLE IF NOT EXISTS webdav_previews(source_id TEXT NOT NULL,remote_path TEXT NOT NULL,remote_size INTEGER NOT NULL DEFAULT 0,remote_modified TEXT NOT NULL DEFAULT '',preview_path TEXT NOT NULL,updated_at INTEGER NOT NULL,PRIMARY KEY(source_id,remote_path));`},
		{4, "offline_sync", `CREATE TABLE IF NOT EXISTS capsule_sync_state(capsule_id TEXT PRIMARY KEY,version INTEGER NOT NULL DEFAULT 1,deleted_at INTEGER); INSERT OR IGNORE INTO capsule_sync_state(capsule_id,version) SELECT id,1 FROM capsules; CREATE TABLE IF NOT EXISTS sync_operations(operation_id TEXT PRIMARY KEY,actor_id TEXT NOT NULL,result_json TEXT NOT NULL,applied_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS sync_changes(cursor INTEGER PRIMARY KEY AUTOINCREMENT,timeline_id TEXT NOT NULL,capsule_id TEXT NOT NULL,version INTEGER NOT NULL,kind TEXT NOT NULL,payload_json TEXT NOT NULL,created_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS sync_changes_timeline_cursor ON sync_changes(timeline_id,cursor);`},
		{5, "idempotent_media_uploads", `CREATE TABLE IF NOT EXISTS media_upload_keys(upload_id TEXT NOT NULL,owner_id TEXT NOT NULL,media_id TEXT NOT NULL,created_at INTEGER NOT NULL,PRIMARY KEY(upload_id,owner_id),FOREIGN KEY(media_id) REFERENCES media_files(id));`},
		{6, "idempotent_media_upload_content_hash", `ALTER TABLE media_upload_keys ADD COLUMN content_sha256 TEXT NOT NULL DEFAULT '';`},
		{7, "video_hls_derivatives", `CREATE TABLE IF NOT EXISTS video_hls(media_id TEXT PRIMARY KEY,source_fingerprint TEXT NOT NULL,status TEXT NOT NULL,error_message TEXT NOT NULL DEFAULT '',output_path TEXT NOT NULL DEFAULT '',updated_at INTEGER NOT NULL);`},
		{8, "share_expiration", `ALTER TABLE shares ADD COLUMN expires_at INTEGER;`},
		{9, "resumable_media_uploads", `CREATE TABLE IF NOT EXISTS media_upload_sessions(upload_id TEXT NOT NULL,owner_id TEXT NOT NULL,name TEXT NOT NULL,path TEXT NOT NULL,total_size INTEGER NOT NULL,uploaded_size INTEGER NOT NULL DEFAULT 0,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL,PRIMARY KEY(upload_id,owner_id));`},
		{10, "instance_sync_identity", `ALTER TABLE instance ADD COLUMN instance_uuid TEXT NOT NULL DEFAULT ''; ALTER TABLE instance ADD COLUMN history_generation INTEGER NOT NULL DEFAULT 1; ALTER TABLE instance ADD COLUMN permission_revision INTEGER NOT NULL DEFAULT 1; UPDATE instance SET instance_uuid='ins_'||lower(hex(randomblob(16))) WHERE instance_uuid='';`},
		{11, "admin_system_backups_and_tasks", `CREATE TABLE IF NOT EXISTS admin_backups(id TEXT PRIMARY KEY,path TEXT NOT NULL,size INTEGER NOT NULL,sha256 TEXT NOT NULL,created_at INTEGER NOT NULL,status TEXT NOT NULL DEFAULT 'ready'); CREATE TABLE IF NOT EXISTS background_tasks(id TEXT PRIMARY KEY,kind TEXT NOT NULL,status TEXT NOT NULL,payload_json TEXT NOT NULL DEFAULT '{}',result_json TEXT NOT NULL DEFAULT '',error_message TEXT NOT NULL DEFAULT '',attempts INTEGER NOT NULL DEFAULT 0,max_attempts INTEGER NOT NULL DEFAULT 5,next_run_at INTEGER NOT NULL DEFAULT 0,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS background_tasks_pending ON background_tasks(status,next_run_at,created_at);`},
		{12, "comment_replies", `ALTER TABLE comments ADD COLUMN parent_id TEXT NOT NULL DEFAULT ''; CREATE INDEX IF NOT EXISTS comments_capsule_created ON comments(capsule_id,created_at);`},
		{13, "background_task_actors", `ALTER TABLE background_tasks ADD COLUMN actor_id TEXT NOT NULL DEFAULT '';`},
		{14, "notification_targets", `ALTER TABLE notifications ADD COLUMN entity_type TEXT NOT NULL DEFAULT ''; ALTER TABLE notifications ADD COLUMN entity_id TEXT NOT NULL DEFAULT '';`},
		{15, "share_visit_statistics", `ALTER TABLE shares ADD COLUMN stats_enabled INTEGER NOT NULL DEFAULT 1; CREATE TABLE IF NOT EXISTS share_visit_events(share_id TEXT NOT NULL,event_id TEXT NOT NULL,day TEXT NOT NULL,created_at INTEGER NOT NULL,PRIMARY KEY(share_id,event_id)); CREATE INDEX IF NOT EXISTS share_visits_by_day ON share_visit_events(share_id,day); INSERT OR IGNORE INTO settings(key,value,updated_at) VALUES('share_statistics_enabled','true',0);`},
		{16, "versioned_static_stickers", `CREATE TABLE IF NOT EXISTS sticker_packs(id TEXT PRIMARY KEY,name TEXT NOT NULL,enabled INTEGER NOT NULL DEFAULT 1,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS sticker_versions(sticker_id TEXT NOT NULL,version INTEGER NOT NULL,pack_id TEXT NOT NULL,name TEXT NOT NULL,alt_text TEXT NOT NULL,mime_type TEXT NOT NULL,path TEXT NOT NULL,sha256 TEXT NOT NULL,enabled INTEGER NOT NULL DEFAULT 1,created_at INTEGER NOT NULL,PRIMARY KEY(sticker_id,version)); ALTER TABLE comments ADD COLUMN sticker_id TEXT NOT NULL DEFAULT ''; ALTER TABLE comments ADD COLUMN sticker_version INTEGER NOT NULL DEFAULT 0; CREATE INDEX IF NOT EXISTS sticker_versions_pack ON sticker_versions(pack_id,enabled);`},
		{17, "scheduled_backup_copy_status", `ALTER TABLE admin_backups ADD COLUMN copy_status TEXT NOT NULL DEFAULT 'not_configured';`},
		{18, "capsule_locations", `CREATE TABLE IF NOT EXISTS capsule_locations(capsule_id TEXT PRIMARY KEY REFERENCES capsules(id) ON DELETE CASCADE,location_json TEXT NOT NULL);`},
		{19, "comment_mentions_and_media", `CREATE TABLE IF NOT EXISTS comment_media(comment_id TEXT NOT NULL REFERENCES comments(id) ON DELETE CASCADE,media_id TEXT NOT NULL REFERENCES media_files(id) ON DELETE CASCADE,position INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(comment_id,media_id)); CREATE INDEX IF NOT EXISTS comment_media_media ON comment_media(media_id); CREATE TABLE IF NOT EXISTS comment_mentions(comment_id TEXT NOT NULL REFERENCES comments(id) ON DELETE CASCADE,user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,PRIMARY KEY(comment_id,user_id)); CREATE INDEX IF NOT EXISTS comment_mentions_user ON comment_mentions(user_id);`},
		{20, "profile_avatars", `CREATE TABLE IF NOT EXISTS profile_avatars(user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE, version TEXT NOT NULL, mime TEXT NOT NULL, data BLOB NOT NULL);`},
		{21, "share_collections", shareCollectionsMigration},
		{22, "hls_rendition_versions", `ALTER TABLE video_hls ADD COLUMN rendition_version TEXT NOT NULL DEFAULT ''; UPDATE video_hls SET rendition_version=lower(hex(randomblob(16))) WHERE status='ready';`},
		{23, "webdav_search_index", webDAVSearchMigration},
		{24, "webdav_search_dates", webDAVSearchDatesMigration},
		{25, "webdav_hls", webDAVHLSMigration},
		{26, "webdav_hls_batches", webDAVHLSBatchMigration},
		{27, "share_guest_likes", shareGuestLikesMigration},
		{28, "share_unique_visitors", shareUniqueVisitorsMigration},
		{29, "notification_details", notificationDetailsMigration},
		{30, "capsule_purge_tombstones", `CREATE UNIQUE INDEX sync_purged_capsule ON sync_changes(capsule_id) WHERE kind='purged';`},
		{31, "share_media_selections", shareMediaSelectionsMigration},
		{32, "login_security", loginSecurityMigration},
		{33, "hls_source_hash_cache", hlsSourceHashCacheMigration},
		{34, "sticker_collections", stickerCollectionsMigration},
	}
	for _, migration := range migrations {
		checksum := fmt.Sprintf("%x", sha256.Sum256([]byte(migration.sql)))
		tx, err := a.db.Begin()
		if err != nil {
			return err
		}
		var storedName, storedChecksum string
		err = tx.QueryRow("SELECT name,checksum FROM schema_migrations WHERE version=?", migration.version).Scan(&storedName, &storedChecksum)
		if err == nil {
			_ = tx.Rollback()
			if storedName != migration.name || storedChecksum != checksum {
				return fmt.Errorf("migration %d checksum or name mismatch", migration.version)
			}
			continue
		}
		if !errors.Is(err, sql.ErrNoRows) {
			_ = tx.Rollback()
			return err
		}
		_, err = tx.Exec(migration.sql)
		if err == nil && migration.version == 24 {
			err = backfillDAVSearchDates(tx)
		}
		if err == nil {
			_, err = tx.Exec("INSERT INTO schema_migrations(version,name,checksum,applied_at) VALUES(?,?,?,?)", migration.version, migration.name, checksum, now())
		}
		if err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("apply migration %d (%s): %w", migration.version, migration.name, err)
		}
		if err = tx.Commit(); err != nil {
			return err
		}
	}
	return nil
}
func now() int64 { return time.Now().UnixMilli() }
func uniqueStrings(values []string) []string {
	seen := map[string]bool{}
	out := make([]string, 0, len(values))
	for _, value := range values {
		value = strings.TrimSpace(value)
		if value != "" && !seen[value] {
			seen[value] = true
			out = append(out, value)
		}
	}
	return out
}
func id(prefix string) string {
	return prefix + "_" + uuid.NewString()
}
func hash(s string) string {
	b, _ := bcrypt.GenerateFromPassword([]byte(s), bcrypt.DefaultCost)
	return string(b)
}
func jsonOut(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
func body(r *http.Request, v any) bool { return json.NewDecoder(r.Body).Decode(v) == nil }
func sessionToken(r *http.Request) string {
	t := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if t == "" {
		if c, e := r.Cookie("clara_session"); e == nil {
			t = c.Value
		}
	}
	return t
}

func (a *app) current(r *http.Request) (user, bool) {
	var u user
	err := a.db.QueryRow(`SELECT u.id,u.login,u.name,u.role FROM sessions s JOIN users u ON u.id=s.user_id WHERE s.token=? AND s.expires_at>?`, sessionToken(r), now()).Scan(&u.ID, &u.Login, &u.Name, &u.Role)
	return u, err == nil
}

func isSQLiteBusy(err error) bool {
	var sqliteErr *sqlite.Error
	if !errors.As(err, &sqliteErr) {
		return false
	}
	code := sqliteErr.Code() & 0xff
	return code == 5 || code == 6 // SQLITE_BUSY or SQLITE_LOCKED
}

func (a *app) health(w http.ResponseWriter, r *http.Request) {
	jsonOut(w, 200, map[string]any{"status": "ok", "service": "clara", "version": "1.26.13"})
}
func (a *app) instance(w http.ResponseWriter, r *http.Request) {
	var name string
	var instanceID string
	var historyGeneration, permissionRevision int64
	_ = a.db.QueryRow("SELECT name,instance_uuid,history_generation,permission_revision FROM instance WHERE id=1").Scan(&name, &instanceID, &historyGeneration, &permissionRevision)
	var n int
	_ = a.db.QueryRow("SELECT count(*) FROM users").Scan(&n)
	jsonOut(w, 200, map[string]any{"name": name, "instanceId": instanceID, "historyGeneration": historyGeneration, "permissionRevision": permissionRevision, "offlineIdentityGuard": true, "initialized": n > 0, "version": "1.26.13"})
}
func (a *app) setup(w http.ResponseWriter, r *http.Request) {
	var in struct{ Login, Password, Name string }
	if !body(r, &in) || !validSetupLogin(in.Login) || len(in.Password) < 8 {
		jsonOut(w, 400, map[string]string{"error": "用户名需为 3–64 位字母、数字、点、下划线或短横线，密码至少 8 位。"})
		return
	}
	tx, err := a.db.Begin()
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer tx.Rollback()
	claim, err := tx.Exec("UPDATE instance SET initialized=1 WHERE id=1 AND initialized=0")
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	claimed, _ := claim.RowsAffected()
	var n int
	_ = tx.QueryRow("SELECT count(*) FROM users").Scan(&n)
	if claimed != 1 || n > 0 {
		jsonOut(w, 409, map[string]string{"error": "实例已初始化"})
		return
	}
	uid := id("usr")
	if strings.TrimSpace(in.Name) == "" {
		in.Name = in.Login
	}
	_, err = tx.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", uid, in.Login, in.Name, hash(in.Password), "administrator", now())
	if err != nil {
		jsonOut(w, 409, map[string]string{"error": "账号已存在"})
		return
	}
	// 首次初始化直接给管理员一条可用时间线，确保 App 登录后有闭环入口。
	tid := id("tl")
	if _, err = tx.Exec("INSERT INTO timelines VALUES(?,?,?,?,?)", tid, "我的时间线", "", 0, now()); err == nil {
		_, err = tx.Exec("INSERT INTO members VALUES(?,?,?)", tid, uid, "owner")
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 201, map[string]string{"status": "initialized"})
}

func validSetupLogin(login string) bool {
	if len(login) < 3 || len(login) > 64 {
		return false
	}
	for _, char := range login {
		if !((char >= 'a' && char <= 'z') || (char >= 'A' && char <= 'Z') || (char >= '0' && char <= '9') || char == '_' || char == '.' || char == '-') {
			return false
		}
	}
	return true
}

func (a *app) me(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	a.addAvatarVersion(&u)
	jsonOut(w, 200, u)
}
func (a *app) logout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	token := strings.TrimSpace(strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer "))
	if token == "" {
		if cookie, err := r.Cookie("clara_session"); err == nil {
			token = cookie.Value
		}
	}
	if token != "" {
		_, _ = a.db.Exec("DELETE FROM sessions WHERE token=?", token)
	}
	http.SetCookie(w, &http.Cookie{Name: "clara_session", Value: "", Path: "/", HttpOnly: true, SameSite: http.SameSiteLaxMode, MaxAge: -1})
	http.SetCookie(w, &http.Cookie{Name: "clara_csrf", Value: "", Path: "/", SameSite: http.SameSiteStrictMode, MaxAge: -1})
	jsonOut(w, http.StatusOK, map[string]string{"status": "logged_out"})
}
func (a *app) register(w http.ResponseWriter, r *http.Request) {
	var in struct{ Login, Password, Name, InviteToken string }
	if !body(r, &in) || in.Login == "" || len(in.Password) < 6 || in.Name == "" || in.InviteToken == "" {
		jsonOut(w, 400, map[string]string{"error": "账号、名称、邀请口令和至少6位密码必填"})
		return
	}
	tx, err := a.db.Begin()
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer tx.Rollback()
	var tid, role string
	if err := tx.QueryRow("SELECT i.timeline_id,i.role FROM invitations i JOIN timelines t ON t.id=i.timeline_id WHERE i.token=? AND i.used_at IS NULL AND i.expires_at>? AND t.archived=0", in.InviteToken, now()).Scan(&tid, &role); err != nil {
		jsonOut(w, 400, map[string]string{"error": "邀请无效或已过期", "code": "invalid_invite"})
		return
	}
	claimed, err := tx.Exec("UPDATE invitations SET used_at=? WHERE token=? AND used_at IS NULL AND expires_at>?", now(), in.InviteToken, now())
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	if count, _ := claimed.RowsAffected(); count != 1 {
		jsonOut(w, 409, map[string]string{"error": "邀请已经使用或已过期", "code": "invalid_invite"})
		return
	}
	uid := id("usr")
	if _, err := tx.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", uid, in.Login, in.Name, hash(in.Password), "member", now()); err != nil {
		jsonOut(w, 409, map[string]string{"error": "账号已存在"})
		return
	}
	if _, err := tx.Exec("INSERT INTO members VALUES(?,?,?)", tid, uid, role); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	if err := tx.Commit(); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 201, map[string]any{"id": uid, "login": in.Login, "name": in.Name, "role": "member", "timelineId": tid})
}
func (a *app) memberRole(uid, tid string) string {
	var role string
	_ = a.db.QueryRow("SELECT role FROM members WHERE user_id=? AND timeline_id=?", uid, tid).Scan(&role)
	return role
}
func (a *app) notify(uid, kind, message string) {
	a.notifyEntity(uid, kind, message, "", "", "", "", "")
}
func (a *app) notifyEntity(uid, kind, message, entityType, entityID, actorID, commentID, parentCommentID string) {
	_, _ = a.db.Exec("INSERT INTO notifications(id,user_id,kind,body,read_at,created_at,entity_type,entity_id,actor_id,comment_id,parent_comment_id) VALUES(?,?,?,?,NULL,?,?,?,?,?,?)", id("ntf"), uid, kind, message, now(), entityType, entityID, actorID, commentID, parentCommentID)
	if kind != "new_capsule" {
		a.notifyFeishu(kind, message)
	}
}
func (a *app) invitations(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	if r.Method == http.MethodGet {
		tid := r.URL.Query().Get("timelineId")
		if tid == "" || a.memberRole(u.ID, tid) != "owner" {
			jsonOut(w, 403, map[string]string{"error": "只有时间线所有者可以查看邀请"})
			return
		}
		rows, err := a.db.Query("SELECT token,role,expires_at,used_at FROM invitations WHERE timeline_id=? ORDER BY expires_at DESC", tid)
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
		defer rows.Close()
		type invite struct {
			Token     string `json:"token"`
			Role      string `json:"role"`
			ExpiresAt int64  `json:"expiresAt"`
			Used      bool   `json:"used"`
		}
		items := []invite{}
		for rows.Next() {
			var item invite
			var used sql.NullInt64
			if err := rows.Scan(&item.Token, &item.Role, &item.ExpiresAt, &used); err != nil {
				jsonOut(w, 500, nil)
				return
			}
			item.Used = used.Valid
			items = append(items, item)
		}
		jsonOut(w, 200, map[string]any{"items": items})
		return
	}
	if r.Method != "POST" {
		jsonOut(w, 405, nil)
		return
	}
	var in struct {
		TimelineID string `json:"timelineId"`
		Role       string `json:"role"`
		ExpireHour int    `json:"expireHours"`
	}
	if !body(r, &in) || in.TimelineID == "" {
		jsonOut(w, 400, nil)
		return
	}
	if in.Role != "viewer" {
		in.Role = "editor"
	}
	var archived int
	if a.memberRole(u.ID, in.TimelineID) != "owner" {
		jsonOut(w, 403, nil)
		return
	}
	if err := a.db.QueryRow("SELECT archived FROM timelines WHERE id=?", in.TimelineID).Scan(&archived); err != nil || archived != 0 {
		jsonOut(w, 404, map[string]string{"error": "时间线不存在或已归档"})
		return
	}
	if in.ExpireHour != 24 && in.ExpireHour != 168 {
		in.ExpireHour = 168
	}
	token := uuid.NewString()
	_, err := a.db.Exec("INSERT INTO invitations VALUES(?,?,?,?,NULL)", token, in.TimelineID, in.Role, now()+int64(in.ExpireHour)*3600*1000)
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 201, map[string]string{"token": token, "url": "/invite/" + token})
}
func (a *app) acceptToken(uid, token string) (string, error) {
	tx, err := a.db.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	var tid, role string
	err = tx.QueryRow("SELECT i.timeline_id,i.role FROM invitations i JOIN timelines t ON t.id=i.timeline_id WHERE i.token=? AND i.used_at IS NULL AND i.expires_at>? AND t.archived=0", token, now()).Scan(&tid, &role)
	if err != nil {
		return "", err
	}
	claimed, err := tx.Exec("UPDATE invitations SET used_at=? WHERE token=? AND used_at IS NULL AND expires_at>?", now(), token, now())
	if err != nil {
		return "", err
	}
	if count, _ := claimed.RowsAffected(); count != 1 {
		return "", errors.New("invitation already used")
	}
	if _, err = tx.Exec("INSERT OR IGNORE INTO members VALUES(?,?,?)", tid, uid, role); err != nil {
		return "", err
	}
	if _, err = tx.Exec("UPDATE instance SET permission_revision=permission_revision+1 WHERE id=1"); err != nil {
		return "", err
	}
	if err = tx.Commit(); err != nil {
		return "", err
	}
	return tid, nil
}

func (a *app) invitationActions(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	if r.Method != http.MethodDelete {
		jsonOut(w, 405, nil)
		return
	}
	token := strings.TrimPrefix(r.URL.Path, "/api/v1/invitations/")
	var tid string
	if token == "" || strings.Contains(token, "/") || a.db.QueryRow("SELECT timeline_id FROM invitations WHERE token=? AND used_at IS NULL", token).Scan(&tid) != nil {
		jsonOut(w, 404, map[string]string{"error": "待接受邀请不存在"})
		return
	}
	if a.memberRole(u.ID, tid) != "owner" {
		jsonOut(w, 403, nil)
		return
	}
	if _, err := a.db.Exec("UPDATE invitations SET expires_at=? WHERE token=? AND used_at IS NULL", now(), token); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 200, map[string]string{"status": "revoked"})
}
func (a *app) acceptInvitation(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	var in struct{ Token string }
	if !body(r, &in) {
		jsonOut(w, 400, nil)
		return
	}
	tid, err := a.acceptToken(u.ID, in.Token)
	if err != nil {
		jsonOut(w, 400, map[string]string{"error": "邀请无效或已过期"})
		return
	}
	jsonOut(w, 200, map[string]string{"timelineId": tid, "status": "accepted"})
}
func (a *app) timelines(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	if r.Method == "POST" {
		var in struct{ Name, StartDate string }
		if !body(r, &in) || in.Name == "" {
			jsonOut(w, 400, nil)
			return
		}
		tid := id("tl")
		tx, e := a.db.Begin()
		if e == nil {
			_, e = tx.Exec("INSERT INTO timelines VALUES(?,?,?,?,?)", tid, in.Name, in.StartDate, 0, now())
			_, e = tx.Exec("INSERT INTO members VALUES(?,?,?)", tid, u.ID, "owner")
			e = tx.Commit()
		}
		if e != nil {
			jsonOut(w, 500, nil)
			return
		}
		jsonOut(w, 201, timeline{ID: tid, Name: in.Name, Role: "owner", StartDate: &in.StartDate, CreatedAt: now()})
		return
	}
	rows, e := a.db.Query(`SELECT t.id,t.name,t.start_date,t.archived,t.created_at,m.role FROM timelines t JOIN members m ON m.timeline_id=t.id WHERE m.user_id=? ORDER BY t.created_at DESC`, u.ID)
	if e != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer rows.Close()
	out := []timeline{}
	for rows.Next() {
		var t timeline
		var ar int
		_ = rows.Scan(&t.ID, &t.Name, &t.StartDate, &ar, &t.CreatedAt, &t.Role)
		t.Archived = ar > 0
		out = append(out, t)
	}
	jsonOut(w, 200, out)
}
func (a *app) timelineActions(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	parts := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	if len(parts) < 4 {
		jsonOut(w, 404, nil)
		return
	}
	tid := parts[3]
	if len(parts) == 5 && parts[4] == "recent-locations" {
		a.recentCapsuleLocations(w, r, tid, u.ID)
		return
	}
	if len(parts) == 5 && parts[4] == "location-address" {
		a.resolveCapsuleAddress(w, r, tid, u.ID)
		return
	}
	if len(parts) == 5 && parts[4] == "ai-people" {
		a.timelineAIPeople(w, r, u.ID, tid)
		return
	}
	if len(parts) >= 5 && parts[4] == "members" {
		a.timelineMembers(w, r, u, tid, parts[5:])
		return
	}
	if a.memberRole(u.ID, tid) != "owner" {
		jsonOut(w, 403, nil)
		return
	}
	if len(parts) == 5 && parts[4] == "restore" {
		if r.Method != http.MethodPost {
			jsonOut(w, 405, nil)
			return
		}
		result, err := a.db.Exec("UPDATE timelines SET archived=0 WHERE id=? AND archived=1", tid)
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
		changed, _ := result.RowsAffected()
		if changed == 0 {
			jsonOut(w, 404, map[string]string{"error": "归档时间线不存在"})
			return
		}
		jsonOut(w, 200, map[string]string{"status": "restored"})
		return
	}
	if r.Method == http.MethodDelete && len(parts) == 4 {
		var in struct{ ConfirmName *string }
		if !body(r, &in) || in.ConfirmName == nil || *in.ConfirmName == "" {
			jsonOut(w, 400, map[string]string{"error": "请输入时间线名称以确认彻底删除。"})
			return
		}
		switch err := a.deleteTimeline(tid, u.ID, *in.ConfirmName); {
		case errors.Is(err, errTimelineNameMismatch):
			jsonOut(w, 409, map[string]string{"error": "名称与当前时间线不一致，请刷新后重试。"})
		case errors.Is(err, sql.ErrNoRows):
			jsonOut(w, 403, nil)
		case err != nil:
			jsonOut(w, 500, nil)
		default:
			jsonOut(w, 200, map[string]string{"status": "deleted"})
		}
		return
	}
	if r.Method == "PATCH" || r.Method == "PUT" {
		var in struct {
			Name, StartDate *string
			Archived        *bool
		}
		if !body(r, &in) {
			jsonOut(w, 400, nil)
			return
		}
		if in.Name != nil {
			_, _ = a.db.Exec("UPDATE timelines SET name=? WHERE id=?", *in.Name, tid)
		}
		if in.StartDate != nil {
			_, _ = a.db.Exec("UPDATE timelines SET start_date=? WHERE id=?", *in.StartDate, tid)
		}
		if in.Archived != nil {
			if *in.Archived {
				if err := a.archiveTimeline(tid); err != nil {
					jsonOut(w, 500, nil)
					return
				}
			} else {
				if _, e := a.db.Exec("UPDATE timelines SET archived=0 WHERE id=?", tid); e != nil {
					jsonOut(w, 500, nil)
					return
				}
			}
		}
		jsonOut(w, 200, map[string]string{"status": "updated"})
		return
	}
	jsonOut(w, 404, nil)
}

func (a *app) timelineMembers(w http.ResponseWriter, r *http.Request, actor user, tid string, path []string) {
	if a.memberRole(actor.ID, tid) != "owner" {
		jsonOut(w, 403, map[string]string{"error": "只有时间线所有者可以管理成员"})
		return
	}
	if len(path) == 0 && r.Method == http.MethodGet {
		rows, err := a.db.Query(`SELECT u.id,u.login,u.name,m.role FROM members m JOIN users u ON u.id=m.user_id WHERE m.timeline_id=? ORDER BY CASE m.role WHEN 'owner' THEN 0 WHEN 'editor' THEN 1 ELSE 2 END,u.name`, tid)
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
		defer rows.Close()
		type member struct {
			ID    string `json:"id"`
			Login string `json:"login"`
			Name  string `json:"name"`
			Role  string `json:"role"`
		}
		members := []member{}
		for rows.Next() {
			var item member
			if err := rows.Scan(&item.ID, &item.Login, &item.Name, &item.Role); err != nil {
				jsonOut(w, 500, nil)
				return
			}
			members = append(members, item)
		}
		jsonOut(w, 200, map[string]any{"items": members})
		return
	}
	if len(path) == 2 && path[1] == "owner" && r.Method == http.MethodPost {
		a.transferTimelineOwnership(w, tid, actor.ID, path[0])
		return
	}
	if len(path) != 1 {
		jsonOut(w, 404, nil)
		return
	}
	targetID := path[0]
	if r.Method == http.MethodDelete {
		tx, err := a.db.Begin()
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
		defer tx.Rollback()
		var role string
		if err = tx.QueryRow("SELECT role FROM members WHERE timeline_id=? AND user_id=?", tid, targetID).Scan(&role); err != nil {
			jsonOut(w, 404, map[string]string{"error": "时间线成员不存在"})
			return
		}
		if role == "owner" {
			var owners int
			if err = tx.QueryRow("SELECT count(*) FROM members WHERE timeline_id=? AND role='owner'", tid).Scan(&owners); err != nil || owners <= 1 {
				jsonOut(w, 409, map[string]string{"error": "时间线至少需要一位所有者"})
				return
			}
		}
		if _, err = tx.Exec("DELETE FROM members WHERE timeline_id=? AND user_id=?", tid, targetID); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		if _, err = tx.Exec("UPDATE instance SET permission_revision=permission_revision+1 WHERE id=1"); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		if err = tx.Commit(); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		jsonOut(w, 200, map[string]string{"status": "removed"})
		return
	}
	if r.Method == http.MethodPatch {
		var in struct {
			Role string `json:"role"`
		}
		if !body(r, &in) || (in.Role != "owner" && in.Role != "editor" && in.Role != "viewer") {
			jsonOut(w, 400, map[string]string{"error": "角色必须是 owner、editor 或 viewer"})
			return
		}
		tx, err := a.db.Begin()
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
		defer tx.Rollback()
		var oldRole string
		if err = tx.QueryRow("SELECT role FROM members WHERE timeline_id=? AND user_id=?", tid, targetID).Scan(&oldRole); err != nil {
			jsonOut(w, 404, map[string]string{"error": "时间线成员不存在"})
			return
		}
		if oldRole == "owner" && in.Role != "owner" {
			var owners int
			if err = tx.QueryRow("SELECT count(*) FROM members WHERE timeline_id=? AND role='owner'", tid).Scan(&owners); err != nil || owners <= 1 {
				jsonOut(w, 409, map[string]string{"error": "时间线至少需要一位所有者"})
				return
			}
		}
		if in.Role == "owner" {
			jsonOut(w, 400, map[string]string{"error": "请使用所有权移交操作"})
			return
		}
		if _, err = tx.Exec("UPDATE members SET role=? WHERE timeline_id=? AND user_id=?", in.Role, tid, targetID); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		if _, err = tx.Exec("UPDATE instance SET permission_revision=permission_revision+1 WHERE id=1"); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		if err = tx.Commit(); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		jsonOut(w, 200, map[string]string{"role": in.Role, "status": "updated"})
		return
	}
	jsonOut(w, 405, nil)
}

func (a *app) transferTimelineOwnership(w http.ResponseWriter, tid, actorID, targetID string) {
	tx, err := a.db.Begin()
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer tx.Rollback()
	var targetRole string
	if err = tx.QueryRow("SELECT role FROM members WHERE timeline_id=? AND user_id=?", tid, targetID).Scan(&targetRole); err != nil {
		jsonOut(w, 404, map[string]string{"error": "目标用户不是此时间线成员"})
		return
	}
	if targetID == actorID || targetRole == "owner" {
		jsonOut(w, 200, map[string]string{"status": "unchanged"})
		return
	}
	if _, err = tx.Exec("UPDATE members SET role='owner' WHERE timeline_id=? AND user_id=?", tid, targetID); err == nil {
		_, err = tx.Exec("UPDATE members SET role='editor' WHERE timeline_id=? AND user_id=? AND role='owner'", tid, actorID)
	}
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	if _, err = tx.Exec("UPDATE instance SET permission_revision=permission_revision+1 WHERE id=1"); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	if err = tx.Commit(); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 200, map[string]string{"ownerId": targetID, "status": "transferred"})
}

// archiveTimeline preserves timeline content for the owner to restore later,
// while immediately invalidating public links and pending invitations.
func (a *app) archiveTimeline(tid string) error {
	tx, err := a.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err = tx.Exec("DELETE FROM share_items WHERE capsule_id IN (SELECT id FROM capsules WHERE timeline_id=?)", tid); err != nil {
		return err
	}
	if _, err = tx.Exec("DELETE FROM share_items WHERE share_id IN (SELECT id FROM shares WHERE timeline_id=?)", tid); err != nil {
		return err
	}
	if _, err = tx.Exec("DELETE FROM shares WHERE timeline_id=?", tid); err != nil {
		return err
	}
	if _, err = tx.Exec("DELETE FROM invitations WHERE timeline_id=? AND used_at IS NULL", tid); err != nil {
		return err
	}
	if _, err = tx.Exec("UPDATE timelines SET archived=1 WHERE id=?", tid); err != nil {
		return err
	}
	if _, err = tx.Exec("UPDATE instance SET permission_revision=permission_revision+1 WHERE id=1"); err != nil {
		return err
	}
	return tx.Commit()
}

var errTimelineNameMismatch = errors.New("timeline name mismatch")

func (a *app) deleteTimeline(tid, ownerID, confirmName string) error {
	tx, err := a.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var name string
	if err := tx.QueryRow(`SELECT t.name FROM timelines t JOIN members m ON m.timeline_id=t.id
		WHERE t.id=? AND m.user_id=? AND m.role='owner'`, tid, ownerID).Scan(&name); err != nil {
		return err
	}
	if name != confirmName {
		return errTimelineNameMismatch
	}
	for _, query := range []string{
		"DELETE FROM share_items WHERE share_id IN (SELECT id FROM shares WHERE timeline_id=?1) OR capsule_id IN (SELECT id FROM capsules WHERE timeline_id=?1)",
		"DELETE FROM share_visit_events WHERE share_id IN (SELECT id FROM shares WHERE timeline_id=?)",
		"DELETE FROM shares WHERE timeline_id=?",
		"DELETE FROM invitations WHERE timeline_id=?",
		"DELETE FROM timeline_ai_people WHERE timeline_id=?",
		"DELETE FROM sync_changes WHERE timeline_id=?",
		"DELETE FROM comments WHERE capsule_id IN (SELECT id FROM capsules WHERE timeline_id=?)",
		"DELETE FROM reactions WHERE capsule_id IN (SELECT id FROM capsules WHERE timeline_id=?)",
		"DELETE FROM capsule_sync_state WHERE capsule_id IN (SELECT id FROM capsules WHERE timeline_id=?)",
		"DELETE FROM capsule_media WHERE capsule_id IN (SELECT id FROM capsules WHERE timeline_id=?)",
		"DELETE FROM capsules WHERE timeline_id=?",
		"DELETE FROM members WHERE timeline_id=?",
		"DELETE FROM timelines WHERE id=?",
	} {
		if _, err := tx.Exec(query, tid); err != nil {
			return err
		}
	}
	if _, err := tx.Exec("UPDATE instance SET permission_revision=permission_revision+1 WHERE id=1"); err != nil {
		return err
	}
	return tx.Commit()
}

func (a *app) capsules(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	if r.Method == "POST" {
		var in capsule
		if !body(r, &in) || in.TimelineID == "" || in.Title == "" {
			jsonOut(w, 400, nil)
			return
		}
		if !in.Location.validate() {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "胶囊地点无效"})
			return
		}
		in.ID = id("cap")
		in.AuthorID = u.ID
		in.CreatedAt = now()
		if in.Visibility == "" {
			in.Visibility = "timeline"
		}
		role := a.memberRole(u.ID, in.TimelineID)
		if role != "owner" && role != "editor" {
			jsonOut(w, 403, map[string]string{"error": "当前账号没有发布权限"})
			return
		}
		tx, e := a.db.Begin()
		if e != nil {
			jsonOut(w, 500, nil)
			return
		}
		_, e = tx.Exec("INSERT INTO capsules VALUES(?,?,?,?,?,?,?,?,?)", in.ID, in.TimelineID, in.AuthorID, in.Title, in.Body, in.EventDate, boolInt(in.Milestone), in.Visibility, in.CreatedAt)
		if e == nil && in.Location != nil {
			e = writeCapsuleLocation(tx, in.ID, in.Location)
		}
		for position, mediaID := range in.MediaIDs {
			if e != nil {
				break
			}
			var ownerID string
			if scanErr := tx.QueryRow("SELECT owner_id FROM media_files WHERE id=?", mediaID).Scan(&ownerID); scanErr != nil || ownerID != u.ID {
				e = errors.New("素材不存在或无权使用")
				break
			}
			_, e = tx.Exec("INSERT INTO capsule_media VALUES(?,?,?)", in.ID, mediaID, position)
		}
		in.Version = 1
		if e == nil {
			_, e = tx.Exec("INSERT INTO capsule_sync_state(capsule_id,version) VALUES(?,?)", in.ID, in.Version)
		}
		if e == nil {
			var payload []byte
			payload, e = json.Marshal(in)
			if e == nil {
				e = addSyncChange(tx, in.TimelineID, in.ID, in.Version, "created", payload)
			}
		}
		if e == nil {
			e = tx.Commit()
		} else {
			_ = tx.Rollback()
		}
		if e != nil {
			jsonOut(w, 400, map[string]string{"error": "无法写入胶囊，请检查时间线权限"})
			return
		}
		if in.Visibility != "private" {
			rows, _ := a.db.Query("SELECT user_id FROM members WHERE timeline_id=? AND user_id<>?", in.TimelineID, u.ID)
			for rows.Next() {
				var uid string
				_ = rows.Scan(&uid)
				a.notifyEntity(uid, "new_capsule", u.Name+" 发布了一个新胶囊", "capsule", in.ID, u.ID, "", "")
			}
			rows.Close()
			a.notifyFeishu("new_capsule", u.Name+" 发布了一个新胶囊")
		}
		jsonOut(w, 201, in)
		return
	}
	tid := r.URL.Query().Get("timelineId")
	trashOnly := r.URL.Query().Get("trash") == "true"
	includeDeleted := trashOnly || r.URL.Query().Get("includeDeleted") == "true"
	limitRaw := r.URL.Query().Get("limit")
	limit, offset := 0, 0
	if limitRaw != "" {
		parsed, err := strconv.Atoi(limitRaw)
		if err != nil || parsed < 1 || parsed > 100 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "limit 必须介于 1 和 100 之间"})
			return
		}
		limit = parsed
	}
	if raw := r.URL.Query().Get("offset"); raw != "" {
		parsed, err := strconv.Atoi(raw)
		if err != nil || parsed < 0 || parsed > 1000000 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "offset 必须介于 0 和 1000000 之间"})
			return
		}
		offset = parsed
	}
	scope := `m.user_id=? AND (?='' OR c.timeline_id=?) AND (c.visibility<>'private' OR c.author_id=?) AND (coalesce(s.deleted_at,0)=0 OR (?=1 AND (c.author_id=? OR m.role='owner')))`
	args := []any{u.ID, tid, tid, u.ID, boolInt(includeDeleted), u.ID}
	order := "c.event_date DESC,c.created_at DESC,c.id DESC"
	if trashOnly {
		scope += " AND s.deleted_at IS NOT NULL"
		order = "s.deleted_at DESC,c.id DESC"
	}
	if !trashOnly && r.URL.Query().Get("visible") == "true" {
		scope += " AND c.visibility<>'hidden'"
	}
	if r.URL.Query().Get("milestones") == "true" {
		scope += " AND c.milestone<>0"
	}
	var total, milestoneTotal int
	if limit > 0 {
		if err := a.db.QueryRow(`SELECT count(*),
			COALESCE(SUM(c.milestone<>0 AND COALESCE(s.deleted_at,0)=0),0)
			FROM capsules c JOIN members m ON m.timeline_id=c.timeline_id
			LEFT JOIN capsule_sync_state s ON s.capsule_id=c.id WHERE `+scope, args...).Scan(&total, &milestoneTotal); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
	}
	query := `SELECT c.id,c.timeline_id,c.author_id,c.title,c.body,c.event_date,c.milestone,c.visibility,c.created_at,(SELECT count(*) FROM reactions r WHERE r.capsule_id=c.id AND r.kind='like'),(SELECT count(*) FROM comments x WHERE x.capsule_id=c.id),coalesce(s.version,1),coalesce(s.deleted_at,0),coalesce((SELECT l.location_json FROM capsule_locations l WHERE l.capsule_id=c.id),''),EXISTS(SELECT 1 FROM reactions mine WHERE mine.capsule_id=c.id AND mine.user_id=? AND mine.kind='like') FROM capsules c JOIN members m ON m.timeline_id=c.timeline_id LEFT JOIN capsule_sync_state s ON s.capsule_id=c.id WHERE ` + scope + " ORDER BY " + order
	if limit > 0 {
		query += ` LIMIT ? OFFSET ?`
		args = append(args, limit, offset)
	}
	rows, e := a.db.Query(query, append([]any{u.ID}, args...)...)
	if e != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer rows.Close()
	out := []capsule{}
	for rows.Next() {
		var c capsule
		var mi, isDeleted int
		var locationRaw string
		_ = rows.Scan(&c.ID, &c.TimelineID, &c.AuthorID, &c.Title, &c.Body, &c.EventDate, &mi, &c.Visibility, &c.CreatedAt, &c.Likes, &c.Comments, &c.Version, &isDeleted, &locationRaw, &c.LikedByMe)
		c.Milestone = mi > 0
		c.Deleted = isDeleted > 0
		c.Location = decodeCapsuleLocation(locationRaw)
		c.MediaIDs = a.mediaIDs(c.ID)
		out = append(out, c)
	}
	if limit == 0 {
		jsonOut(w, 200, out)
		return
	}
	var nextOffset any
	if offset+len(out) < total {
		nextOffset = offset + len(out)
	}
	jsonOut(w, 200, map[string]any{"items": out, "total": total, "milestoneTotal": milestoneTotal, "limit": limit, "offset": offset, "nextOffset": nextOffset})
}

func (a *app) searchCapsules(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, nil)
		return
	}
	timelineID := strings.TrimSpace(r.URL.Query().Get("timelineId"))
	query := strings.TrimSpace(r.URL.Query().Get("q"))
	if query == "" || len([]rune(query)) > 200 {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "请提供 1–200 个字符的搜索词"})
		return
	}
	limit := 30
	if raw := r.URL.Query().Get("limit"); raw != "" {
		parsed, err := strconv.Atoi(raw)
		if err != nil || parsed < 1 || parsed > 100 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "limit 必须介于 1 和 100 之间"})
			return
		}
		limit = parsed
	}
	offset := 0
	if raw := r.URL.Query().Get("offset"); raw != "" {
		parsed, err := strconv.Atoi(raw)
		if err != nil || parsed < 0 || parsed > 1000000 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "offset 必须介于 0 和 1000000 之间"})
			return
		}
		offset = parsed
	}
	needle := strings.ToLower(query)
	const scope = `m.user_id=? AND (?='' OR c.timeline_id=?) AND (c.visibility<>'private' OR c.author_id=?) AND coalesce(s.deleted_at,0)=0 AND (instr(lower(c.title),?)>0 OR instr(lower(c.body),?)>0)`
	var total int
	if err := a.db.QueryRow(`SELECT count(*) FROM capsules c JOIN members m ON m.timeline_id=c.timeline_id LEFT JOIN capsule_sync_state s ON s.capsule_id=c.id WHERE `+scope, u.ID, timelineID, timelineID, u.ID, needle, needle).Scan(&total); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	rows, err := a.db.Query(`SELECT c.id,c.timeline_id,c.author_id,c.title,c.body,c.event_date,c.milestone,c.visibility,c.created_at,(SELECT count(*) FROM reactions r WHERE r.capsule_id=c.id AND r.kind='like'),(SELECT count(*) FROM comments x WHERE x.capsule_id=c.id),coalesce(s.version,1),coalesce((SELECT l.location_json FROM capsule_locations l WHERE l.capsule_id=c.id),''),EXISTS(SELECT 1 FROM reactions mine WHERE mine.capsule_id=c.id AND mine.user_id=? AND mine.kind='like') FROM capsules c JOIN members m ON m.timeline_id=c.timeline_id LEFT JOIN capsule_sync_state s ON s.capsule_id=c.id WHERE `+scope+` ORDER BY c.event_date DESC,c.created_at DESC,c.id DESC LIMIT ? OFFSET ?`, u.ID, u.ID, timelineID, timelineID, u.ID, needle, needle, limit, offset)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	defer rows.Close()
	items := []capsule{}
	for rows.Next() {
		var item capsule
		var milestone int
		var locationRaw string
		if err := rows.Scan(&item.ID, &item.TimelineID, &item.AuthorID, &item.Title, &item.Body, &item.EventDate, &milestone, &item.Visibility, &item.CreatedAt, &item.Likes, &item.Comments, &item.Version, &locationRaw, &item.LikedByMe); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		item.Milestone = milestone != 0
		item.Location = decodeCapsuleLocation(locationRaw)
		item.MediaIDs = a.mediaIDs(item.ID)
		items = append(items, item)
	}
	if err := rows.Err(); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	var nextOffset any
	if offset+len(items) < total {
		nextOffset = offset + len(items)
	}
	jsonOut(w, http.StatusOK, map[string]any{"items": items, "total": total, "limit": limit, "offset": offset, "nextOffset": nextOffset})
}

func (a *app) mediaIDs(capsuleID string) []string {
	rows, err := a.db.Query("SELECT media_id FROM capsule_media WHERE capsule_id=? ORDER BY position", capsuleID)
	if err != nil {
		return []string{}
	}
	defer rows.Close()
	ids := []string{}
	for rows.Next() {
		var id string
		if rows.Scan(&id) == nil {
			ids = append(ids, id)
		}
	}
	return ids
}
func boolInt(v bool) int {
	if v {
		return 1
	}
	return 0
}
func (a *app) capsuleActions(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	parts := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	if len(parts) < 4 {
		jsonOut(w, 404, nil)
		return
	}
	cid := parts[3]
	if r.Method == http.MethodGet && len(parts) == 4 {
		var item capsule
		var milestone, deleted int
		var locationRaw string
		err := a.db.QueryRow(`SELECT c.id,c.timeline_id,c.author_id,c.title,c.body,c.event_date,c.milestone,c.visibility,c.created_at,(SELECT count(*) FROM reactions r WHERE r.capsule_id=c.id AND r.kind='like'),(SELECT count(*) FROM comments x WHERE x.capsule_id=c.id),coalesce(s.version,1),coalesce(s.deleted_at,0),coalesce((SELECT l.location_json FROM capsule_locations l WHERE l.capsule_id=c.id),''),EXISTS(SELECT 1 FROM reactions mine WHERE mine.capsule_id=c.id AND mine.user_id=? AND mine.kind='like') FROM capsules c JOIN members m ON m.timeline_id=c.timeline_id LEFT JOIN capsule_sync_state s ON s.capsule_id=c.id WHERE c.id=? AND m.user_id=? AND (c.visibility<>'private' OR c.author_id=?) AND (coalesce(s.deleted_at,0)=0 OR c.author_id=? OR m.role='owner')`, u.ID, cid, u.ID, u.ID, u.ID).Scan(&item.ID, &item.TimelineID, &item.AuthorID, &item.Title, &item.Body, &item.EventDate, &milestone, &item.Visibility, &item.CreatedAt, &item.Likes, &item.Comments, &item.Version, &deleted, &locationRaw, &item.LikedByMe)
		if err != nil {
			jsonOut(w, http.StatusNotFound, nil)
			return
		}
		item.Milestone = milestone != 0
		item.Deleted = deleted > 0
		item.Location = decodeCapsuleLocation(locationRaw)
		item.MediaIDs = a.mediaIDs(item.ID)
		jsonOut(w, http.StatusOK, item)
		return
	}
	if r.Method == http.MethodDelete && len(parts) == 4 {
		a.setCapsuleDeleted(w, u, cid, true)
		return
	}
	if r.Method == http.MethodPost && len(parts) == 5 && parts[4] == "restore" {
		a.setCapsuleDeleted(w, u, cid, false)
		return
	}
	if len(parts) > 4 && parts[4] == "like" && (r.Method == http.MethodPost || r.Method == http.MethodPut || r.Method == http.MethodDelete) {
		var tid, author, visibility string
		if a.db.QueryRow("SELECT c.timeline_id,c.author_id,c.visibility FROM capsules c JOIN capsule_sync_state s ON s.capsule_id=c.id WHERE c.id=? AND s.deleted_at IS NULL", cid).Scan(&tid, &author, &visibility) != nil || a.memberRole(u.ID, tid) == "" || (visibility == "private" && author != u.ID) {
			jsonOut(w, 404, nil)
			return
		}
		liked := r.Method != http.MethodDelete
		var result sql.Result
		var e error
		if liked {
			result, e = a.db.Exec("INSERT OR IGNORE INTO reactions VALUES(?,?,?,?)", cid, u.ID, "like", now())
		} else {
			result, e = a.db.Exec("DELETE FROM reactions WHERE capsule_id=? AND user_id=? AND kind='like'", cid, u.ID)
		}
		if e != nil {
			jsonOut(w, 500, nil)
			return
		}
		changed, _ := result.RowsAffected()
		if liked && changed > 0 && author != u.ID {
			a.notifyEntity(author, "like", u.Name+" 赞了你的胶囊", "capsule", cid, u.ID, "", "")
		}
		status := "unliked"
		if liked {
			status = "liked"
		}
		jsonOut(w, 200, map[string]any{"status": status, "likedByMe": liked})
		return
	}
	if len(parts) == 5 && parts[4] == "shared-media" {
		a.capsuleSharedMedia(w, r, u.ID, cid)
		return
	}
	if len(parts) == 6 && parts[4] == "comment-avatars" {
		a.capsuleCommentAvatar(w, r, cid, parts[5], u.ID)
		return
	}
	if len(parts) == 5 && parts[4] == "mention-members" {
		a.capsuleMentionMembers(w, r, cid, u.ID)
		return
	}
	if len(parts) == 6 && parts[4] == "comments" && r.Method == http.MethodDelete {
		a.deleteCapsuleComment(w, r, cid, parts[5], u.ID)
		return
	}
	if len(parts) == 5 && parts[4] == "comments" && (r.Method == http.MethodPost || r.Method == http.MethodGet) {
		var tid, author, visibility string
		if a.db.QueryRow("SELECT c.timeline_id,c.author_id,c.visibility FROM capsules c JOIN capsule_sync_state s ON s.capsule_id=c.id WHERE c.id=? AND s.deleted_at IS NULL", cid).Scan(&tid, &author, &visibility) != nil || a.memberRole(u.ID, tid) == "" || (visibility == "private" && author != u.ID) {
			jsonOut(w, 404, nil)
			return
		}
		if r.Method == http.MethodGet {
			rows, err := a.db.Query(`SELECT c.id,c.parent_id,c.user_id,u.name,c.body,c.created_at,c.sticker_id,c.sticker_version,coalesce(v.alt_text,''),coalesce(p.version,'') FROM comments c JOIN users u ON u.id=c.user_id LEFT JOIN profile_avatars p ON p.user_id=c.user_id LEFT JOIN sticker_versions v ON v.sticker_id=c.sticker_id AND v.version=c.sticker_version WHERE c.capsule_id=? ORDER BY CASE WHEN c.parent_id='' THEN 0 ELSE 1 END,c.created_at,c.id LIMIT 500`, cid)
			if err != nil {
				jsonOut(w, 500, nil)
				return
			}
			defer rows.Close()
			items := []map[string]any{}
			for rows.Next() {
				var item struct {
					ID, ParentID, UserID, UserName, Body string
					StickerID, StickerAlt, AvatarVersion string
					StickerVersion                       int
					CreatedAt                            int64
				}
				if err := rows.Scan(&item.ID, &item.ParentID, &item.UserID, &item.UserName, &item.Body, &item.CreatedAt, &item.StickerID, &item.StickerVersion, &item.StickerAlt, &item.AvatarVersion); err == nil {
					mediaIDs := []string{}
					mediaRows, _ := a.db.Query("SELECT media_id FROM comment_media WHERE comment_id=? ORDER BY position,media_id", item.ID)
					if mediaRows != nil {
						for mediaRows.Next() {
							var mediaID string
							if mediaRows.Scan(&mediaID) == nil {
								mediaIDs = append(mediaIDs, mediaID)
							}
						}
						mediaRows.Close()
					}
					mentions := []string{}
					mentionRows, _ := a.db.Query("SELECT user_id FROM comment_mentions WHERE comment_id=?", item.ID)
					if mentionRows != nil {
						for mentionRows.Next() {
							var userID string
							if mentionRows.Scan(&userID) == nil {
								mentions = append(mentions, userID)
							}
						}
						mentionRows.Close()
					}
					items = append(items, map[string]any{
						"id": item.ID, "parentId": item.ParentID, "userId": item.UserID,
						"userName": item.UserName, "body": item.Body, "createdAt": item.CreatedAt,
						"avatarVersion": item.AvatarVersion,
						"stickerId":     item.StickerID, "stickerVersion": item.StickerVersion, "stickerAlt": item.StickerAlt,
						"mediaIds": mediaIDs, "mentionIds": mentions, "canDelete": item.UserID == u.ID,
					})
				}
			}
			jsonOut(w, 200, map[string]any{"items": items})
			return
		}
		var in struct {
			Body           string   `json:"body"`
			ParentID       string   `json:"parentId"`
			StickerID      string   `json:"stickerId"`
			StickerVersion int      `json:"stickerVersion"`
			MentionIDs     []string `json:"mentionIds"`
			MediaIDs       []string `json:"mediaIds"`
		}
		if !body(r, &in) || (strings.TrimSpace(in.Body) == "" && in.StickerID == "" && len(in.MediaIDs) == 0) || len([]rune(in.Body)) > 1000 || len(in.MediaIDs) > 9 || len(in.MentionIDs) > 30 {
			jsonOut(w, 400, map[string]string{"error": "评论最多 1000 字、9 张图片和 30 位提及成员，至少包含文字、图片或贴纸"})
			return
		}
		mentions := uniqueStrings(in.MentionIDs)
		mediaIDs := uniqueStrings(in.MediaIDs)
		if strings.TrimSpace(in.Body) == "" && in.StickerID == "" && len(mediaIDs) == 0 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "评论内容不能为空"})
			return
		}
		if visibility == "private" && len(mentions) != 0 {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "仅自己可见的胶囊无法提及其他成员"})
			return
		}
		tx, err := a.db.Begin()
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		defer tx.Rollback()
		var allowed int
		if err := tx.QueryRow(`SELECT count(*) FROM capsules c
			JOIN members m ON m.timeline_id=c.timeline_id AND m.user_id=?
			JOIN capsule_sync_state s ON s.capsule_id=c.id AND s.deleted_at IS NULL
			WHERE c.id=? AND c.visibility=?`, u.ID, cid, visibility).Scan(&allowed); err != nil || allowed != 1 {
			jsonOut(w, http.StatusNotFound, nil)
			return
		}
		if in.StickerID != "" {
			var available int
			if tx.QueryRow(`SELECT count(*) FROM sticker_versions v JOIN sticker_packs p ON p.id=v.pack_id
				WHERE v.sticker_id=? AND v.version=? AND v.enabled=1 AND p.enabled=1 AND v.archived=0 AND p.archived=0
				AND `+latestStickerVersion, in.StickerID, in.StickerVersion).Scan(&available) != nil || available != 1 {
				jsonOut(w, http.StatusConflict, map[string]string{"error": "贴纸已停用或版本不可用"})
				return
			}
		}
		if in.ParentID != "" {
			var parentAuthor string
			err := tx.QueryRow("SELECT user_id FROM comments WHERE id=? AND capsule_id=?", in.ParentID, cid).Scan(&parentAuthor)
			if err == sql.ErrNoRows {
				jsonOut(w, http.StatusNotFound, map[string]string{"error": "回复目标不存在"})
				return
			}
			if err != nil {
				jsonOut(w, http.StatusInternalServerError, nil)
				return
			}
		}
		for _, mentioned := range mentions {
			var member int
			if tx.QueryRow("SELECT count(*) FROM members WHERE timeline_id=? AND user_id=?", tid, mentioned).Scan(&member) != nil || member != 1 {
				jsonOut(w, http.StatusBadRequest, map[string]string{"error": "只能提及当前时间线成员"})
				return
			}
		}
		for _, mediaID := range mediaIDs {
			var path string
			if tx.QueryRow("SELECT path FROM media_files WHERE id=? AND owner_id=?", mediaID, u.ID).Scan(&path) != nil {
				jsonOut(w, http.StatusForbidden, map[string]string{"error": "图片不属于当前账号"})
				return
			}
			if !isCommentImage(path) {
				jsonOut(w, http.StatusBadRequest, map[string]string{"error": "评论只能附加图片"})
				return
			}
		}
		commentID := id("cmt")
		_, err = tx.Exec("INSERT INTO comments(id,capsule_id,user_id,body,created_at,parent_id,sticker_id,sticker_version) VALUES(?,?,?,?,?,?,?,?)", commentID, cid, u.ID, strings.TrimSpace(in.Body), now(), in.ParentID, in.StickerID, in.StickerVersion)
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		for position, mediaID := range mediaIDs {
			if _, err = tx.Exec("INSERT INTO comment_media(comment_id,media_id,position) VALUES(?,?,?)", commentID, mediaID, position); err != nil {
				jsonOut(w, http.StatusInternalServerError, nil)
				return
			}
		}
		for _, mentioned := range mentions {
			if _, err = tx.Exec("INSERT INTO comment_mentions(comment_id,user_id) VALUES(?,?)", commentID, mentioned); err != nil {
				jsonOut(w, http.StatusInternalServerError, nil)
				return
			}
		}
		if err = tx.Commit(); err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		notified := map[string]bool{u.ID: true}
		for _, mentioned := range mentions {
			if !notified[mentioned] {
				a.notifyEntity(mentioned, "comment_mention", u.Name+" 在胶囊评论中提到了你", "capsule", cid, u.ID, commentID, in.ParentID)
				notified[mentioned] = true
			}
		}
		if !notified[author] {
			a.notifyEntity(author, "comment", u.Name+" 评论了你的胶囊", "capsule", cid, u.ID, commentID, in.ParentID)
			notified[author] = true
		}
		if in.ParentID != "" {
			var parentAuthor string
			if a.db.QueryRow("SELECT user_id FROM comments WHERE id=?", in.ParentID).Scan(&parentAuthor) == nil && !notified[parentAuthor] {
				a.notifyEntity(parentAuthor, "comment_reply", u.Name+" 回复了你的评论", "capsule", cid, u.ID, commentID, in.ParentID)
			}
		}
		jsonOut(w, 201, map[string]string{"status": "commented"})
		return
	}
	jsonOut(w, 404, nil)
}

func (a *app) setCapsuleDeleted(w http.ResponseWriter, actor user, capsuleID string, deleted bool) {
	tx, err := a.db.Begin()
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer tx.Rollback()
	var timelineID, authorID string
	var version int64
	var deletedAt sql.NullInt64
	err = tx.QueryRow(`SELECT c.timeline_id,c.author_id,s.version,s.deleted_at FROM capsules c JOIN capsule_sync_state s ON s.capsule_id=c.id WHERE c.id=?`, capsuleID).Scan(&timelineID, &authorID, &version, &deletedAt)
	if err != nil || a.memberRole(actor.ID, timelineID) == "" {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	role := a.memberRole(actor.ID, timelineID)
	if role != "owner" && (role != "editor" || authorID != actor.ID) {
		jsonOut(w, http.StatusForbidden, map[string]string{"error": "当前账号没有管理此胶囊的权限"})
		return
	}
	if deleted == deletedAt.Valid {
		jsonOut(w, http.StatusConflict, map[string]string{"error": "胶囊已处于目标状态"})
		return
	}
	version++
	changeKind := "restored"
	var payload []byte
	if deleted {
		changeKind = "deleted"
		payload, _ = json.Marshal(map[string]any{"id": capsuleID, "timelineId": timelineID, "deleted": true})
		_, err = tx.Exec("UPDATE capsule_sync_state SET deleted_at=?,version=? WHERE capsule_id=?", now(), version, capsuleID)
		if err == nil {
			_, err = tx.Exec("DELETE FROM share_items WHERE capsule_id=?", capsuleID)
		}
	} else {
		item, readErr := capsuleByID(tx, capsuleID)
		if readErr != nil {
			jsonOut(w, 500, nil)
			return
		}
		item.Version = version
		item.MediaIDs = mediaIDsTx(tx, capsuleID)
		payload, _ = json.Marshal(item)
		_, err = tx.Exec("UPDATE capsule_sync_state SET deleted_at=NULL,version=? WHERE capsule_id=?", version, capsuleID)
	}
	if err == nil {
		err = addSyncChange(tx, timelineID, capsuleID, version, changeKind, payload)
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 200, map[string]any{"status": changeKind, "capsuleId": capsuleID, "version": version})
}

func mediaIDsTx(tx *sql.Tx, capsuleID string) []string {
	rows, err := tx.Query("SELECT media_id FROM capsule_media WHERE capsule_id=? ORDER BY position", capsuleID)
	if err != nil {
		return []string{}
	}
	defer rows.Close()
	ids := []string{}
	for rows.Next() {
		var mediaID string
		if rows.Scan(&mediaID) == nil {
			ids = append(ids, mediaID)
		}
	}
	return ids
}
func (a *app) notifications(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	if r.Method == "PATCH" {
		if _, err := a.db.Exec("UPDATE notifications SET read_at=? WHERE user_id=? AND read_at IS NULL", now(), u.ID); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		jsonOut(w, 200, map[string]string{"status": "read"})
		return
	}
	if r.Method != http.MethodGet {
		jsonOut(w, 405, nil)
		return
	}
	rows, err := a.db.Query(notificationListSQL, u.ID)
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	defer rows.Close()
	out := []map[string]any{}
	for rows.Next() {
		var id, kind, message, entityType, entityID, timelineID string
		var actorID, actorName, avatarVersion, title, cover, commentID, commentBody, quotedBody string
		var read sql.NullInt64
		var createdAt int64
		var available, hasParent, parentAvailable, hasImage, hasSticker, liked bool
		if err := rows.Scan(&id, &kind, &message, &read, &createdAt, &entityType, &entityID, &timelineID,
			&actorID, &actorName, &avatarVersion, &title, &cover, &available, &commentID, &commentBody,
			&hasParent, &parentAvailable, &quotedBody, &hasImage, &hasSticker, &liked); err != nil {
			jsonOut(w, 500, nil)
			return
		}
		out = append(out, map[string]any{
			"id": id, "kind": kind, "body": message, "read": read.Valid, "createdAt": createdAt,
			"entityType": entityType, "entityId": entityID, "timelineId": timelineID,
			"actorId": actorID, "actorName": actorName, "avatarVersion": avatarVersion,
			"capsuleTitle": title, "coverMediaId": cover, "capsuleAvailable": available,
			"commentId": commentID, "commentBody": commentBody, "quotedBody": quotedBody,
			"parentDeleted": hasParent && !parentAvailable, "commentHasImage": hasImage,
			"commentHasSticker": hasSticker, "commentLikedByMe": liked,
		})
	}
	if rows.Err() != nil {
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 200, out)
}
func (a *app) notificationActions(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	idv := strings.TrimPrefix(r.URL.Path, "/api/v1/notifications/")
	if id, action, ok := strings.Cut(idv, "/"); ok {
		a.notificationDetailAction(w, r, u.ID, id, action)
		return
	}
	if r.Method == "PATCH" {
		_, e := a.db.Exec("UPDATE notifications SET read_at=? WHERE id=? AND user_id=?", now(), idv, u.ID)
		if e != nil {
			jsonOut(w, 500, nil)
			return
		}
		jsonOut(w, 200, map[string]string{"status": "read"})
		return
	}
	jsonOut(w, 404, nil)
}
func (a *app) shareMediaRead(w http.ResponseWriter, r *http.Request, shareToken, mediaID string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var shareID string
	if a.db.QueryRow("SELECT id FROM shares WHERE token=?", shareToken).Scan(&shareID) != nil {
		http.NotFound(w, r)
		return
	}
	original, name, err := a.authorizedSharedMediaPath(mediaID, shareID)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	if videoExtensions[strings.ToLower(filepath.Ext(name))] {
		http.NotFound(w, r)
		return
	}
	path, err := shareImageDerivative(mediaID, original)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	if pathNow, _, err := a.authorizedSharedMediaPath(mediaID, shareID); err != nil || pathNow != original {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	http.ServeFile(w, r, path)
}

func (a *app) shareMediaPoster(w http.ResponseWriter, r *http.Request, shareToken, mediaID string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	var shareID string
	if a.db.QueryRow("SELECT id FROM shares WHERE token=?", shareToken).Scan(&shareID) != nil {
		http.NotFound(w, r)
		return
	}
	path, name, err := a.authorizedSharedMediaPath(mediaID, shareID)
	if err != nil || !videoExtensions[strings.ToLower(filepath.Ext(name))] {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Referrer-Policy", "no-referrer")
	a.serveVideoPoster(w, r, mediaID, path, name, func() bool {
		current, _, err := a.authorizedSharedMediaPath(mediaID, shareID)
		return err == nil && current == path
	})
}

func shareImageDerivative(mediaID, sourcePath string) (string, error) {
	info, err := os.Stat(sourcePath)
	if err != nil || info.Size() <= 0 || info.Size() > 50<<20 {
		return "", errors.New("image source unavailable")
	}
	fingerprint := fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("%s:%d:%d", mediaID, info.Size(), info.ModTime().UnixNano()))))
	dir := filepath.Join(filepath.Dir(sourcePath), ".clara-share")
	output := filepath.Join(dir, fingerprint+".jpg")
	if _, err := os.Stat(output); err == nil {
		return output, nil
	}
	f, err := os.Open(sourcePath)
	if err != nil {
		return "", err
	}
	defer f.Close()
	source, format, err := image.Decode(io.LimitReader(f, 50<<20))
	if err != nil || (format != "jpeg" && format != "png" && format != "gif") {
		return "", errors.New("unsupported share image")
	}
	bounds := source.Bounds()
	if bounds.Dx() < 1 || bounds.Dy() < 1 || bounds.Dx() > 12000 || bounds.Dy() > 12000 || int64(bounds.Dx())*int64(bounds.Dy()) > 50_000_000 {
		return "", errors.New("share image dimensions exceed limit")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	tmp, err := os.CreateTemp(dir, ".share-*.jpg")
	if err != nil {
		return "", err
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
	canvas := image.NewRGBA(bounds)
	draw.Draw(canvas, bounds, &image.Uniform{C: image.White}, image.Point{}, draw.Src)
	draw.Draw(canvas, bounds, source, bounds.Min, draw.Over)
	if err = jpeg.Encode(tmp, canvas, &jpeg.Options{Quality: 86}); err == nil {
		err = tmp.Sync()
	}
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return "", err
	}
	if err := os.Rename(tmpName, output); err != nil {
		if _, statErr := os.Stat(output); statErr == nil {
			return output, nil
		}
		return "", err
	}
	return output, nil
}
func mediaDirectory() string {
	root := os.Getenv("CLARA_DATA")
	if root == "" {
		root = "/data"
	}
	return filepath.Join(root, "media")
}

func (a *app) mediaUploadSessionCreate(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, nil)
		return
	}
	if r.Method != http.MethodPost {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var in struct {
		UploadID string `json:"uploadId"`
		Name     string `json:"name"`
		Size     int64  `json:"size"`
	}
	if !body(r, &in) || in.UploadID == "" || len(in.UploadID) > 180 || in.Name == "" || in.Size < 1 || in.Size > 256<<20 {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "上传会话参数无效"})
		return
	}
	in.Name = filepath.Base(in.Name)
	var existingID, existingName string
	var existingSize int64
	if err := a.db.QueryRow(`SELECT f.id,f.name,f.size FROM media_upload_keys k JOIN media_files f ON f.id=k.media_id WHERE k.upload_id=? AND k.owner_id=?`, in.UploadID, u.ID).Scan(&existingID, &existingName, &existingSize); err == nil {
		jsonOut(w, http.StatusOK, map[string]any{"uploadId": in.UploadID, "offset": existingSize, "size": existingSize, "id": existingID, "name": existingName, "status": "stored"})
		return
	}
	path := filepath.Join(mediaDirectory(), id("upload"))
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	a.uploadMu.Lock()
	defer a.uploadMu.Unlock()
	var name, existingPath string
	var size, offset int64
	err := a.db.QueryRow("SELECT name,path,total_size,uploaded_size FROM media_upload_sessions WHERE upload_id=? AND owner_id=?", in.UploadID, u.ID).Scan(&name, &existingPath, &size, &offset)
	if err == nil {
		if name != in.Name || size != in.Size {
			jsonOut(w, http.StatusConflict, map[string]any{"error": "上传操作 ID 已绑定到其他文件", "offset": offset})
			return
		}
		jsonOut(w, http.StatusOK, map[string]any{"uploadId": in.UploadID, "offset": offset, "size": size, "status": "uploading"})
		return
	}
	if !errors.Is(err, sql.ErrNoRows) {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_RDWR, 0600)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	_ = f.Close()
	if _, err = a.db.Exec("INSERT INTO media_upload_sessions(upload_id,owner_id,name,path,total_size,uploaded_size,created_at,updated_at) VALUES(?,?,?,?,?,0,?,?)", in.UploadID, u.ID, in.Name, path, in.Size, now(), now()); err != nil {
		_ = os.Remove(path)
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	jsonOut(w, http.StatusCreated, map[string]any{"uploadId": in.UploadID, "offset": 0, "size": in.Size, "status": "uploading"})
}

func (a *app) mediaUploadSessions(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, nil)
		return
	}
	uploadID := strings.TrimPrefix(r.URL.Path, "/api/v1/media/uploads/")
	if uploadID == "" || strings.Contains(uploadID, "/") {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	if r.Method == http.MethodGet {
		a.uploadMu.Lock()
		defer a.uploadMu.Unlock()
		var name, path string
		var size, offset int64
		if err := a.db.QueryRow("SELECT name,path,total_size,uploaded_size FROM media_upload_sessions WHERE upload_id=? AND owner_id=?", uploadID, u.ID).Scan(&name, &path, &size, &offset); err == nil {
			if offset == size {
				mediaID, finalizeErr := a.finalizeResumableUpload(uploadID, u.ID, name, path, size)
				if finalizeErr != nil {
					jsonOut(w, http.StatusInternalServerError, nil)
					return
				}
				jsonOut(w, http.StatusOK, map[string]any{"uploadId": uploadID, "id": mediaID, "name": name, "offset": size, "size": size, "status": "stored"})
				return
			}
			jsonOut(w, http.StatusOK, map[string]any{"uploadId": uploadID, "name": name, "offset": offset, "size": size, "status": "uploading"})
			return
		}
		var mediaID, mediaName string
		var mediaSize int64
		if err := a.db.QueryRow(`SELECT f.id,f.name,f.size FROM media_upload_keys k JOIN media_files f ON f.id=k.media_id WHERE k.upload_id=? AND k.owner_id=?`, uploadID, u.ID).Scan(&mediaID, &mediaName, &mediaSize); err == nil {
			jsonOut(w, http.StatusOK, map[string]any{"uploadId": uploadID, "id": mediaID, "name": mediaName, "offset": mediaSize, "size": mediaSize, "status": "stored"})
			return
		}
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	if r.Method != http.MethodPut {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var start, end, total int64
	if _, err := fmt.Sscanf(r.Header.Get("Content-Range"), "bytes %d-%d/%d", &start, &end, &total); err != nil || start < 0 || end < start || total < end+1 || end-start+1 > 8<<20 {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "Content-Range 无效，每块不能超过 8 MiB"})
		return
	}
	chunkSize := end - start + 1
	a.uploadMu.Lock()
	defer a.uploadMu.Unlock()
	var name, path string
	var size, offset int64
	if err := a.db.QueryRow("SELECT name,path,total_size,uploaded_size FROM media_upload_sessions WHERE upload_id=? AND owner_id=?", uploadID, u.ID).Scan(&name, &path, &size, &offset); err != nil {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	if total != size || start != offset || end+1 > size {
		jsonOut(w, http.StatusConflict, map[string]any{"error": "上传偏移不匹配", "expectedOffset": offset})
		return
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if err = f.Truncate(offset); err == nil {
		_, err = f.Seek(offset, io.SeekStart)
	}
	written := int64(0)
	if err == nil {
		written, err = io.CopyN(f, r.Body, chunkSize)
	}
	_ = f.Close()
	if err != nil || written != chunkSize {
		jsonOut(w, http.StatusBadRequest, map[string]any{"error": "上传分块长度不匹配", "expectedOffset": offset})
		return
	}
	offset += written
	if _, err = a.db.Exec("UPDATE media_upload_sessions SET uploaded_size=?,updated_at=? WHERE upload_id=? AND owner_id=?", offset, now(), uploadID, u.ID); err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	if offset < size {
		jsonOut(w, http.StatusAccepted, map[string]any{"uploadId": uploadID, "offset": offset, "size": size, "status": "uploading"})
		return
	}
	mediaID, err := a.finalizeResumableUpload(uploadID, u.ID, name, path, size)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	jsonOut(w, http.StatusCreated, map[string]any{"uploadId": uploadID, "offset": size, "id": mediaID, "ownerId": u.ID, "name": name, "size": size, "status": "stored"})
}

func (a *app) finalizeResumableUpload(uploadID, ownerID, name, path string, size int64) (string, error) {
	var existingID string
	if err := a.db.QueryRow("SELECT media_id FROM media_upload_keys WHERE upload_id=? AND owner_id=?", uploadID, ownerID).Scan(&existingID); err == nil {
		return existingID, nil
	} else if !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	hasher := sha256.New()
	_, err = io.Copy(hasher, file)
	_ = file.Close()
	if err != nil {
		return "", err
	}
	mediaID := id("media")
	contentHash := hex.EncodeToString(hasher.Sum(nil))
	tx, err := a.db.Begin()
	if err != nil {
		return "", err
	}
	if _, err = tx.Exec("INSERT INTO media_files VALUES(?,?,?,?,?,?)", mediaID, ownerID, name, path, size, now()); err == nil {
		_, err = tx.Exec("INSERT INTO media_upload_keys(upload_id,owner_id,media_id,created_at,content_sha256) VALUES(?,?,?,?,?)", uploadID, ownerID, mediaID, now(), contentHash)
	}
	if err == nil {
		_, err = tx.Exec("DELETE FROM media_upload_sessions WHERE upload_id=? AND owner_id=?", uploadID, ownerID)
	}
	if err != nil {
		_ = tx.Rollback()
		return "", err
	}
	if err := tx.Commit(); err != nil {
		return "", err
	}
	return mediaID, nil
}

func (a *app) mediaUpload(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	if r.Method != "POST" {
		jsonOut(w, 405, nil)
		return
	}
	if err := r.ParseMultipartForm(64 << 20); err != nil {
		jsonOut(w, 400, map[string]string{"error": "请使用 multipart/form-data"})
		return
	}
	f, h, err := r.FormFile("file")
	if err != nil {
		jsonOut(w, 400, map[string]string{"error": "缺少 file"})
		return
	}
	defer f.Close()
	uploadID := r.FormValue("uploadId")
	if len(uploadID) > 180 {
		jsonOut(w, 400, map[string]string{"error": "上传操作 ID 过长"})
		return
	}
	contentHash := ""
	if uploadID != "" {
		hasher := sha256.New()
		readSize, hashErr := io.Copy(hasher, io.LimitReader(f, (256<<20)+1))
		if hashErr != nil {
			jsonOut(w, 400, map[string]string{"error": "无法读取上传文件"})
			return
		}
		if readSize > 256<<20 {
			jsonOut(w, 413, map[string]string{"error": "上传文件不能超过 256 MiB"})
			return
		}
		contentHash = fmt.Sprintf("%x", hasher.Sum(nil))
		if _, err = f.Seek(0, io.SeekStart); err != nil {
			jsonOut(w, 400, map[string]string{"error": "无法重置上传文件流"})
			return
		}
		var existingID, existingName, existingHash string
		var existingSize int64
		err = a.db.QueryRow(`SELECT f.id,f.name,f.size,k.content_sha256 FROM media_upload_keys k JOIN media_files f ON f.id=k.media_id WHERE k.upload_id=? AND k.owner_id=?`, uploadID, u.ID).Scan(&existingID, &existingName, &existingSize, &existingHash)
		if err == nil {
			if existingHash != "" && existingHash != contentHash {
				jsonOut(w, 409, map[string]string{"error": "上传操作 ID 已绑定到不同文件内容"})
				return
			}
			jsonOut(w, 200, map[string]any{"id": existingID, "ownerId": u.ID, "name": existingName, "size": existingSize, "status": "stored"})
			return
		}
		if !errors.Is(err, sql.ErrNoRows) {
			jsonOut(w, 500, nil)
			return
		}
	}
	mediaDir := os.Getenv("CLARA_DATA")
	if mediaDir == "" {
		mediaDir = "/data"
	}
	mediaDir += "/media"
	_ = os.MkdirAll(mediaDir, 0755)
	name := filepath.Base(h.Filename)
	key := id("media")
	path := filepath.Join(mediaDir, key)
	dst, err := os.Create(path)
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	n, err := io.Copy(dst, io.LimitReader(f, (256<<20)+1))
	_ = dst.Close()
	if err != nil {
		_ = os.Remove(path)
		jsonOut(w, 500, nil)
		return
	}
	if n > 256<<20 {
		_ = os.Remove(path)
		jsonOut(w, 413, map[string]string{"error": "上传文件不能超过 256 MiB"})
		return
	}
	if uploadID == "" {
		_, err = a.db.Exec("INSERT INTO media_files VALUES(?,?,?,?,?,?)", key, u.ID, name, path, n, now())
	} else {
		var tx *sql.Tx
		tx, err = a.db.Begin()
		if err == nil {
			_, err = tx.Exec("INSERT INTO media_files VALUES(?,?,?,?,?,?)", key, u.ID, name, path, n, now())
		}
		if err == nil {
			_, err = tx.Exec("INSERT INTO media_upload_keys(upload_id,owner_id,media_id,created_at,content_sha256) VALUES(?,?,?,?,?)", uploadID, u.ID, key, now(), contentHash)
		}
		if err == nil {
			err = tx.Commit()
		} else if tx != nil {
			_ = tx.Rollback()
		}
	}
	if err != nil {
		_ = os.Remove(path)
		if uploadID != "" {
			var existingID, existingName, existingHash string
			var existingSize int64
			if lookupErr := a.db.QueryRow(`SELECT f.id,f.name,f.size,k.content_sha256 FROM media_upload_keys k JOIN media_files f ON f.id=k.media_id WHERE k.upload_id=? AND k.owner_id=?`, uploadID, u.ID).Scan(&existingID, &existingName, &existingSize, &existingHash); lookupErr == nil {
				if existingHash != "" && existingHash != contentHash {
					jsonOut(w, 409, map[string]string{"error": "上传操作 ID 已绑定到不同文件内容"})
					return
				}
				jsonOut(w, 200, map[string]any{"id": existingID, "ownerId": u.ID, "name": existingName, "size": existingSize, "status": "stored"})
				return
			}
		}
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 201, map[string]any{"id": key, "ownerId": u.ID, "name": name, "size": n, "status": "stored"})
}

func (a *app) mediaRead(w http.ResponseWriter, r *http.Request) {
	relative := strings.TrimPrefix(r.URL.Path, "/api/v1/media/")
	parts := strings.Split(relative, "/")
	if len(parts) == 2 && parts[1] == "playback" {
		a.mediaPlayback(w, r, parts[0])
		return
	}
	if len(parts) >= 3 && parts[1] == "hls" {
		a.mediaHLSAsset(w, r, parts[0], strings.Join(parts[2:], "/"), "")
		return
	}
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, 401, nil)
		return
	}
	mediaID := relative
	poster := len(parts) == 2 && parts[1] == "poster"
	thumbnail := len(parts) == 2 && parts[1] == "thumbnail"
	if poster || thumbnail {
		mediaID = parts[0]
	}
	path, name, err := a.authorizedMediaFile(r.Context(), mediaID, u.ID)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	ext := strings.ToLower(filepath.Ext(name))
	if poster || (thumbnail && videoExtensions[ext]) {
		a.serveVideoPoster(w, r, mediaID, path, name, nil)
		return
	}
	if thumbnail && imageThumbnailExtensions[ext] {
		a.serveImageThumbnail(w, r, mediaID, path, name)
		return
	}
	serveMediaOriginal(w, r, path, name)
}

func serveMediaOriginal(w http.ResponseWriter, r *http.Request, path, name string) {
	file, err := os.Open(path)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() {
		http.NotFound(w, r)
		return
	}
	var header [512]byte
	n, err := file.ReadAt(header[:], 0)
	if err != nil && err != io.EOF {
		http.Error(w, "无法读取媒体", http.StatusInternalServerError)
		return
	}
	detected := http.DetectContentType(header[:n])
	declared := davMediaTypes[strings.ToLower(filepath.Ext(name))]
	mediaType := "application/octet-stream"
	download := r.URL.Query().Get("download") == "1"
	if declared != "" && (download || matchesInlineMedia(header[:n], detected, declared)) {
		mediaType = declared
	}
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("Content-Type", mediaType)
	if mediaType == "application/octet-stream" || download {
		w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": filepath.Base(name)}))
	}
	http.ServeContent(w, r, name, info.ModTime(), file)
}

func matchesInlineMedia(header []byte, detected, declared string) bool {
	if detected == declared {
		return true
	}
	// The HTTP sniffer does not recognize all supported container signatures.
	if detected != "application/octet-stream" && detected != "video/mp4" && detected != "video/webm" {
		return false
	}
	if len(header) >= 12 && string(header[4:8]) == "ftyp" {
		brand := string(header[8:12])
		switch declared {
		case "video/quicktime":
			return brand == "qt  " || detected == "video/mp4"
		case "video/3gpp":
			return strings.HasPrefix(brand, "3gp")
		case "image/avif":
			return brand == "avif" || brand == "avis"
		case "image/heic", "image/heif":
			return brand == "heic" || brand == "heix" || brand == "mif1" || brand == "msf1"
		}
	}
	switch declared {
	case "video/x-matroska":
		return detected == "video/webm"
	case "video/x-msvideo":
		return len(header) >= 12 && string(header[:4]) == "RIFF" && string(header[8:12]) == "AVI "
	case "video/mpeg":
		return len(header) >= 4 && string(header[:3]) == "\x00\x00\x01" &&
			(header[3] == 0xba || header[3] == 0xb3)
	case "video/mp2t":
		return (len(header) > 376 && header[0] == 0x47 && header[188] == 0x47 && header[376] == 0x47) ||
			(len(header) > 388 && header[4] == 0x47 && header[196] == 0x47 && header[388] == 0x47)
	case "image/tiff":
		return len(header) >= 4 && (string(header[:4]) == "II*\x00" || string(header[:4]) == "MM\x00*")
	}
	return false
}
func (a *app) authorizedMediaFile(ctx context.Context, mediaID, userID string) (string, string, error) {
	var path, name string
	err := a.db.QueryRowContext(ctx, `SELECT f.path,f.name FROM media_files f WHERE f.id=? AND (
		f.owner_id=? OR EXISTS (
			SELECT 1 FROM capsule_media cm
			JOIN capsules c ON c.id=cm.capsule_id
			JOIN capsule_sync_state s ON s.capsule_id=c.id
			JOIN members m ON m.timeline_id=c.timeline_id
			WHERE cm.media_id=f.id AND m.user_id=?
			AND (s.deleted_at IS NULL OR m.role='owner' OR c.author_id=m.user_id)
			AND (c.visibility<>'private' OR c.author_id=?)
		) OR EXISTS (
			SELECT 1 FROM comment_media xm
			JOIN comments xc ON xc.id=xm.comment_id
			JOIN capsules c ON c.id=xc.capsule_id
			JOIN capsule_sync_state s ON s.capsule_id=c.id
			JOIN members m ON m.timeline_id=c.timeline_id
			WHERE xm.media_id=f.id AND m.user_id=? AND s.deleted_at IS NULL
			AND (c.visibility<>'private' OR c.author_id=?)
		)
	)`, mediaID, userID, userID, userID, userID, userID).Scan(&path, &name)
	return path, name, err
}

func cors(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Headers", "Authorization,Content-Type,X-Clara-CSRF")
		w.Header().Set("Access-Control-Allow-Methods", "GET,POST,PUT,PATCH,DELETE,OPTIONS")
		if r.Method == "OPTIONS" {
			w.WriteHeader(204)
			return
		}
		publicAuthRoute := r.URL.Path == "/api/v1/auth/setup" || r.URL.Path == "/api/v1/auth/login" || r.URL.Path == "/api/v1/auth/captcha/verify"
		if !publicAuthRoute && (r.Method == http.MethodPost || r.Method == http.MethodPut || r.Method == http.MethodPatch || r.Method == http.MethodDelete) {
			if _, err := r.Cookie("clara_session"); err == nil {
				csrfCookie, cookieErr := r.Cookie("clara_csrf")
				if cookieErr != nil || subtle.ConstantTimeCompare([]byte(csrfCookie.Value), []byte(r.Header.Get("X-Clara-CSRF"))) != 1 {
					jsonOut(w, http.StatusForbidden, map[string]string{"error": "csrf_invalid"})
					return
				}
			}
		}
		next.ServeHTTP(w, r)
	})
}
