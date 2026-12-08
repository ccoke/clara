package main

import (
	"archive/tar"
	"compress/gzip"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type backupManifest struct {
	ID        string            `json:"id"`
	CreatedAt int64             `json:"createdAt"`
	Files     map[string]string `json:"files"`
}

func (a *app) adminSystemStatus(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.requireInstanceAdmin(w, r); !ok {
		return
	}
	if r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	root := dataDirectory()
	var fs syscall.Statfs_t
	storage := map[string]any{"available": false, "path": root}
	if err := syscall.Statfs(root, &fs); err == nil {
		storage = map[string]any{
			"available":  true,
			"path":       root,
			"totalBytes": fs.Blocks * uint64(fs.Bsize),
			"freeBytes":  fs.Bavail * uint64(fs.Bsize),
			"usedBytes":  (fs.Blocks - fs.Bfree) * uint64(fs.Bsize),
		}
	}
	devices := visibleGPUDevices("/dev")
	encoderMessage := "HLS 转码配置为 CPU 编码。"
	if hlsPrefersVAAPI() {
		encoderMessage = "HLS 转码优先使用 GPU（VA-API），硬件编码失败时自动回退到 CPU。"
	}
	jsonOut(w, http.StatusOK, map[string]any{
		"storage":   storage,
		"gpu":       map[string]any{"available": len(devices) > 0, "devices": devices, "message": encoderMessage},
		"checkedAt": now(),
	})
}

func visibleGPUDevices(root string) []string {
	devices := []string{}
	addDevice := func(path string) {
		if info, err := os.Stat(path); err == nil && info.Mode()&os.ModeCharDevice != 0 {
			devices = append(devices, path)
		}
	}
	for _, prefix := range []string{"dri/renderD", "nvidia"} {
		pathPrefix := filepath.Join(root, prefix)
		matches, _ := filepath.Glob(pathPrefix + "[0-9]*")
		for _, path := range matches {
			if _, err := strconv.ParseUint(strings.TrimPrefix(path, pathPrefix), 10, 32); err == nil {
				addDevice(path)
			}
		}
	}
	addDevice(filepath.Join(root, "kfd"))
	return devices
}

func (a *app) adminBackups(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.requireInstanceAdmin(w, r); !ok {
		return
	}
	switch r.Method {
	case http.MethodGet:
		rows, err := a.db.Query("SELECT id,size,sha256,created_at,status,copy_status FROM admin_backups ORDER BY created_at DESC")
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		defer rows.Close()
		items := []map[string]any{}
		for rows.Next() {
			var item struct {
				ID         string `json:"id"`
				Size       int64  `json:"size"`
				SHA256     string `json:"sha256"`
				CreatedAt  int64  `json:"createdAt"`
				Status     string `json:"status"`
				CopyStatus string `json:"copyStatus"`
			}
			if rows.Scan(&item.ID, &item.Size, &item.SHA256, &item.CreatedAt, &item.Status, &item.CopyStatus) == nil {
				items = append(items, map[string]any{"id": item.ID, "size": item.Size, "sha256": item.SHA256, "createdAt": item.CreatedAt, "status": item.Status, "copyStatus": item.CopyStatus})
			}
		}
		jsonOut(w, http.StatusOK, map[string]any{"items": items})
	case http.MethodPost:
		item, err := a.createBackup()
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, map[string]string{"error": "备份创建失败：" + err.Error()})
			return
		}
		jsonOut(w, http.StatusCreated, item)
	default:
		jsonOut(w, http.StatusMethodNotAllowed, nil)
	}
}

func (a *app) adminBackupActions(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.requireInstanceAdmin(w, r); !ok {
		return
	}
	parts := strings.Split(strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/admin/backups/"), "/"), "/")
	if len(parts) != 2 || parts[0] == "" {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	var path, sha string
	if err := a.db.QueryRow("SELECT path,sha256 FROM admin_backups WHERE id=?", parts[0]).Scan(&path, &sha); err != nil {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	switch {
	case parts[1] == "download" && r.Method == http.MethodGet:
		file, err := os.Open(path)
		if err != nil {
			jsonOut(w, http.StatusNotFound, nil)
			return
		}
		defer file.Close()
		w.Header().Set("Content-Type", "application/gzip")
		w.Header().Set("Content-Disposition", "attachment; filename=clara-backup-"+parts[0]+".tar.gz")
		http.ServeContent(w, r, filepath.Base(path), time.Time{}, file)
	case parts[1] == "verify" && r.Method == http.MethodPost:
		manifest, err := verifyBackup(path, sha)
		if err != nil {
			jsonOut(w, http.StatusUnprocessableEntity, map[string]string{"error": err.Error()})
			return
		}
		jsonOut(w, http.StatusOK, map[string]any{"valid": true, "manifest": manifest})
	default:
		jsonOut(w, http.StatusMethodNotAllowed, nil)
	}
}

func (a *app) requireInstanceAdmin(w http.ResponseWriter, r *http.Request) (user, bool) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, map[string]string{"error": "未登录"})
		return user{}, false
	}
	if u.Role != "administrator" {
		jsonOut(w, http.StatusForbidden, map[string]string{"error": "需要实例管理员权限"})
		return user{}, false
	}
	return u, true
}

