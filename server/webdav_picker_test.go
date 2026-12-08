package main

import (
	"bytes"
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func davPickerSession(t *testing.T, mux *http.ServeMux) string {
	t.Helper()
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{
		"Login": "owner", "Password": "secret12", "Name": "Owner",
	})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{
		"Login": "owner", "Password": "secret12", "Client": "app",
	})
	return login["token"].(string)
}

func addDAVPickerSource(t *testing.T, a *app, baseURL, root string, cache bool) (string, int64) {
	t.Helper()
	secret, err := a.seal("nas-password")
	if err != nil {
		t.Fatal(err)
	}
	sourceID, revision := id("dav"), now()
	_, err = a.db.Exec("INSERT INTO webdav_sources VALUES(?,?,?,?,?,?,?,?,?,?)", sourceID, "NAS", baseURL, root, "nas-user", secret, 1, cache, 6, revision)
	if err != nil {
		t.Fatal(err)
	}
	return sourceID, revision
}

func TestWebDAVOriginalMediaStreamsAuthRangesAndBlocksRedirects(t *testing.T) {
	video := []byte("123456789abcdef")
	image := []byte("example-image")
	var leaked atomic.Int32
	redirected := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		leaked.Add(1)
	}))
	defer redirected.Close()
	var upstreamRequests atomic.Int32
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamRequests.Add(1)
		user, password, ok := r.BasicAuth()
		if !ok || user != "nas-user" || password != "nas-password" {
			t.Errorf("missing NAS authorization: %v", r.Header)
		}
		switch r.URL.Path {
		case "/photos/2024/video.mp4":
			http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(video))
		case "/photos/夏天 100%+.jpg":
			http.ServeContent(w, r, "photo.jpg", time.Time{}, bytes.NewReader(image))
		case "/photos/redirect.mp4":
			http.Redirect(w, r, redirected.URL, http.StatusTemporaryRedirect)
		default:
			t.Errorf("unexpected upstream path: %s", r.URL)
			http.NotFound(w, r)
		}
	}))
	defer nas.Close()
	a, mux := testApp(t)
	sourceID, _ := addDAVPickerSource(t, a, nas.URL, "/photos", false)
	token := davPickerSession(t, mux)
	request := func(method, path, auth, byteRange string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, webDAVOriginalRoute+sourceID+"?path="+url.QueryEscape(path), nil)
		if auth != "" {
			req.Header.Set("Authorization", "Bearer "+auth)
		}
		if byteRange != "" {
			req.Header.Set("Range", byteRange)
		}
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, req)
		return w
	}

	if w := request("GET", "2024/video.mp4", "", ""); w.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated status %d", w.Code)
	}
	if w := request("GET", "%2e%2e/wrong.jpg", token, ""); w.Code != http.StatusNotFound {
		t.Fatalf("invalid path status %d", w.Code)
	}
	if w := request("GET", "page.html", token, ""); w.Code != http.StatusUnsupportedMediaType {
		t.Fatalf("unsupported media status %d", w.Code)
	}
	if upstreamRequests.Load() != 0 {
		t.Fatal("rejected requests reached NAS")
	}

	w := request("GET", "2024/video.mp4", token, "bytes=3-6")
	if w.Code != http.StatusPartialContent || w.Body.String() != "4567" || w.Header().Get("Content-Range") != "bytes 3-6/15" || w.Header().Get("Content-Type") != "video/mp4" {
		t.Fatalf("range status=%d body=%q headers=%v", w.Code, w.Body.String(), w.Header())
	}
	if w.Header().Get("Cache-Control") != "private, no-store" {
		t.Fatalf("original cache policy: %v", w.Header())
	}
	w = request("HEAD", "2024/video.mp4", token, "")
	if w.Code != http.StatusOK || w.Body.Len() != 0 || w.Header().Get("Content-Length") != "15" {
		t.Fatalf("HEAD status=%d headers=%v", w.Code, w.Header())
	}
	w = request("GET", "夏天 100%+.jpg", token, "")
	if w.Code != http.StatusOK || !bytes.Equal(w.Body.Bytes(), image) || w.Header().Get("Content-Type") != "image/jpeg" {
		t.Fatalf("photo status=%d body=%q headers=%v", w.Code, w.Body.String(), w.Header())
	}
	w = request("GET", "redirect.mp4", token, "")
	if w.Code != http.StatusBadGateway || leaked.Load() != 0 || w.Header().Get("Location") != "" {
		t.Fatalf("redirect crossed source boundary, status=%d location=%q requests=%d", w.Code, w.Header().Get("Location"), leaked.Load())
	}
	if _, err := a.db.Exec("UPDATE webdav_sources SET enabled=0 WHERE id=?", sourceID); err != nil {
		t.Fatal(err)
	}
	if w = request("GET", "2024/video.mp4", token, ""); w.Code != http.StatusNotFound {
		t.Fatalf("disabled source status %d", w.Code)
	}
}

