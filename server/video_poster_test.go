package main

import (
	"bytes"
	"image/jpeg"
	"mime"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

func TestVideoPosterFirstFrameAccessCacheAndInvalidation(t *testing.T) {
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("FFmpeg is required to create the video fixture")
	}
	a, mux := testApp(t)
	defer a.db.Close()
	root := t.TempDir()
	t.Setenv("CLARA_DATA", root)
	const mediaID = "first-frame"
	route := "/api/v1/media/" + mediaID + "/poster"

	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{
		"login": "owner", "password": "secret12", "name": "Owner",
	}); code != http.StatusCreated {
		t.Fatalf("setup status = %d", code)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{
		"login": "owner", "password": "secret12", "client": "app",
	})
	ownerToken := login["token"].(string)
	ownerID := login["user"].(map[string]any)["id"].(string)
	insert := func(sql string, args ...any) {
		t.Helper()
		if _, err := a.db.Exec(sql, args...); err != nil {
			t.Fatal(err)
		}
	}
	insert("INSERT INTO users(id,login,name,password,role,created_at) VALUES(?,?,?,?,?,?)",
		"other-user", "guest", "Guest", "", "member", now())
	insert("INSERT INTO sessions VALUES(?,?,?)", "other-token", "other-user", now()+60000)

	makeClip := func(output, first, second string) {
		t.Helper()
		cmd := exec.Command(ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error",
			"-f", "lavfi", "-i", "color="+first+":s=64x48:r=2:d=1",
			"-f", "lavfi", "-i", "color="+second+":s=64x48:r=2:d=1",
			"-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0", "-c:v", "mpeg4",
			"-threads", "1", "-y", output)
		if log, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("create video fixture: %v: %s", err, log)
		}
	}
	source := filepath.Join(root, mediaID)
	original := filepath.Join(root, "original.mov")
	makeClip(original, "red", "blue")
	if err := os.Rename(original, source); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(source)
	if err != nil {
		t.Fatal(err)
	}
	insert("INSERT INTO media_files VALUES(?,?,?,?,?,?)", mediaID, ownerID, "Clip.MOV", source, info.Size(), now())
	metadata := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodHead, "/api/v1/media/"+mediaID, nil)
	request.Header.Set("Authorization", "Bearer "+ownerToken)
	mux.ServeHTTP(metadata, request)
	if metadata.Code != http.StatusOK || metadata.Header().Get("Content-Type") != "video/quicktime" {
		t.Fatalf("MOV metadata = HTTP %d, Content-Type %q", metadata.Code, metadata.Header().Get("Content-Type"))
	}

	get := func(token, etag string, want int) *httptest.ResponseRecorder {
		t.Helper()
		response := httptest.NewRecorder()
		request := httptest.NewRequest(http.MethodGet, route, nil)
		if token != "" {
			request.Header.Set("Authorization", "Bearer "+token)
		}
		if etag != "" {
			request.Header.Set("If-None-Match", etag)
		}
		mux.ServeHTTP(response, request)
		if response.Code != want {
			t.Fatalf("GET poster = %d, want %d: %s", response.Code, want, response.Body)
		}
		return response
	}
	checkColor := func(response *httptest.ResponseRecorder, red bool) {
		t.Helper()
		if response.Header().Get("Content-Type") != "image/jpeg" || response.Body.Len() > videoPosterMaxBytes {
			t.Fatalf("unexpected poster response: %v, size %d", response.Header(), response.Body.Len())
		}
		photo, err := jpeg.Decode(bytes.NewReader(response.Body.Bytes()))
		if err != nil || photo.Bounds().Dx() > 480 || photo.Bounds().Dy() > 480 {
			t.Fatalf("invalid poster: %v", err)
		}
		r, _, b, _ := photo.At(photo.Bounds().Dx()/2, photo.Bounds().Dy()/2).RGBA()
		if (red && r <= b) || (!red && b <= r) {
			t.Fatalf("unexpected first-frame color red=%d blue=%d, want red=%v", r, b, red)
		}
	}

	get("", "", http.StatusUnauthorized)
	get("other-token", "", http.StatusNotFound)
	if !a.startVideoPoster(mediaID) {
		t.Fatal("failed to reserve generation")
	}
	pending := get(ownerToken, "", http.StatusServiceUnavailable)
	if pending.Header().Get("Retry-After") != "1" {
		t.Fatalf("missing retry hint: %v", pending.Header())
	}
	a.finishVideoPoster(mediaID)

	first := get(ownerToken, "", http.StatusOK)
	checkColor(first, true)
	etag := first.Header().Get("ETag")
	if etag == "" {
		t.Fatal("missing poster ETag")
	}
	// A previously cached poster still requires authorization.
	get("other-token", etag, http.StatusNotFound)
	get(ownerToken, etag, http.StatusNotModified)
	posterRoute := route
	route = "/api/v1/media/" + mediaID + "/thumbnail"
	get("other-token", etag, http.StatusNotFound)
	checkColor(get(ownerToken, "", http.StatusOK), true)
	get(ownerToken, etag, http.StatusNotModified)
	route = posterRoute
	cached := get(ownerToken, "", http.StatusOK)
	if !bytes.Equal(cached.Body.Bytes(), first.Body.Bytes()) {
		t.Fatal("cached poster differs")
	}

	insert("INSERT INTO timelines VALUES('shared-timeline','Family','2026-01-01',0,0)")
	insert("INSERT INTO members VALUES('shared-timeline',?,'owner')", ownerID)
	insert("INSERT INTO capsules VALUES('shared-capsule','shared-timeline',?,'Video','','2026-01-01',0,'timeline',0)", ownerID)
	insert("INSERT INTO capsule_sync_state(capsule_id) VALUES('shared-capsule')")
	insert("INSERT INTO capsule_media VALUES('shared-capsule',?,0)", mediaID)
	insert("INSERT INTO shares(id,timeline_id,token,created_at,creator_id) VALUES('video-share','shared-timeline','guest-token',0,?)", ownerID)
	insert("INSERT INTO share_items VALUES('video-share','shared-capsule')")

	guestMedia := "/s/guest-token/media/" + mediaID
	route = guestMedia + "/poster"
	checkColor(get("", "", http.StatusOK), true)

	originalBytes, err := os.ReadFile(source)
	if err != nil {
		t.Fatal(err)
	}
	download := httptest.NewRecorder()
	mux.ServeHTTP(download, httptest.NewRequest(http.MethodGet, guestMedia+"/download", nil))
	disposition, params, err := mime.ParseMediaType(download.Header().Get("Content-Disposition"))
	if download.Code != http.StatusOK || err != nil || disposition != "attachment" || params["filename"] != "Clip.MOV" ||
		download.Header().Get("Content-Type") != "video/quicktime" || !bytes.Equal(download.Body.Bytes(), originalBytes) {
		t.Fatalf("expected original video without preparing playback, got %d %v", download.Code, download.Header())
	}
	rangeRequest := httptest.NewRequest(http.MethodGet, guestMedia+"/download", nil)
	rangeRequest.Header.Set("Range", "bytes=0-15")
	partial := httptest.NewRecorder()
	mux.ServeHTTP(partial, rangeRequest)
	if partial.Code != http.StatusPartialContent || !bytes.Equal(partial.Body.Bytes(), originalBytes[:16]) {
		t.Fatalf("expected byte range from original, got %d %v", partial.Code, partial.Header())
	}

	changed := filepath.Join(root, "changed.mov")
	makeClip(changed, "blue", "red")
	if err = os.Rename(changed, source); err != nil {
		t.Fatal(err)
	}
	if err = os.Chtimes(source, time.Now(), info.ModTime()); err != nil {
		t.Fatal(err)
	}
	second := get("", etag, http.StatusOK)
	checkColor(second, false)
	if second.Header().Get("ETag") == etag {
		t.Fatal("source replacement did not invalidate poster")
	}
	insert("UPDATE shares SET revoked_at=1 WHERE id='video-share'")
	get("", etag, http.StatusNotFound)
	route = guestMedia + "/download"
	get("", "", http.StatusNotFound)

}