func dataDirectory() string {
	if root := os.Getenv("CLARA_DATA"); root != "" {
		return root
	}
	return "/data"
}

func (a *app) createBackup() (map[string]any, error) {
	a.backupMu.Lock()
	defer a.backupMu.Unlock()
	return a.createBackupLocked()
}

func (a *app) createBackupLocked() (map[string]any, error) {
	root := dataDirectory()
	id := id("backup")
	dir := filepath.Join(root, "backups")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	snapshot := filepath.Join(dir, id+".db")
	quoted := strings.ReplaceAll(snapshot, "'", "''")
	if _, err := a.db.Exec("VACUUM INTO '" + quoted + "'"); err != nil {
		return nil, err
	}
	defer os.Remove(snapshot)
	snapshotDB, err := sql.Open("sqlite", snapshot)
	if err != nil {
		return nil, err
	}
	var snapshotCheck string
	err = snapshotDB.QueryRow("PRAGMA quick_check").Scan(&snapshotCheck)
	closeErr := snapshotDB.Close()
	if err != nil {
		return nil, err
	}
	if closeErr != nil {
		return nil, closeErr
	}
	if snapshotCheck != "ok" {
		return nil, fmt.Errorf("数据库快照完整性检查失败：%s", snapshotCheck)
	}
	archive := filepath.Join(dir, id+".tar.gz")
	out, err := os.OpenFile(archive, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return nil, err
	}
	hasher := sha256.New()
	gz := gzip.NewWriter(io.MultiWriter(out, hasher))
	tw := tar.NewWriter(gz)
	manifest := backupManifest{ID: id, CreatedAt: now(), Files: map[string]string{}}
	addFile := func(name, path string) error {
		file, err := os.Open(path)
		if err != nil {
			return err
		}
		defer file.Close()
		info, err := file.Stat()
		if err != nil {
			return err
		}
		fileHash := sha256.New()
		if _, err = io.Copy(fileHash, file); err != nil {
			return err
		}
		manifest.Files[name] = hex.EncodeToString(fileHash.Sum(nil))
		if _, err = file.Seek(0, io.SeekStart); err != nil {
			return err
		}
		if err = tw.WriteHeader(&tar.Header{Name: name, Mode: 0600, Size: info.Size(), ModTime: info.ModTime(), Typeflag: tar.TypeReg}); err != nil {
			return err
		}
		_, err = io.Copy(tw, file)
		return err
	}
	if err = addFile("clara.db", snapshot); err == nil {
		keyPath := filepath.Join(root, "integration.key")
		if _, statErr := os.Stat(keyPath); statErr == nil {
			err = addFile("integration.key", keyPath)
		} else if !errors.Is(statErr, os.ErrNotExist) {
			err = statErr
		}
	}
	mediaRoot := filepath.Join(root, "media")
	if err == nil {
		err = filepath.WalkDir(mediaRoot, func(path string, entry os.DirEntry, walkErr error) error {
			if walkErr != nil || entry.Type()&os.ModeSymlink != 0 {
				return walkErr
			}
			if entry.IsDir() {
				return nil
			}
			rel, relErr := filepath.Rel(mediaRoot, path)
			if relErr != nil {
				return relErr
			}
			return addFile(filepath.ToSlash(filepath.Join("media", rel)), path)
		})
		if errors.Is(err, os.ErrNotExist) {
			err = nil
		}
	}
	if err == nil {
		var raw []byte
		raw, err = json.Marshal(manifest)
		if err == nil {
			err = tw.WriteHeader(&tar.Header{Name: "manifest.json", Mode: 0600, Size: int64(len(raw)), ModTime: time.Now(), Typeflag: tar.TypeReg})
			if err == nil {
				_, err = tw.Write(raw)
			}
		}
	}
	if closeErr := tw.Close(); err == nil {
		err = closeErr
	}
	if closeErr := gz.Close(); err == nil {
		err = closeErr
	}
	if syncErr := out.Sync(); err == nil {
		err = syncErr
	}
	if closeErr := out.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		_ = os.Remove(archive)
		return nil, err
	}
	info, err := os.Stat(archive)
	if err != nil {
		return nil, err
	}
	digest := hex.EncodeToString(hasher.Sum(nil))
	if _, err = verifyBackup(archive, digest); err != nil {
		_ = os.Remove(archive)
		return nil, fmt.Errorf("备份归档校验失败：%w", err)
	}
	copyStatus := "not_configured"
	if copyDir := strings.TrimSpace(os.Getenv("CLARA_BACKUP_COPY_DIR")); copyDir != "" {
		if err = copyBackupToDevice(archive, root, copyDir, id+".tar.gz", digest); err != nil {
			copyStatus = "failed"
			log.Printf("backup copy failed id=%s: %v", id, err)
		} else {
			copyStatus = "verified"
		}
	}
	if _, err = a.db.Exec("INSERT INTO admin_backups(id,path,size,sha256,created_at,status,copy_status) VALUES(?,?,?,?,?,'ready',?)", id, archive, info.Size(), digest, manifest.CreatedAt, copyStatus); err != nil {
		_ = os.Remove(archive)
		return nil, err
	}
	if err = a.pruneBackupsLocked(backupRetention()); err != nil {
		log.Printf("backup retention cleanup failed: %v", err)
	}
	return map[string]any{"id": id, "size": info.Size(), "sha256": digest, "createdAt": manifest.CreatedAt, "status": "ready", "copyStatus": copyStatus}, nil
}