func TestWebDAVSearchIndexesNestedPathsWithoutThumbnailCaching(t *testing.T) {
	var fail atomic.Bool
	var removed atomic.Bool
	var propfinds atomic.Int32
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "PROPFIND" || r.Header.Get("Depth") != "1" {
			t.Errorf("index used unexpected request %s %s", r.Method, r.URL.Path)
			w.WriteHeader(405)
			return
		}
		propfinds.Add(1)
		if fail.Load() {
			w.WriteHeader(503)
			return
		}
		w.WriteHeader(207)
		_, _ = fmt.Fprint(w, `<d:multistatus xmlns:d="DAV:">`)
		writeEntry := func(href string, directory bool, contentType string) {
			resource := ""
			if directory {
				resource = "<d:collection/>"
			}
			_, _ = fmt.Fprintf(w, `<d:response><d:href>%s</d:href><d:propstat><d:prop><d:resourcetype>%s</d:resourcetype><d:getcontenttype>%s</d:getcontenttype><d:getcontentlength>7</d:getcontentlength></d:prop></d:propstat></d:response>`, href, resource, contentType)
		}
		switch r.URL.Path {
		case "/photos":
			writeEntry("/photos/", true, "")
			writeEntry("/photos/2024/", true, "")
			writeEntry("/photos/2020/", true, "")
		case "/photos/2024":
			writeEntry("/photos/2024/", true, "")
			writeEntry("snow_50%25.jpg", false, "image/jpeg")
		case "/photos/2020":
			writeEntry("/photos/2020/", true, "")
			if !removed.Load() {
				writeEntry("SNOW.mp4", false, "video/mp4")
			}
		default:
			t.Errorf("unexpected directory %s", r.URL.Path)
		}
		_, _ = fmt.Fprint(w, `</d:multistatus>`)
	}))
	defer nas.Close()

	a, mux := testApp(t)
	sourceID, revision := addDAVPickerSource(t, a, nas.URL, "/photos", false)
	otherSourceID, _ := addDAVPickerSource(t, a, nas.URL, "/separate", false)
	token := davPickerSession(t, mux)
	base := "/api/v1/media-sources/webdav/" + sourceID
	search := func(query string) map[string]any {
		t.Helper()
		status, result := call(t, mux, "GET", base+"/search?"+query, token, nil)
		if status != 200 {
			t.Fatalf("search status=%d body=%v", status, result)
		}
		return result
	}
	if result := search("q=snow"); result["indexing"] != true || len(result["items"].([]any)) != 0 {
		t.Fatalf("first scan state=%v", result)
	}
	if err := a.refreshDAVIndex(context.Background(), sourceID, revision); err != nil {
		t.Fatal(err)
	}

	first := search("q=sNoW&limit=1")
	firstItems := first["items"].([]any)
	firstItem := firstItems[0].(map[string]any)
	if len(firstItems) != 1 || first["nextOffset"] != float64(1) || first["indexing"] != false || firstItem["path"] != "2020/SNOW.mp4" || firstItem["previewUrl"] != nil {
		t.Fatalf("first page=%v", first)
	}
	second := search("q=snow&limit=1&offset=1")
	secondItem := second["items"].([]any)[0].(map[string]any)
	if secondItem["path"] != "2024/snow_50%.jpg" || second["nextOffset"] != nil {
		t.Fatalf("second page=%v", second)
	}
	if result := search("q=" + url.QueryEscape("2024/snow_50%")); len(result["items"].([]any)) != 1 {
		t.Fatalf("literal filename path search result=%v", result)
	}
	if propfinds.Load() != 3 {
		t.Fatalf("queries caused extra NAS calls: %d", propfinds.Load())
	}
	if code, result := call(t, mux, "GET", "/api/v1/media-sources/webdav/"+otherSourceID+"/search?q=snow", token, nil); code != 200 || len(result["items"].([]any)) != 0 {
		t.Fatalf("search crossed source: %d %v", code, result)
	}
	if code, _ := call(t, mux, "GET", base+"/search?q=snow", "", nil); code != 401 {
		t.Fatalf("unauthenticated search=%d", code)
	}

	fail.Store(true)
	if err := a.refreshDAVIndex(context.Background(), sourceID, revision); err == nil {
		t.Fatal("failed scan reported success")
	}
	a.recordDAVIndexFailure(sourceID, revision)
	if result := search("q=snow"); len(result["items"].([]any)) != 2 || result["indexing"] != false {
		t.Fatalf("failed refresh dropped previous snapshot: %v", result)
	}
	fail.Store(false)
	removed.Store(true)
	if err := a.refreshDAVIndex(context.Background(), sourceID, revision); err != nil {
		t.Fatal(err)
	}
	if result := search("q=snow"); len(result["items"].([]any)) != 1 {
		t.Fatalf("deleted asset survived refresh: %v", result)
	}

	if _, err := a.db.Exec("UPDATE webdav_sources SET updated_at=updated_at+1 WHERE id=?", sourceID); err != nil {
		t.Fatal(err)
	}
	if result := search("q=snow"); len(result["items"].([]any)) != 0 || result["indexing"] != true {
		t.Fatalf("edited source kept old snapshot: %v", result)
	}
}

