package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"mime"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const playbackTokenTTL = 30 * time.Minute
const hlsPresetVersion = "hls-v3"

type playbackClaims struct {
	MediaID string `json:"m"`
	UserID  string `json:"u"`
	ShareID string `json:"s,omitempty"`
	Expires int64  `json:"e"`
	Version string `json:"v,omitempty"`
}

type playbackStatus struct {
	Status       string `json:"status"`
	MediaURL     string `json:"mediaUrl,omitempty"`
	Token        string `json:"token,omitempty"`
	ExpiresAt    int64  `json:"expiresAt,omitempty"`
	Error        string `json:"error,omitempty"`
	MediaVersion string `json:"mediaVersion,omitempty"`
}

func (a *app) mediaPlayback(w http.ResponseWriter, r *http.Request, mediaID string) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, map[string]string{"error": "需要登录"})
		return
	}
	if r.Method != http.MethodPost && r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	_, _, source, err := a.authorizedVideoPath(mediaID, u.ID)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	record, err := a.loadPlaybackHLS(mediaID, source, r.Method == http.MethodPost)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, map[string]string{"error": "无法读取视频处理状态"})
		return
	}
	result := playbackStatus{Status: record.status, Error: record.message}
	if record.status == "ready" {
		token, expires, err := a.newPlaybackToken(mediaID, u.ID, record.version)
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		result.MediaURL = fmt.Sprintf("/api/v1/media/%s/hls/master.m3u8?token=%s", mediaID, token)
		result.Token = token
		result.ExpiresAt = expires
		result.MediaVersion = record.version
	}
	writePlaybackStatus(w, result)
}

func (a *app) shareMediaPlayback(w http.ResponseWriter, r *http.Request, shareToken, mediaID string) {
	if r.Method != http.MethodPost && r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var shareID string
	if a.db.QueryRow("SELECT id FROM shares WHERE token=? AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at>?)", shareToken, now()).Scan(&shareID) != nil {
		http.NotFound(w, r)
		return
	}
	_, _, source, err := a.authorizedSharedVideoPath(mediaID, shareID)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	record, err := a.loadPlaybackHLS(mediaID, source, r.Method == http.MethodPost)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	result := playbackStatus{Status: record.status, Error: record.message}
	if record.status == "ready" {
		token, expires, err := a.newSharePlaybackToken(mediaID, shareID, record.version)
		if err != nil {
			jsonOut(w, http.StatusInternalServerError, nil)
			return
		}
		result.MediaURL = fmt.Sprintf("/api/v1/media/%s/hls/master.m3u8?token=%s", mediaID, token)
		result.Token = token
		result.ExpiresAt = expires
	}
	writePlaybackStatus(w, result)
}

func writePlaybackStatus(w http.ResponseWriter, result playbackStatus) {
	w.Header().Set("Cache-Control", "private, no-store")
	code := http.StatusOK
	if result.Status == "queued" || result.Status == "processing" {
		code = http.StatusAccepted
		w.Header().Set("Retry-After", "2")
	}
	jsonOut(w, code, result)
}

type hlsRecord struct {
	fingerprint string
	status      string
	message     string
	output      string
	version     string
}

func (a *app) hlsRecord(mediaID string) (hlsRecord, error) {
	var record hlsRecord
	err := a.db.QueryRow(`SELECT source_fingerprint,status,error_message,output_path,rendition_version
		FROM video_hls WHERE media_id=?`, mediaID).
		Scan(&record.fingerprint, &record.status, &record.message, &record.output, &record.version)
	return record, err
}

