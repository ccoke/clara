package main

import (
	"context"
	"crypto/sha256"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestHLSPlaybackReusesVerifiedLegacyRendition(t *testing.T) {
	a, mux := testApp(t)
	defer a.db.Close()
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{
		"login": "owner", "password": "secret12", "name": "Owner",
	}); code != http.StatusCreated {
		t.Fatalf("setup status = %d", code)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{
		"login": "owner", "password": "secret12", "client": "app",
	})
	token := login["token"].(string)
	owner := login["user"].(map[string]any)["id"].(string)
	_, timeline := call(t, mux, "POST", "/api/v1/timelines", token, map[string]any{"name": "Family"})
	timelineID := timeline["id"].(string)
	root := t.TempDir()
	path := filepath.Join(root, "source")
	output := filepath.Join(root, "derivative")
	original := []byte("original video")
	if err := os.WriteFile(path, original, 0600); err != nil {
		t.Fatal(err)
	}
	formerMtime := time.Unix(1_700_000_000, 425_123_789)
	copiedMtime := formerMtime.Truncate(time.Second)
	if err := os.Chtimes(path, copiedMtime, copiedMtime); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(output, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(output, "master.m3u8"), []byte("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=10000\nmedia.m3u8\n"), 0600); err != nil {
		t.Fatal(err)
	}
	insert := func(query string, args ...any) {
		t.Helper()
		if _, err := a.db.Exec(query, args...); err != nil {
			t.Fatal(err)
		}
	}
	const mediaID = "legacy-video"
	const rendition = "0123456789abcdef0123456789abcdef"
	const nextRendition = "fedcba9876543210fedcba9876543210"
	insert("INSERT INTO media_files VALUES(?,?,?,?,?,?)", mediaID, owner, "clip.mp4", path, len(original), now())
	insert("INSERT INTO media_upload_keys VALUES(?,?,?,?,?)", "upload", owner, mediaID, now(), fmt.Sprintf("%x", sha256.Sum256(original)))
	insert("INSERT INTO capsules VALUES(?,?,?,?,?,?,?,?,?)", "capsule", timelineID, owner, "Video", "", "2026-12-01", 0, "timeline", now())
	insert("INSERT INTO capsule_sync_state(capsule_id,version) VALUES('capsule',1)")
	insert("INSERT INTO capsule_media VALUES('capsule',?,0)", mediaID)
	legacyFingerprint := fmt.Sprintf("%s:%d:%d", hlsPresetVersion, len(original), formerMtime.UnixNano())
	insert(`INSERT INTO video_hls(media_id,source_fingerprint,status,output_path,updated_at,rendition_version)
		VALUES(?,?,'ready',?,?,?)`, mediaID, legacyFingerprint, output, 123, rendition)

	checkPlayback := func(method, expected string) string {
		t.Helper()
		code, response := call(t, mux, method, "/api/v1/media/"+mediaID+"/playback", token, nil)
		if code != http.StatusOK || response["status"] != "ready" || response["mediaVersion"] != expected {
			t.Fatalf("playback = %d %v", code, response)
		}
		return response["mediaUrl"].(string)
	}
	checkAsset := func(url string, expected int) {
		t.Helper()
		response := httptest.NewRecorder()
		mux.ServeHTTP(response, httptest.NewRequest("GET", url, nil))
		if response.Code != expected {
			t.Fatalf("playlist status = %d, want %d", response.Code, expected)
		}
	}

	url := checkPlayback("POST", rendition)
	record, err := a.hlsRecord(mediaID)
	if err != nil || record.output != output || record.fingerprint != fmt.Sprintf("%s:sha256:%x", hlsPresetVersion, sha256.Sum256(original)) {
		t.Fatalf("HLS row was not adopted: %+v err=%v", record, err)
	}
	var updatedAt int64
	if err = a.db.QueryRow("SELECT updated_at FROM video_hls WHERE media_id=?", mediaID).Scan(&updatedAt); err != nil || updatedAt != 123 {
		t.Fatalf("legacy output was replaced: time=%d err=%v", updatedAt, err)
	}
	checkAsset(url, http.StatusOK)

	newMtime := copiedMtime.Add(2 * time.Hour)
	if err = os.Chtimes(path, newMtime, newMtime); err != nil {
		t.Fatal(err)
	}
	checkPlayback("GET", rendition)
	insert("UPDATE video_hls SET rendition_version=? WHERE media_id=?", nextRendition, mediaID)
	checkAsset(url, http.StatusNotFound)
	newURL := checkPlayback("GET", nextRendition)
	checkAsset(newURL, http.StatusOK)

	changed := []byte("modified video")
	if len(changed) != len(original) {
		t.Fatal("fixture requires same-size replacement")
	}
	if err = os.WriteFile(path, changed, 0600); err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS == "linux" {
		// On the deployment platform, ctime detects in-place modifications even
		// if the file's mtime and size are both restored.
		if err = os.Chtimes(path, newMtime, newMtime); err != nil {
			t.Fatal(err)
		}
	}
	checkAsset(newURL, http.StatusNotFound)
}

