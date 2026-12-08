package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image/jpeg"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestAICopyUsesAuthorizedPhotosAndVideoFrames(t *testing.T) {
	for _, bin := range []string{"ffmpeg", "ffprobe"} {
		if _, err := exec.LookPath(bin); err != nil {
			t.Skipf("%s unavailable", bin)
		}
	}
	dir := t.TempDir()
	photoPath, videoPath := filepath.Join(dir, "photo"), filepath.Join(dir, "video")
	sample, err := aiCopySampleImage()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(photoPath, sample, 0600); err != nil {
		t.Fatal(err)
	}
	if out, err := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:s=128x96:r=10:d=2",
		"-c:v", "mpeg4", "-threads", "1", "-f", "mp4", videoPath).CombinedOutput(); err != nil {
		t.Fatalf("video fixture: %v %s", err, out)
	}

	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	token := login["token"].(string)
	var owner string
	if err := a.db.QueryRow("SELECT id FROM users WHERE login='owner'").Scan(&owner); err != nil {
		t.Fatal(err)
	}
	for id, file := range map[string][2]string{"photo": {photoPath, "a.jpg"}, "video": {videoPath, "b.mp4"}} {
		if _, err := a.db.Exec("INSERT INTO media_files VALUES(?,?,?,?,?,?)", id, owner, file[1], file[0], 1, now()); err != nil {
			t.Fatal(err)
		}
	}
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload struct {
			Messages []struct {
				Content []struct {
					Type     string
					ImageURL struct{ URL string } `json:"image_url"`
					Source   struct{ Data string }
				}
			}
		}
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil || len(payload.Messages) != 1 || len(payload.Messages[0].Content) != 5 {
			t.Errorf("expected one prompt, one photo and three frames: %v", err)
			w.WriteHeader(400)
			return
		}
		for _, part := range payload.Messages[0].Content[1:] {
			var data string
			switch r.URL.Path {
			case "/v1/chat/completions":
				data = strings.TrimPrefix(part.ImageURL.URL, "data:image/jpeg;base64,")
			case "/v1/messages":
				data = part.Source.Data
			}
			encoded, err := base64.StdEncoding.DecodeString(data)
			if err != nil {
				t.Error(err)
				continue
			}
			if _, err := jpeg.Decode(bytes.NewReader(encoded)); err != nil {
				t.Errorf("invalid JPEG: %v", err)
			}
		}
		if r.URL.Path == "/v1/messages" {
			fmt.Fprint(w, `{"content":[{"text":"Generated"}]}`)
		} else {
			fmt.Fprint(w, `{"choices":[{"message":{"content":"Generated"}}]}`)
		}
	}))
	defer upstream.Close()
	cipher, err := a.seal("sample-key")
	if err != nil {
		t.Fatal(err)
	}
	taskPath := "/api/v1/ai/copy/tasks"
	for _, provider := range []string{"openai", "anthropic"} {
		config, _ := json.Marshal(map[string]string{"provider": provider, "endpoint": upstream.URL + "/v1", "model": "test-model"})
		if _, err := a.db.Exec("INSERT OR REPLACE INTO integration_configs VALUES('ai-copy',1,?,?,?)", string(config), cipher, now()); err != nil {
			t.Fatal(err)
		}
		if code, _ := call(t, mux, "POST", taskPath, token, map[string]any{"mediaIds": []string{"unknown"}}); code != 403 {
			t.Fatalf("inaccessible attachment: HTTP %d", code)
		}
		input := aiCopyTaskInput{MediaIDs: []string{"photo", "video"}}
		if code, result := call(t, mux, "POST", taskPath, token, input); code != 202 {
			t.Fatalf("media-only enqueue: HTTP %d, %v", code, result)
		}
		result, err := a.runAICopy(context.Background(), owner, input)
		if err != nil || result["text"] != "Generated" {
			t.Fatalf("%s: %v %v", provider, result, err)
		}
	}
}