func (a *app) loadPlaybackHLS(mediaID string, source hlsSource, prepare bool) (hlsRecord, error) {
	record, err := a.hlsRecord(mediaID)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return hlsRecord{}, err
	}
	if err == nil && record.fingerprint != source.fingerprint && record.status == "ready" {
		if err = a.adoptLegacyHLS(mediaID, source, record); err != nil {
			return hlsRecord{}, err
		}
		record, err = a.hlsRecord(mediaID)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return hlsRecord{}, err
		}
	}
	if prepare {
		if record.status == "ready" && record.fingerprint == source.fingerprint {
			if record.version != "" && hasHLSMaster(record.output) {
				return record, nil
			}
			if _, err = a.db.Exec(`UPDATE video_hls SET status='failed'
				WHERE media_id=? AND rendition_version=? AND status='ready'`, mediaID, record.version); err != nil {
				return hlsRecord{}, err
			}
		}
		if err = a.queueHLS(mediaID, source.fingerprint); err != nil {
			return hlsRecord{}, err
		}
		record, err = a.hlsRecord(mediaID)
	}
	if err == nil && record.fingerprint != source.fingerprint {
		return hlsRecord{}, sql.ErrNoRows
	}
	return record, err
}

func (a *app) authorizedVideoPath(mediaID, userID string) (path, name string, source hlsSource, err error) {
	err = a.db.QueryRow(`SELECT f.path,f.name FROM media_files f
		WHERE f.id=? AND EXISTS (
			SELECT 1 FROM capsule_media cm
			JOIN capsules c ON c.id=cm.capsule_id
			JOIN capsule_sync_state s ON s.capsule_id=c.id
			JOIN members m ON m.timeline_id=c.timeline_id
			WHERE cm.media_id=f.id AND m.user_id=?
			AND (s.deleted_at IS NULL OR m.role='owner' OR c.author_id=m.user_id)
			AND (c.visibility<>'private' OR c.author_id=?)
		)`, mediaID, userID, userID).Scan(&path, &name)
	if err != nil {
		return "", "", hlsSource{}, err
	}
	if !videoExtensions[strings.ToLower(filepath.Ext(name))] {
		return "", "", hlsSource{}, errors.New("media is not a supported video")
	}
	source, err = a.hlsSource(path)
	return path, name, source, err
}

func (a *app) authorizedSharedVideoPath(mediaID, shareID string) (path, name string, source hlsSource, err error) {
	path, name, err = a.authorizedSharedMediaPath(mediaID, shareID)
	if err != nil {
		return "", "", hlsSource{}, err
	}
	if !videoExtensions[strings.ToLower(filepath.Ext(name))] {
		return "", "", hlsSource{}, errors.New("media is not a supported video")
	}
	source, err = a.hlsSource(path)
	return path, name, source, err
}

func (a *app) authorizedSharedMediaPath(mediaID, shareID string) (path, name string, err error) {
	err = a.db.QueryRow(`SELECT f.path,f.name FROM media_files f
		JOIN share_visible_media v ON v.media_id=f.id
		JOIN shares sh ON sh.id=v.share_id
		WHERE f.id=? AND sh.id=? AND sh.revoked_at IS NULL AND (sh.expires_at IS NULL OR sh.expires_at>?)`, mediaID, shareID, now()).Scan(&path, &name)
	return path, name, err
}

var videoExtensions = map[string]bool{
	".mp4": true, ".m4v": true, ".mov": true, ".mkv": true,
	".webm": true, ".avi": true, ".3gp": true, ".mpeg": true,
	".mpg": true, ".mts": true, ".m2ts": true,
}

func (a *app) queueHLS(mediaID, fingerprint string) error {
	_, err := a.db.Exec(`INSERT INTO video_hls(media_id,source_fingerprint,status,error_message,updated_at)
		VALUES(?,?,'queued','',?) ON CONFLICT(media_id) DO UPDATE SET
		source_fingerprint=excluded.source_fingerprint,status='queued',error_message='',
		output_path='',rendition_version='',updated_at=excluded.updated_at
		WHERE video_hls.source_fingerprint<>excluded.source_fingerprint OR video_hls.status='failed'`, mediaID, fingerprint, now())
	if err != nil {
		return err
	}
	var status, storedFingerprint string
	if err := a.db.QueryRow("SELECT status,source_fingerprint FROM video_hls WHERE media_id=?", mediaID).Scan(&status, &storedFingerprint); err != nil {
		return err
	}
	if storedFingerprint != fingerprint || status == "ready" || status == "processing" {
		return nil
	}
	a.startHLSJob(mediaID, fingerprint)
	return nil
}