func copyBackupToDevice(source, dataRoot, destinationDir, filename, expectedSHA string) error {
	if err := os.MkdirAll(destinationDir, 0700); err != nil {
		return err
	}
	destination, err := validateBackupCopyDir(dataRoot, destinationDir)
	if err != nil {
		return err
	}
	temp, err := os.CreateTemp(destination, ".clara-backup-*.partial")
	if err != nil {
		return err
	}
	tempName := temp.Name()
	defer os.Remove(tempName)
	if err = temp.Chmod(0600); err != nil {
		_ = temp.Close()
		return err
	}
	input, err := os.Open(source)
	if err != nil {
		_ = temp.Close()
		return err
	}
	hash := sha256.New()
	_, copyErr := io.Copy(io.MultiWriter(temp, hash), input)
	inputErr := input.Close()
	if copyErr == nil {
		copyErr = inputErr
	}
	if copyErr == nil {
		copyErr = temp.Sync()
	}
	closeErr := temp.Close()
	if copyErr == nil {
		copyErr = closeErr
	}
	if copyErr != nil {
		return copyErr
	}
	if hex.EncodeToString(hash.Sum(nil)) != expectedSHA {
		return fmt.Errorf("异设备副本摘要校验失败")
	}
	finalPath := filepath.Join(destination, filename)
	if err = os.Rename(tempName, finalPath); err != nil {
		return err
	}
	dir, err := os.Open(destination)
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

func validateBackupCopyDir(dataRoot, destinationDir string) (string, error) {
	root, err := filepath.EvalSymlinks(dataRoot)
	if err != nil {
		return "", err
	}
	destination, err := filepath.EvalSymlinks(destinationDir)
	if err != nil {
		return "", err
	}
	rel, err := filepath.Rel(root, destination)
	if err != nil || rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))) {
		return "", fmt.Errorf("备份副本目录必须位于数据目录之外")
	}
	rootInfo, err := os.Stat(root)
	if err != nil {
		return "", err
	}
	destinationInfo, err := os.Stat(destination)
	if err != nil {
		return "", err
	}
	rootStat, rootOK := rootInfo.Sys().(*syscall.Stat_t)
	destinationStat, destinationOK := destinationInfo.Sys().(*syscall.Stat_t)
	if !rootOK || !destinationOK || rootStat.Dev == destinationStat.Dev {
		return "", fmt.Errorf("备份副本目录与数据目录不在不同文件系统")
	}
	return destination, nil
}

func backupRetention() int {
	keep := 7
	if raw := strings.TrimSpace(os.Getenv("CLARA_BACKUP_RETENTION")); raw != "" {
		if configured, err := strconv.Atoi(raw); err == nil && configured > 0 {
			keep = configured
		} else {
			log.Printf("invalid CLARA_BACKUP_RETENTION=%q; using 7", raw)
		}
	}
	return keep
}

type retainedBackup struct {
	id         string
	path       string
	copyStatus string
}