func TestWebDAVPickerOnlyAdvertisesFreshEnabledThumbnails(t *testing.T) {
	var listRequests atomic.Int32
	nas := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "PROPFIND" {
			t.Errorf("unexpected NAS request: %s", r.Method)
			return
		}
		listRequests.Add(1)
		w.WriteHeader(207)
		_, _ = fmt.Fprint(w, `<d:multistatus xmlns:d="DAV:"><d:response><d:href>/photos/a.jpg</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>7</d:getcontentlength><d:getlastmodified>today</d:getlastmodified></d:prop></d:propstat></d:response></d:multistatus>`)
	}))
	defer nas.Close()
	a, mux := testApp(t)
	sourceID, _ := addDAVPickerSource(t, a, nas.URL, "/photos", true)
	token := davPickerSession(t, mux)
	browse := "/api/v1/media-sources/webdav/" + sourceID + "/browse"
	file := filepath.Join(t.TempDir(), "preview.jpg")
	if err := os.WriteFile(file, []byte("example-thumbnail"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("INSERT INTO webdav_previews VALUES(?,?,?,?,?,?)", sourceID, "a.jpg", 7, "today", file, now()); err != nil {
		t.Fatal(err)
	}
	readThumbnail := func() string {
		t.Helper()
		status, result := call(t, mux, "GET", browse, token, nil)
		if status != 200 {
			t.Fatalf("browse=%d %v", status, result)
		}
		thumb, _ := result["items"].([]any)[0].(map[string]any)["previewUrl"].(string)
		return thumb
	}
	if thumb := readThumbnail(); !strings.HasPrefix(thumb, "/api/v1/media-sources/webdav-preview/"+sourceID+"?path=a.jpg&v=") {
		t.Fatalf("missing cache result: %q", thumb)
	}
	// A scan 30 minutes ago is still within a 6-hour schedule interval.
	if _, err := a.db.Exec("INSERT INTO webdav_preview_state(source_id,last_scan) VALUES(?,?)", sourceID, now()-(30*time.Minute).Milliseconds()); err != nil {
		t.Fatal(err)
	}
	a.scanDueWebDAVPreviews()
	if listRequests.Load() != 1 {
		t.Fatalf("preview worker returned before scan interval: %d calls", listRequests.Load())
	}
	if _, err := a.db.Exec("UPDATE webdav_previews SET remote_modified='stale' WHERE source_id=?", sourceID); err != nil {
		t.Fatal(err)
	}
	if thumb := readThumbnail(); thumb != "" {
		t.Fatalf("stale thumbnail was advertised: %s", thumb)
	}
	if _, err := a.db.Exec("UPDATE webdav_previews SET remote_modified='today' WHERE source_id=?", sourceID); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec("UPDATE webdav_sources SET preview_enabled=0 WHERE id=?", sourceID); err != nil {
		t.Fatal(err)
	}
	if thumb := readThumbnail(); thumb != "" {
		t.Fatalf("disabled thumbnail was advertised: %s", thumb)
	}
	if code, _ := call(t, mux, "GET", "/api/v1/media-sources/webdav-preview/"+sourceID+"?path=a.jpg", token, nil); code != 404 {
		t.Fatalf("disabled thumbnail status=%d", code)
	}
}