func (a *app) startHLSJob(mediaID, fingerprint string) {
	a.hlsMu.Lock()
	if a.hlsRunning == nil {
		a.hlsRunning = map[string]bool{}
	}
	if !a.hlsRunning[mediaID] {
		a.hlsRunning[mediaID] = true
		go a.processHLS(mediaID, fingerprint)
	}
	a.hlsMu.Unlock()
}

func (a *app) recoverHLSJobs() error {
	if _, err := a.db.Exec("UPDATE video_hls SET status='queued',error_message='' WHERE status='processing'"); err != nil {
		return err
	}
	rows, err := a.db.Query(`SELECT h.media_id,h.source_fingerprint,COALESCE(m.path,'')
		FROM video_hls h LEFT JOIN media_files m ON m.id=h.media_id WHERE h.status='queued'`)
	if err != nil {
		return err
	}
	defer rows.Close()
	type job struct{ id, fingerprint, path string }
	var jobs []job
	for rows.Next() {
		var item job
		if err := rows.Scan(&item.id, &item.fingerprint, &item.path); err != nil {
			return err
		}
		jobs = append(jobs, item)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for _, item := range jobs {
		source, err := a.hlsSource(item.path)
		if err != nil {
			a.finishHLS(item.id, item.fingerprint, "failed", "原始视频不存在或不可读取", "")
			continue
		}
		if err := a.queueHLS(item.id, source.fingerprint); err != nil {
			return err
		}
	}
	return nil
}

func (a *app) processHLS(mediaID, fingerprint string) {
	defer func() {
		a.hlsMu.Lock()
		delete(a.hlsRunning, mediaID)
		a.hlsMu.Unlock()
		// A source replacement can enqueue a different version while this job is running.
		record, err := a.hlsRecord(mediaID)
		if err == nil && record.status == "queued" && record.fingerprint != fingerprint {
			a.startHLSJob(mediaID, record.fingerprint)
		}
	}()
	res, err := a.db.Exec("UPDATE video_hls SET status='processing',error_message='',updated_at=? WHERE media_id=? AND source_fingerprint=? AND status='queued'", now(), mediaID, fingerprint)
	if err != nil {
		return
	}
	changed, _ := res.RowsAffected()
	if changed == 0 {
		return
	}
	var source string
	if err = a.db.QueryRow("SELECT path FROM media_files WHERE id=?", mediaID).Scan(&source); err != nil {
		a.finishHLS(mediaID, fingerprint, "failed", "原始视频不存在", "")
		return
	}
	before, err := a.hlsSource(source)
	if err != nil || before.fingerprint != fingerprint {
		a.finishHLS(mediaID, fingerprint, "failed", "原始视频在处理前发生变化", "")
		return
	}
	if err = a.transcodeHLS(mediaID, fingerprint, source); err != nil {
		msg := err.Error()
		if len(msg) > 500 {
			msg = msg[:500]
		}
		a.finishHLS(mediaID, fingerprint, "failed", msg, "")
		return
	}
	dataDir := os.Getenv("CLARA_DATA")
	if dataDir == "" {
		dataDir = "/data"
	}
	output := filepath.Join(dataDir, "derivatives", "hls", mediaID, fingerprintDir(fingerprint))
	after, err := a.hlsSource(source)
	if err != nil || after.fingerprint != fingerprint || !sameHLSSourceState(before.info, after.info) {
		_ = os.RemoveAll(output)
		a.finishHLS(mediaID, fingerprint, "failed", "原始视频在处理期间发生变化", "")
		return
	}
	a.finishHLS(mediaID, fingerprint, "ready", "", output)
}

func (a *app) transcodeHLS(mediaID, fingerprint, source string) error {
	dataDir := os.Getenv("CLARA_DATA")
	if dataDir == "" {
		dataDir = "/data"
	}
	parent := filepath.Join(dataDir, "derivatives", "hls", mediaID)
	target := filepath.Join(parent, fingerprintDir(fingerprint))
	return transcodeVideoHLS(context.Background(), mediaID, target, source, nil, nil)
}

type hlsProgress func(ratio *float64, segmentCount int)

func transcodeVideoHLS(ctx context.Context, mediaID, target, source string, inputArgs []string, report hlsProgress) error {
	parent := filepath.Dir(target)
	if err := os.MkdirAll(parent, 0750); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 20*time.Minute)
	defer cancel()
	probeArgs := []string{"-v", "error", "-show_entries", "stream=codec_type,width,height,duration:format=duration", "-of", "json"}
	probeArgs = append(probeArgs, inputArgs...)
	probe, err := exec.CommandContext(ctx, "ffprobe", append(probeArgs, source)...).Output()
	if err != nil {
		return fmt.Errorf("无法读取视频信息")
	}
	var info struct {
		Streams []struct {
			CodecType string `json:"codec_type"`
			Width     int    `json:"width"`
			Height    int    `json:"height"`
			Duration  string `json:"duration"`
		} `json:"streams"`
		Format struct {
			Duration string `json:"duration"`
		} `json:"format"`
	}
	if err := json.Unmarshal(probe, &info); err != nil {
		return fmt.Errorf("无法解析视频信息")
	}
	width, height, hasAudio := 0, 0, false
	duration, _ := strconv.ParseFloat(info.Format.Duration, 64)
	for _, stream := range info.Streams {
		if stream.CodecType == "audio" {
			hasAudio = true
		}
		if stream.CodecType == "video" && width == 0 {
			width, height = stream.Width, stream.Height
			if duration <= 0 {
				duration, _ = strconv.ParseFloat(stream.Duration, 64)
			}
		}
	}
	if width <= 0 || height <= 0 {
		return fmt.Errorf("视频尺寸无效")
	}
	variants := 1
	if max(width, height) > 360 {
		variants = 2
	}
	encode := func(device string) error {
		return encodeHLS(ctx, mediaID, parent, target, source, hasAudio, variants, device, inputArgs, duration, report)
	}
	if hlsPrefersVAAPI() {
		device := strings.TrimSpace(os.Getenv("CLARA_HLS_VAAPI_DEVICE"))
		if device == "" {
			device = "/dev/dri/renderD128"
		}
		if f, err := os.OpenFile(device, os.O_RDWR, 0); err != nil {
			log.Printf("HLS media=%s fallback=libx264: %v", mediaID, err)
		} else {
			_ = f.Close()
			err := encode(device)
			if err == nil || ctx.Err() != nil {
				return err
			}
			log.Printf("HLS media=%s fallback=libx264: %v", mediaID, err)
		}
	}
	return encode("")
}