func TestHLSLegacyTimestampTruncationRequiresTrustedDigest(t *testing.T) {
	a, _ := testApp(t)
	defer a.db.Close()
	root := t.TempDir()
	path := filepath.Join(root, "source")
	if err := os.WriteFile(path, []byte("current"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "master.m3u8"), []byte("#EXTM3U"), 0600); err != nil {
		t.Fatal(err)
	}
	formerMtime := time.Unix(1_700_000_000, 425_123_789)
	copiedMtime := formerMtime.Truncate(time.Second)
	if err := os.Chtimes(path, copiedMtime, copiedMtime); err != nil {
		t.Fatal(err)
	}
	source, err := a.hlsSource(path)
	if err != nil {
		t.Fatal(err)
	}
	legacy := fmt.Sprintf("%s:%d:%d", hlsPresetVersion, source.info.Size(), formerMtime.UnixNano())
	if _, err := a.db.Exec(`INSERT INTO media_files VALUES('video','owner','video.mp4','unused',7,0)`); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec(`INSERT INTO video_hls(media_id,source_fingerprint,status,output_path,updated_at,rendition_version)
		VALUES('video',?,'ready',?,0,'version')`, legacy, root); err != nil {
		t.Fatal(err)
	}
	checkUnchanged := func() {
		t.Helper()
		if _, err := a.loadPlaybackHLS("video", source, false); err == nil {
			t.Fatal("legacy derivative was reused without matching content verification")
		}
		record, err := a.hlsRecord("video")
		if err != nil || record.fingerprint != legacy {
			t.Fatalf("legacy row unexpectedly changed: %+v err=%v", record, err)
		}
	}
	checkUnchanged()
	if _, err := a.db.Exec(`INSERT INTO media_upload_keys VALUES('upload','owner','video',0,?)`, fmt.Sprintf("%x", sha256.Sum256([]byte("changed")))); err != nil {
		t.Fatal(err)
	}
	checkUnchanged()
}

