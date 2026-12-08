package main

import (
	"bytes"
	"image"
	"image/png"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestAccountProfile(t *testing.T) {
	a, mux := testApp(t)
	mux.HandleFunc("/api/v1/auth/profile", a.profile)
	mux.HandleFunc("/api/v1/auth/profile/avatar", a.profileAvatar)
	mux.HandleFunc("/api/v1/auth/profile/password", a.profilePassword)
	const profile = "/api/v1/auth/profile"
	if code, _ := call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{
		"login": "owner", "password": "old-pass", "name": "Owner",
	}); code != 201 {
		t.Fatalf("setup: %d", code)
	}
	login := func(account, password string) (int, map[string]any) {
		return call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{
			"login": account, "password": password, "client": "app",
		})
	}
	_, session := login("owner", "old-pass")
	_, otherSession := login("owner", "old-pass")
	token, otherToken := session["token"].(string), otherSession["token"].(string)
	if code, _ := call(t, mux, "PATCH", profile, token, map[string]string{"login": "new-owner", "name": "New Name"}); code != 400 {
		t.Fatalf("profile accepted changed login: %d", code)
	}
	if code, user := call(t, mux, "PATCH", profile, token, map[string]string{"name": "New Name"}); code != 200 || user["login"] != "owner" || user["name"] != "New Name" {
		t.Fatalf("update profile: %d %v", code, user)
	}
	change := func(current string) int {
		code, _ := call(t, mux, "PATCH", profile+"/password", token, map[string]string{"currentPassword": current, "newPassword": "new-pass"})
		return code
	}
	if code := change("wrong"); code != 400 {
		t.Fatalf("wrong password: %d", code)
	}
	if code := change("old-pass"); code != 200 {
		t.Fatalf("change password: %d", code)
	}
	if code, _ := call(t, mux, "GET", "/api/v1/auth/me", otherToken, nil); code != 401 {
		t.Fatalf("old session remained valid: %d", code)
	}
	if code, _ := login("owner", "old-pass"); code != 401 {
		t.Fatalf("old password remained valid: %d", code)
	}
	if code, _ := login("owner", "new-pass"); code != 200 {
		t.Fatalf("new password login: %d", code)
	}

	var imageBytes bytes.Buffer
	if err := png.Encode(&imageBytes, image.NewRGBA(image.Rect(0, 0, 4, 4))); err != nil {
		t.Fatal(err)
	}
	avatar := func(method, auth string, data []byte) *httptest.ResponseRecorder {
		request := httptest.NewRequest(method, profile+"/avatar", bytes.NewReader(data))
		request.Header.Set("Authorization", "Bearer "+auth)
		response := httptest.NewRecorder()
		mux.ServeHTTP(response, request)
		return response
	}
	if response := avatar(http.MethodPut, token, []byte("<html>")); response.Code != 400 {
		t.Fatalf("avatar accepted non-image bytes: %d", response.Code)
	}
	if response := avatar(http.MethodPut, token, imageBytes.Bytes()); response.Code != 200 {
		t.Fatalf("avatar upload: %d %s", response.Code, response.Body)
	}
	if code, user := call(t, mux, "GET", "/api/v1/auth/me", token, nil); code != 200 || user["avatarVersion"] == nil {
		t.Fatalf("current session and avatar revision: %d %v", code, user)
	}
	if response := avatar(http.MethodGet, "", nil); response.Code != 401 {
		t.Fatalf("anonymous avatar access: %d", response.Code)
	}
	if response := avatar(http.MethodGet, token, nil); response.Code != 200 || !bytes.Equal(response.Body.Bytes(), imageBytes.Bytes()) {
		t.Fatalf("read avatar: %d", response.Code)
	}
	if response := avatar(http.MethodDelete, token, nil); response.Code != 200 {
		t.Fatalf("delete avatar: %d", response.Code)
	}
	if response := avatar(http.MethodGet, token, nil); response.Code != 404 {
		t.Fatalf("read removed avatar: %d", response.Code)
	}
}
