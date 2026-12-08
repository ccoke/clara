package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"image/png"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func testCaptchaCall(t *testing.T, handler http.HandlerFunc, method, path, body, remote string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	req.RemoteAddr = remote
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	rec := httptest.NewRecorder()
	handler(rec, req)
	return rec
}

func testCaptchaToken(t *testing.T, a *app, purpose, remote string) string {
	t.Helper()
	challengeResponse := testCaptchaCall(t, a.captcha, http.MethodGet, "/api/v1/auth/captcha?type=slider&purpose="+purpose, "", remote)
	if challengeResponse.Code != http.StatusOK {
		t.Fatalf("captcha status=%d body=%s", challengeResponse.Code, challengeResponse.Body.String())
	}
	var challenge struct {
		Data struct {
			ID     string `json:"captchaId"`
			BG     string `json:"bgImage"`
			Piece  string `json:"sliderImage"`
			Y      int    `json:"sliderY"`
			Width  int    `json:"width"`
			Height int    `json:"height"`
		} `json:"data"`
	}
	if err := json.Unmarshal(challengeResponse.Body.Bytes(), &challenge); err != nil {
		t.Fatal(err)
	}
	if challenge.Data.ID == "" || !strings.HasPrefix(challenge.Data.BG, "data:image/png;base64,") || !strings.HasPrefix(challenge.Data.Piece, "data:image/png;base64,") || challenge.Data.Width != 280 || challenge.Data.Height != 155 {
		t.Fatalf("invalid challenge response: %+v", challenge.Data)
	}
	background, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(challenge.Data.BG, "data:image/png;base64,"))
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := png.Decode(bytes.NewReader(background))
	if err != nil || decoded.Bounds().Dx() != challenge.Data.Width || decoded.Bounds().Dy() != challenge.Data.Height {
		t.Fatalf("invalid background PNG: image=%v error=%v", decoded, err)
	}
	a.captchaMu.Lock()
	target := a.capturesForTestTarget(challenge.Data.ID)
	a.captchaMu.Unlock()
	r, g, b, _ := decoded.At(target, challenge.Data.Y).RGBA()
	if r < 20*257 || g < 90*257 || b < 150*257 {
		t.Fatalf("captcha target slot is not visibly marked at (%d,%d): %#v", target, challenge.Data.Y, decoded.At(target, challenge.Data.Y))
	}
	verifyBody, _ := json.Marshal(map[string]any{"captchaId": challenge.Data.ID, "type": "slider", "target": []float64{float64(target)}, "purpose": purpose})
	verifyResponse := testCaptchaCall(t, a.verifyCaptcha, http.MethodPost, "/api/v1/auth/captcha/verify", string(verifyBody), remote)
	if verifyResponse.Code != http.StatusOK {
		t.Fatalf("verify status=%d body=%s", verifyResponse.Code, verifyResponse.Body.String())
	}
	var result struct {
		Success bool `json:"success"`
		Data    struct {
			Token string `json:"authToken"`
		} `json:"data"`
	}
	if err := json.Unmarshal(verifyResponse.Body.Bytes(), &result); err != nil || !result.Success || result.Data.Token == "" {
		t.Fatalf("verification failed: body=%s err=%v", verifyResponse.Body.String(), err)
	}
	return result.Data.Token
}

func (a *app) capturesForTestTarget(id string) int {
	return a.captchas[id].targetX
}

func TestAuthCaptchaIssuesImagesAndPurposeBoundSingleUseToken(t *testing.T) {
	a := &app{captchaRequired: true, captchas: map[string]captchaChallenge{}, captchaTokens: map[string]captchaToken{}}
	remote := "192.0.2.7:4000"
	token := testCaptchaToken(t, a, "login", remote)
	if a.consumeCaptchaToken(token, "setup", httptest.NewRequest(http.MethodPost, "/", nil)) {
		t.Fatal("login token was accepted for setup")
	}
	req := httptest.NewRequest(http.MethodPost, "/", nil)
	req.RemoteAddr = remote
	if a.consumeCaptchaToken(token, "login", req) {
		t.Fatal("token was reusable after rejected purpose")
	}

	challenge := httptest.NewRequest(http.MethodGet, "/api/v1/auth/captcha?type=slider&purpose=login", nil)
	challenge.RemoteAddr = remote
	challengeResponse := httptest.NewRecorder()
	a.captcha(challengeResponse, challenge)
	var payload struct {
		Data struct {
			ID string `json:"captchaId"`
		} `json:"data"`
	}
	_ = json.Unmarshal(challengeResponse.Body.Bytes(), &payload)
	a.captchaMu.Lock()
	a.captchas[payload.Data.ID] = captchaChallenge{targetX: 100, clientIP: "192.0.2.7", purpose: "login", expires: time.Now().Add(time.Minute)}
	a.captchaMu.Unlock()
	body := `{"captchaId":"` + payload.Data.ID + `","type":"slider","target":[100],"purpose":"login"}`
	wrongIP := testCaptchaCall(t, a.verifyCaptcha, http.MethodPost, "/api/v1/auth/captcha/verify", body, "192.0.2.8:4000")
	var invalid struct {
		Success bool `json:"success"`
	}
	_ = json.Unmarshal(wrongIP.Body.Bytes(), &invalid)
	if invalid.Success {
		t.Fatal("captcha challenge was accepted from a different IP")
	}
}