func TestHLSEncoderFallback(t *testing.T) {
	for _, tool := range []string{"ffmpeg", "ffprobe"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s is required", tool)
		}
	}
	data := t.TempDir()
	source := filepath.Join(data, "source.mp4")
	cmd := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=160x120:r=10", "-t", "1", "-c:v", "libx264", source)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("generate source: %v: %s", err, out)
	}
	t.Setenv("CLARA_DATA", data)
	t.Setenv("CLARA_HLS_ENCODER", "auto")
	invalidDevice := filepath.Join(data, "invalid-device")
	if err := os.WriteFile(invalidDevice, nil, 0600); err != nil {
		t.Fatal(err)
	}
	for name, device := range map[string]string{
		"missing_device":         filepath.Join(data, "missing"),
		"initialization_failure": invalidDevice,
	} {
		t.Run(name, func(t *testing.T) {
			t.Setenv("CLARA_HLS_VAAPI_DEVICE", device)
			var a app
			if err := a.transcodeHLS(name, "fixture", source); err != nil {
				t.Fatal(err)
			}
			parent := filepath.Join(data, "derivatives", "hls", name)
			master := filepath.Join(parent, fingerprintDir("fixture"), "master.m3u8")
			if out, err := exec.Command("ffmpeg", "-v", "error", "-i", master, "-f", "null", "-").CombinedOutput(); err != nil {
				t.Fatalf("decode fallback output: %v: %s", err, out)
			}
			entries, err := os.ReadDir(parent)
			if err != nil || len(entries) != 1 {
				t.Fatalf("expected only published output, got %v: %v", entries, err)
			}
		})
	}
	t.Run("recover_interrupted_jobs", func(t *testing.T) {
		t.Setenv("CLARA_HLS_VAAPI_DEVICE", invalidDevice)
		a, _ := testApp(t)
		defer a.db.Close()
		corrupt := filepath.Join(data, "corrupt.mp4")
		if err := os.WriteFile(corrupt, []byte("corrupt video"), 0600); err != nil {
			t.Fatal(err)
		}
		for mediaID, file := range map[string]string{"valid": source, "corrupt": corrupt} {
			if _, err := a.db.Exec("INSERT INTO media_files VALUES(?,?,?,?,?,?)", mediaID, "owner", mediaID+".mp4", file, 1, now()); err != nil {
				t.Fatal(err)
			}
			if _, err := a.db.Exec("INSERT INTO video_hls(media_id,source_fingerprint,status,updated_at) VALUES(?,?,'processing',?)", mediaID, "fixture", now()); err != nil {
				t.Fatal(err)
			}
		}
		if err := a.recoverHLSJobs(); err != nil {
			t.Fatal(err)
		}
		deadline := time.Now().Add(10 * time.Second)
		for mediaID, want := range map[string]string{"valid": "ready", "corrupt": "failed"} {
			for {
				var status, output string
				if err := a.db.QueryRow("SELECT status,output_path FROM video_hls WHERE media_id=?", mediaID).Scan(&status, &output); err != nil {
					t.Fatal(err)
				}
				if status == want {
					if want == "ready" {
						if _, err := os.Stat(filepath.Join(output, "master.m3u8")); err != nil {
							t.Fatal(err)
						}
					} else if output != "" {
						t.Fatalf("failed job published %q", output)
					}
					break
				}
				if status == "ready" || status == "failed" || time.Now().After(deadline) {
					t.Fatalf("job %s status = %q, want %q", mediaID, status, want)
				}
				time.Sleep(20 * time.Millisecond)
			}
		}
	})
}

func TestNarrowPortraitHLSUsesVAAPI(t *testing.T) {
	device := os.Getenv("CLARA_TEST_VAAPI_DEVICE")
	if device == "" {
		t.Skip("set CLARA_TEST_VAAPI_DEVICE to verify the hardware encoder")
	}
	root := t.TempDir()
	source := filepath.Join(root, "source.mp4")
	if out, err := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi",
		"-i", "testsrc2=s=352x720:r=120", "-t", "1", "-c:v", "libx264", source).CombinedOutput(); err != nil {
		t.Fatalf("generate source: %v: %s", err, out)
	}
	target := filepath.Join(root, "hls")
	if err := encodeHLS(context.Background(), "portrait-test", root, target,
		source, false, 2, device, nil, 1, nil); err != nil {
		t.Fatal(err)
	}
	small := filepath.Join(target, "v1", "media.m3u8")
	out, err := exec.Command("ffprobe", "-v", "error", "-select_streams", "v:0",
		"-show_entries", "stream=width,height,r_frame_rate", "-of", "csv=p=0", small).CombinedOutput()
	if err != nil || !strings.Contains(string(out), "256,360,60/1") {
		t.Fatalf("expected a 256×360 low rendition at 60 FPS: %v: %s", err, out)
	}
}