func (a *app) pruneBackupsLocked(keep int) error {
	rows, err := a.db.Query("SELECT id,path,copy_status FROM admin_backups WHERE status='ready' ORDER BY created_at DESC")
	if err != nil {
		return err
	}
	var backups []retainedBackup
	for rows.Next() {
		var item retainedBackup
		if err := rows.Scan(&item.id, &item.path, &item.copyStatus); err != nil {
			_ = rows.Close()
			return err
		}
		backups = append(backups, item)
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	if err := rows.Close(); err != nil {
		return err
	}
	dataRoot := dataDirectory()
	copyDir := strings.TrimSpace(os.Getenv("CLARA_BACKUP_COPY_DIR"))
	var copyRoot string
	if copyDir != "" {
		copyRoot, err = validateBackupCopyDir(dataRoot, copyDir)
		if err != nil {
			return fmt.Errorf("invalid backup copy destination: %w", err)
		}
	}
	for index, item := range backups {
		if index < keep || (copyDir != "" && item.copyStatus != "verified") {
			continue
		}
		if filepath.Base(item.id) != item.id {
			return fmt.Errorf("invalid backup id %q", item.id)
		}
		archive, err := safeBackupArchivePath(dataRoot, item.path)
		if err != nil {
			return err
		}
		if copyDir != "" {
			if err := removeRegularFile(filepath.Join(copyRoot, item.id+".tar.gz")); err != nil {
				return err
			}
		}
		if err := removeRegularFile(archive); err != nil {
			return err
		}
		if _, err := a.db.Exec("DELETE FROM admin_backups WHERE id=?", item.id); err != nil {
			return err
		}
	}
	return nil
}

func safeBackupArchivePath(dataRoot, archive string) (string, error) {
	backupRoot, err := filepath.Abs(filepath.Join(dataRoot, "backups"))
	if err != nil {
		return "", err
	}
	archivePath, err := filepath.Abs(archive)
	if err != nil {
		return "", err
	}
	rel, err := filepath.Rel(backupRoot, archivePath)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("backup path is outside backup directory")
	}
	return archivePath, nil
}

func removeRegularFile(path string) error {
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("refusing to remove non-regular backup path")
	}
	return os.Remove(path)
}

func verifyBackup(path, expectedSHA string) (backupManifest, error) {
	var manifest backupManifest
	f, err := os.Open(path)
	if err != nil {
		return manifest, err
	}
	defer f.Close()
	h := sha256.New()
	reader, err := gzip.NewReader(io.TeeReader(f, h))
	if err != nil {
		return manifest, err
	}
	tr := tar.NewReader(reader)
	seen := map[string]bool{}
	fileHashes := map[string]string{}
	var manifestBytes []byte
	for {
		header, readErr := tr.Next()
		if errors.Is(readErr, io.EOF) {
			break
		}
		if readErr != nil {
			return manifest, readErr
		}
		clean := filepath.Clean(header.Name)
		if filepath.IsAbs(header.Name) || clean == ".." || strings.HasPrefix(clean, ".."+string(filepath.Separator)) {
			return manifest, fmt.Errorf("备份包含不安全路径")
		}
		if seen[clean] || header.Typeflag != tar.TypeReg {
			return manifest, fmt.Errorf("备份条目重复或类型不受支持")
		}
		seen[clean] = true
		if clean == "manifest.json" {
			manifestBytes, err = io.ReadAll(io.LimitReader(tr, 1<<20))
		} else {
			fileHash := sha256.New()
			if _, err = io.Copy(fileHash, tr); err != nil {
				return manifest, err
			}
			fileHashes[clean] = hex.EncodeToString(fileHash.Sum(nil))
		}
		if err != nil {
			return manifest, err
		}
	}
	if err = reader.Close(); err != nil {
		return manifest, err
	}
	if hex.EncodeToString(h.Sum(nil)) != expectedSHA {
		return manifest, fmt.Errorf("备份压缩包摘要不匹配")
	}
	if len(manifestBytes) == 0 || json.Unmarshal(manifestBytes, &manifest) != nil || !seen["clara.db"] {
		return manifest, fmt.Errorf("备份清单或数据库快照缺失")
	}
	for name, digest := range manifest.Files {
		if fileHashes[name] != digest {
			return manifest, fmt.Errorf("备份文件摘要不匹配：%s", name)
		}
	}
	if len(manifest.Files) != len(fileHashes) {
		return manifest, fmt.Errorf("备份清单与文件列表不一致")
	}
	return manifest, nil
}