func hlsPrefersVAAPI() bool {
	return strings.EqualFold(strings.TrimSpace(os.Getenv("CLARA_HLS_ENCODER")), "auto")
}

func encodeHLS(ctx context.Context, mediaID, parent, target, source string, hasAudio bool, variants int, device string, inputArgs []string, duration float64, report hlsProgress) error {
	tmp, err := os.MkdirTemp(parent, ".processing-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)

	encoder := "libx264"
	args := []string{"-nostdin", "-hide_banner", "-loglevel", "error", "-y"}
	if device != "" {
		encoder = "h264_vaapi"
		args = append(args, "-init_hw_device", "vaapi=hls:"+device, "-filter_hw_device", "hls")
	}
	started := time.Now()
	ctx, cancel := context.WithTimeout(ctx, 20*time.Minute)
	defer cancel()
	for index := 0; index < variants; index++ {
		if err := os.MkdirAll(filepath.Join(tmp, fmt.Sprintf("v%d", index)), 0750); err != nil {
			return err
		}
	}
	filters := make([]string, 0, variants)
	for index := 0; index < variants; index++ {
		w, h := 1280, 720
		if index == 1 {
			w, h = 640, 360
		}
		filter := fmt.Sprintf("[0:v:0]scale=w='min(%d,iw)':h='min(%d,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2", w, h)
		if device != "" {
			// Some VA-API drivers reject narrow portrait renditions below 256x128.
			// Center the existing frame in a supported canvas without stretching it.
			filter += ",format=nv12,pad=w='max(256,iw)':h='max(128,ih)':x=(ow-iw)/2:y=(oh-ih)/2,hwupload"
		} else {
			filter += ",format=yuv420p"
		}
		filters = append(filters, filter+fmt.Sprintf("[v%d]", index))
	}
	if report != nil {
		args = append(args, "-nostats", "-stats_period", "1", "-progress", "pipe:1")
	}
	args = append(args, inputArgs...)
	args = append(args, "-i", source, "-map_metadata", "-1", "-filter_complex", strings.Join(filters, ";"))
	for index := 0; index < variants; index++ {
		args = append(args, "-map", fmt.Sprintf("[v%d]", index))
		if hasAudio {
			args = append(args, "-map", "0:a:0")
		}
	}
	for index := 0; index < variants; index++ {
		args = append(args, fmt.Sprintf("-fpsmax:v:%d", index), "60", fmt.Sprintf("-c:v:%d", index), encoder, fmt.Sprintf("-profile:v:%d", index), "high", fmt.Sprintf("-g:v:%d", index), "240", fmt.Sprintf("-force_key_frames:v:%d", index), "expr:gte(t,n_forced*4)")
		if device == "" {
			args = append(args, fmt.Sprintf("-preset:v:%d", index), "veryfast", fmt.Sprintf("-sc_threshold:v:%d", index), "0")
		} else {
			args = append(args, fmt.Sprintf("-idr_interval:v:%d", index), "0")
		}
		if index == 0 {
			args = append(args, "-b:v:0", "2200k", "-maxrate:v:0", "2400k", "-bufsize:v:0", "4400k")
		} else {
			args = append(args, "-b:v:1", "700k", "-maxrate:v:1", "850k", "-bufsize:v:1", "1400k")
		}
		if hasAudio {
			args = append(args, fmt.Sprintf("-c:a:%d", index), "aac", fmt.Sprintf("-b:a:%d", index), "128k")
		}
	}
	varStreamMap := make([]string, 0, variants)
	for index := 0; index < variants; index++ {
		stream := fmt.Sprintf("v:%d", index)
		if hasAudio {
			stream += fmt.Sprintf(",a:%d", index)
		}
		varStreamMap = append(varStreamMap, stream)
	}
	segmentPattern := filepath.Join(tmp, "segment-%05d.m4s")
	initPattern := "init.mp4"
	playlistPattern := filepath.Join(tmp, "media.m3u8")
	if variants > 1 {
		segmentPattern = filepath.Join(tmp, "v%v", "segment-%05d.m4s")
		initPattern = "init_%v.mp4"
		playlistPattern = filepath.Join(tmp, "v%v", "media.m3u8")
	}
	args = append(args, "-f", "hls", "-hls_time", "4", "-hls_playlist_type", "vod", "-hls_segment_type", "fmp4", "-hls_flags", "independent_segments", "-hls_fmp4_init_filename", initPattern, "-hls_segment_filename", segmentPattern, "-var_stream_map", strings.Join(varStreamMap, " "), "-master_pl_name", "master.m3u8", playlistPattern)
	cmd := exec.CommandContext(ctx, "ffmpeg", args...)
	var diagnostics bytes.Buffer
	cmd.Stderr = &diagnostics
	if err := runHLSEncoder(cmd, tmp, duration, report); err != nil {
		if ctx.Err() != nil {
			return fmt.Errorf("视频转码超时")
		}
		return fmt.Errorf("ffmpeg 转码失败: %s", strings.TrimSpace(diagnostics.String()))
	}
	master, err := os.ReadFile(filepath.Join(tmp, "master.m3u8"))
	if err != nil || !strings.Contains(string(master), "#EXT-X-STREAM-INF") {
		return fmt.Errorf("HLS 主清单校验失败")
	}
	segments, initFiles, playlists := 0, 0, 0
	err = filepath.WalkDir(tmp, func(path string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if entry.IsDir() {
			return nil
		}
		switch filepath.Base(path) {
		case "media.m3u8":
			body, readErr := os.ReadFile(path)
			if readErr != nil {
				return readErr
			}
			if !strings.Contains(string(body), "#EXT-X-ENDLIST") {
				return fmt.Errorf("HLS 子清单未结束")
			}
			playlists++
		case "init.mp4":
			initFiles++
		}
		if strings.HasPrefix(entry.Name(), "init_") && strings.HasSuffix(entry.Name(), ".mp4") {
			initFiles++
		}
		if strings.HasSuffix(entry.Name(), ".m4s") {
			segments++
		}
		return nil
	})
	if err != nil {
		return err
	}
	if segments == 0 || initFiles == 0 || playlists != variants {
		return fmt.Errorf("HLS 视频分段缺失")
	}
	_ = os.RemoveAll(target)
	if err := os.Rename(tmp, target); err != nil {
		return err
	}
	log.Printf("HLS media=%s encoder=%s elapsed=%s", mediaID, encoder, time.Since(started).Round(time.Millisecond))
	return nil
}

func runHLSEncoder(cmd *exec.Cmd, output string, duration float64, report hlsProgress) error {
	if report == nil {
		return cmd.Run()
	}
	pipe, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	scanner := bufio.NewScanner(pipe)
	var elapsed int64
	for scanner.Scan() {
		key, value, _ := strings.Cut(scanner.Text(), "=")
		switch key {
		case "out_time_us":
			elapsed, _ = strconv.ParseInt(value, 10, 64)
		case "progress":
			var progress *float64
			if duration > 0 {
				ratio := min(max(float64(elapsed)/1e6/duration, 0), 0.99)
				progress = &ratio
			}
			report(progress, countHLSSegments(output))
		}
	}
	if err := cmd.Wait(); err != nil {
		return err
	}
	return scanner.Err()
}

func countHLSSegments(root string) int {
	count := 0
	_ = filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if !entry.IsDir() && strings.HasSuffix(entry.Name(), ".m4s") {
			count++
		}
		return nil
	})
	return count
}

