package main

import (
	"bytes"
	"image"
	"image/color"
	"image/jpeg"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestImageThumbnailGPUCacheAndAuthorization(t *testing.T) {
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("FFmpeg is required to create the image thumbnail")
	}
	if _, err := os.Stat("/dev/dri/renderD128"); err != nil {
		t.Skip("VA-API render device is unavailable")
	}
	probe := exec.Command(ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error",
		"-init_hw_device", "vaapi=va:/dev/dri/renderD128", "-f", "lavfi", "-i", "color=s=32x32",
		"-vf", "format=nv12,hwupload,scale_vaapi=16:16,hwdownload,format=nv12", "-frames:v", "1", "-f", "null", "-")
	if err := probe.Run(); err != nil {
		t.Skipf("VA-API is unavailable: %v", err)
	}

	a, mux := testApp(t)
	defer a.db.Close()
	root := t.TempDir()
	t.Setenv("CLARA_DATA", root)
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{
		"login": "owner", "password": "secret12", "name": "Owner",
	}); code != http.StatusCreated {
		t.Fatalf("setup status = %d", code)
	}
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{
		"login": "owner", "password": "secret12", "client": "app",
	})
	token := login["token"].(string)
	ownerID := login["user"].(map[string]any)["id"].(string)

	var source bytes.Buffer
	photo := image.NewRGBA(image.Rect(0, 0, 640, 320))
	for y := 0; y < 320; y++ {
		for x := 0; x < 640; x++ {
			photo.Set(x, y, color.RGBA{R: 180, A: 255})
		}
	}
	if err := jpeg.Encode(&source, photo, &jpeg.Options{Quality: 90}); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, "original.jpg")
	if err := os.WriteFile(path, source.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO media_files VALUES(?,?,?,?,?,?)", "photo", ownerID, "Photo.JPG", path, info.Size(), now()); err != nil {
		t.Fatal(err)
	}

	get := func(auth string, method string, want int) *httptest.ResponseRecorder {
		t.Helper()
		recorder := httptest.NewRecorder()
		request := httptest.NewRequest(method, "/api/v1/media/photo/thumbnail", nil)
		if auth != "" {
			request.Header.Set("Authorization", "Bearer "+auth)
		}
		mux.ServeHTTP(recorder, request)
		if recorder.Code != want {
			t.Fatalf("thumbnail %s = %d, want %d: %s", method, recorder.Code, want, recorder.Body)
		}
		return recorder
	}
	get("", http.MethodGet, http.StatusUnauthorized)
	first := get(token, http.MethodGet, http.StatusOK)
	if first.Header().Get("Content-Type") != "image/jpeg" || first.Body.Len() > imageThumbnailMaxSize {
		t.Fatalf("bad thumbnail response: %v (%d bytes)", first.Header(), first.Body.Len())
	}
	decoded, err := jpeg.Decode(bytes.NewReader(first.Body.Bytes()))
	if err != nil || decoded.Bounds().Dx() > 480 || decoded.Bounds().Dy() > 480 {
		t.Fatalf("invalid thumbnail size or JPEG: %v", err)
	}
	if etag := strings.Trim(first.Header().Get("ETag"), "\""); len(etag) != 64 {
		t.Fatalf("invalid thumbnail ETag %q", first.Header().Get("ETag"))
	} else if _, err := os.Stat(filepath.Join(root, "previews", "image-thumbnails", etag+".jpg")); err != nil {
		t.Fatalf("thumbnail cache file missing: %v", err)
	}
	head := get(token, http.MethodHead, http.StatusOK)
	if head.Header().Get("ETag") != first.Header().Get("ETag") {
		t.Fatalf("cached thumbnail ETag differs: %q vs %q", head.Header().Get("ETag"), first.Header().Get("ETag"))
	}
}