func TestCaptchaTokensAreRequiredOnlyForLogin(t *testing.T) {
	a, _ := testApp(t)
	a.captchaRequired = true
	remote := "192.0.2.9:4000"
	unused := testCaptchaCall(t, a.captcha, http.MethodGet, "/api/v1/auth/captcha?type=slider&purpose=setup", "", remote)
	if unused.Code != http.StatusBadRequest {
		t.Fatalf("setup captcha status=%d", unused.Code)
	}
	setupBody := `{"login":"owner","password":"secret12"}`
	setup := testCaptchaCall(t, a.setup, http.MethodPost, "/api/v1/auth/setup", setupBody, remote)
	if setup.Code != http.StatusCreated {
		t.Fatalf("setup status=%d body=%s", setup.Code, setup.Body.String())
	}
	replay := testCaptchaCall(t, a.setup, http.MethodPost, "/api/v1/auth/setup", setupBody, remote)
	if replay.Code != http.StatusConflict {
		t.Fatalf("repeated setup status=%d", replay.Code)
	}
	missingLogin := testCaptchaCall(t, a.login, http.MethodPost, "/api/v1/auth/login", `{"login":"owner","password":"secret12","client":"app"}`, remote)
	if missingLogin.Code != http.StatusForbidden {
		t.Fatalf("login without captcha status=%d", missingLogin.Code)
	}

	loginToken := testCaptchaToken(t, a, "login", remote)
	loginBody, _ := json.Marshal(map[string]string{"login": "owner", "password": "wrong", "client": "app", "captchaToken": loginToken})
	failedLogin := testCaptchaCall(t, a.login, http.MethodPost, "/api/v1/auth/login", string(loginBody), remote)
	if failedLogin.Code != http.StatusUnauthorized {
		t.Fatalf("bad password status=%d", failedLogin.Code)
	}
	replayedLogin := testCaptchaCall(t, a.login, http.MethodPost, "/api/v1/auth/login", string(loginBody), remote)
	if replayedLogin.Code != http.StatusForbidden {
		t.Fatalf("replayed login token status=%d", replayedLogin.Code)
	}

	loginToken = testCaptchaToken(t, a, "login", remote)
	loginBody, _ = json.Marshal(map[string]string{"login": "owner", "password": "secret12", "client": "app", "captchaToken": loginToken})
	login := testCaptchaCall(t, a.login, http.MethodPost, "/api/v1/auth/login", string(loginBody), remote)
	if login.Code != http.StatusOK {
		t.Fatalf("login status=%d body=%s", login.Code, login.Body.String())
	}
}

func TestExpiredCaptchaChallengeCannotBeVerified(t *testing.T) {
	a := &app{captchaRequired: true, captchas: map[string]captchaChallenge{"expired": {targetX: 100, expires: time.Now().Add(-time.Second), clientIP: "192.0.2.10", purpose: "login"}}, captchaTokens: map[string]captchaToken{}}
	response := testCaptchaCall(t, a.verifyCaptcha, http.MethodPost, "/api/v1/auth/captcha/verify", `{"captchaId":"expired","type":"slider","target":[100],"purpose":"login"}`, "192.0.2.10:4000")
	var result struct {
		Success bool `json:"success"`
	}
	if err := json.Unmarshal(response.Body.Bytes(), &result); err != nil || result.Success {
		t.Fatalf("expired challenge accepted: body=%s error=%v", response.Body.String(), err)
	}
}

func TestSetupEnforcesUnifiedUsernameAndPasswordRules(t *testing.T) {
	a, _ := testApp(t)
	for _, input := range []map[string]string{
		{"login": "ab", "password": "secret12"},
		{"login": "bad name", "password": "secret12"},
		{"login": strings.Repeat("a", 65), "password": "secret12"},
		{"login": "owner", "password": "secret1"},
	} {
		encoded, _ := json.Marshal(input)
		response := testCaptchaCall(t, a.setup, http.MethodPost, "/api/v1/auth/setup", string(encoded), "192.0.2.11:4000")
		if response.Code != http.StatusBadRequest {
			t.Errorf("invalid setup fields accepted (%+v): status=%d body=%s", input, response.Code, response.Body.String())
		}
	}
	valid := testCaptchaCall(t, a.setup, http.MethodPost, "/api/v1/auth/setup", `{"login":"owner-1","password":"secret12"}`, "192.0.2.11:4000")
	if valid.Code != http.StatusCreated {
		t.Fatalf("valid setup fields rejected: status=%d body=%s", valid.Code, valid.Body.String())
	}
}