func (a *app) finishHLS(mediaID, fingerprint, status, message, output string) {
	_, _ = a.db.Exec(`UPDATE video_hls SET status=?,error_message=?,output_path=?,updated_at=?,
		rendition_version=CASE WHEN ?='ready' THEN lower(hex(randomblob(16))) ELSE '' END
		WHERE media_id=? AND source_fingerprint=?`, status, message, output, now(), status, mediaID, fingerprint)
}

func fingerprintDir(value string) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(value)))[:20]
}

func (a *app) newPlaybackToken(mediaID, userID, version string) (string, int64, error) {
	claims := playbackClaims{MediaID: mediaID, UserID: userID, Version: version, Expires: time.Now().Add(playbackTokenTTL).Unix()}
	body, err := json.Marshal(claims)
	if err != nil {
		return "", 0, err
	}
	encoded := base64.RawURLEncoding.EncodeToString(body)
	mac := hmac.New(sha256.New, a.key)
	_, _ = mac.Write([]byte(encoded))
	token := encoded + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return token, claims.Expires, nil
}

func (a *app) newSharePlaybackToken(mediaID, shareID, version string) (string, int64, error) {
	claims := playbackClaims{MediaID: mediaID, ShareID: shareID, Version: version, Expires: time.Now().Add(playbackTokenTTL).Unix()}
	body, err := json.Marshal(claims)
	if err != nil {
		return "", 0, err
	}
	encoded := base64.RawURLEncoding.EncodeToString(body)
	mac := hmac.New(sha256.New, a.key)
	_, _ = mac.Write([]byte(encoded))
	return encoded + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil)), claims.Expires, nil
}

func (a *app) verifyPlaybackToken(token, mediaID string) (playbackClaims, bool) {
	parts := strings.Split(token, ".")
	if len(parts) != 2 {
		return playbackClaims{}, false
	}
	signature, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return playbackClaims{}, false
	}
	mac := hmac.New(sha256.New, a.key)
	_, _ = mac.Write([]byte(parts[0]))
	if !hmac.Equal(signature, mac.Sum(nil)) {
		return playbackClaims{}, false
	}
	body, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return playbackClaims{}, false
	}
	var claims playbackClaims
	if json.Unmarshal(body, &claims) != nil || claims.MediaID != mediaID || (claims.UserID == "") == (claims.ShareID == "") || claims.Expires <= time.Now().Unix() {
		return playbackClaims{}, false
	}
	return claims, true
}

var hlsMapURI = regexp.MustCompile(`URI="([^"]+)"`)

func (a *app) mediaHLSAsset(w http.ResponseWriter, r *http.Request, mediaID, relative, shareToken string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	claims, ok := a.verifyPlaybackToken(r.URL.Query().Get("token"), mediaID)
	if !ok {
		http.NotFound(w, r)
		return
	}
	if shareToken != "" && (claims.ShareID == "" ||
		a.db.QueryRow("SELECT 1 FROM shares WHERE id=? AND token=?", claims.ShareID, shareToken).Scan(new(int)) != nil) {
		http.NotFound(w, r)
		return
	}
	var source hlsSource
	var err error
	if claims.ShareID != "" {
		_, _, source, err = a.authorizedSharedVideoPath(mediaID, claims.ShareID)
	} else {
		_, _, source, err = a.authorizedVideoPath(mediaID, claims.UserID)
	}
	if err != nil {
		http.NotFound(w, r)
		return
	}
	record, err := a.loadPlaybackHLS(mediaID, source, false)
	if err != nil || record.status != "ready" || record.output == "" || record.version == "" ||
		(claims.Version != "" && claims.Version != record.version) {
		http.NotFound(w, r)
		return
	}
	output := record.output
	clean := filepath.Clean(filepath.FromSlash(relative))
	if clean == "." || filepath.IsAbs(clean) || clean == ".." || strings.HasPrefix(clean, ".."+string(filepath.Separator)) {
		http.NotFound(w, r)
		return
	}
	asset := filepath.Join(output, clean)
	if !strings.HasPrefix(asset, output+string(filepath.Separator)) {
		http.NotFound(w, r)
		return
	}
	info, err := os.Stat(asset)
	if err != nil || !info.Mode().IsRegular() {
		http.NotFound(w, r)
		return
	}
	ext := strings.ToLower(filepath.Ext(asset))
	contentType := mime.TypeByExtension(ext)
	if ext == ".m3u8" {
		contentType = "application/vnd.apple.mpegurl"
	} else if ext == ".m4s" {
		contentType = "video/iso.segment"
	} else if ext == ".mp4" {
		contentType = "video/mp4"
	}
	if contentType == "" {
		contentType = "application/octet-stream"
	}
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	if ext != ".m3u8" {
		http.ServeFile(w, r, asset)
		return
	}
	body, err := os.ReadFile(asset)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	base := strings.TrimSuffix(r.URL.Path, relative)
	if !strings.HasSuffix(base, "/") {
		base += "/"
	}
	playlistDir := filepath.ToSlash(filepath.Dir(filepath.Clean(relative)))
	if playlistDir != "." {
		base += playlistDir + "/"
	}
	var lines []string
	for _, line := range strings.Split(string(body), "\n") {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "#EXT-X-MAP:") {
			line = hlsMapURI.ReplaceAllStringFunc(line, func(raw string) string {
				value := hlsMapURI.FindStringSubmatch(raw)[1]
				return `URI="` + base + value + "?token=" + r.URL.Query().Get("token") + `"`
			})
		} else if trimmed != "" && !strings.HasPrefix(trimmed, "#") {
			line = base + trimmed + "?token=" + r.URL.Query().Get("token")
		}
		lines = append(lines, line)
	}
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(strings.Join(lines, "\n")))
}
