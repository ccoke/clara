package main

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/bcrypt"
)

const securityAdminIP = "192.0.2.10"
const securityTrustedIP = "192.0.2.11"
const securityOutsideIP = "203.0.113.12"

func securityRequest(t *testing.T, mux http.Handler, method, route, token, ip string, input any) (int, map[string]any) {
	t.Helper()
	var raw []byte
	if input != nil {
		var err error
		if raw, err = json.Marshal(input); err != nil {
			t.Fatal(err)
		}
	}
	request := httptest.NewRequest(method, route, bytes.NewReader(raw))
	request.RemoteAddr = ip + ":51111"
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	response := httptest.NewRecorder()
	mux.ServeHTTP(response, request)
	var result map[string]any
	if err := json.Unmarshal(response.Body.Bytes(), &result); err != nil {
		t.Fatalf("%s %s: status=%d body=%s: %v", method, route, response.Code, response.Body.String(), err)
	}
	return response.Code, result
}

func securityFixture(t *testing.T, a *app, mux http.Handler) string {
	t.Helper()
	hash, err := bcrypt.GenerateFromPassword([]byte("test-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	_, err = a.db.Exec("INSERT INTO users VALUES('admin','owner','Owner',?,'administrator',?),('member','member','Member',?,'member',?)",
		string(hash), now(), string(hash), now())
	if err != nil {
		t.Fatal(err)
	}
	if code, result := securitySignIn(t, mux, securityAdminIP, "test-password"); code == http.StatusOK {
		return result["token"].(string)
	}
	t.Fatal("unable to log in as fixture administrator")
	return ""
}

func securitySignIn(t *testing.T, mux http.Handler, ip, password string) (int, map[string]any) {
	t.Helper()
	return securityRequest(t, mux, http.MethodPost, "/api/v1/auth/login", "", ip,
		map[string]string{"login": "owner", "password": password, "client": "app"})
}

func securityExpect(t *testing.T, wantStatus int, wantCode string, status int, result map[string]any) {
	t.Helper()
	if status != wantStatus || (wantCode != "" && result["code"] != wantCode) {
		t.Fatalf("expected %d %q, got %d %#v", wantStatus, wantCode, status, result)
	}
}

func TestLoginSecurityAllowlistAndManualBan(t *testing.T) {
	a, mux := testApp(t)
	t.Cleanup(func() { a.db.Close() })
	token := securityFixture(t, a, mux)

	status, result := securityRequest(t, mux, http.MethodGet, loginSecurityPrefix+"login-events", "", securityAdminIP, nil)
	securityExpect(t, http.StatusUnauthorized, "", status, result)
	member, err := a.createSession("member")
	if err != nil {
		t.Fatal(err)
	}
	status, result = securityRequest(t, mux, http.MethodGet, loginSecurityPrefix+"login-events", member, securityAdminIP, nil)
	securityExpect(t, http.StatusForbidden, "", status, result)

	policy := loginIPPolicy{Version: 1, AllowlistEnabled: true, AutoBanEnabled: true,
		Threshold: 8, WindowMinutes: 15, BanMinutes: 15, Allowlist: []loginAllowRule{{CIDR: "::ffff:192.0.2.0/120", Note: "Office"}}}
	status, result = securityRequest(t, mux, http.MethodPut, loginSecurityPrefix+"ip-policy", token, securityAdminIP, policy)
	securityExpect(t, http.StatusForbidden, "reauth_required", status, result)
	status, result = securityRequest(t, mux, http.MethodPost, loginSecurityPrefix+"reauth", token, securityAdminIP,
		map[string]string{"password": "test-password"})
	securityExpect(t, http.StatusOK, "", status, result)
	status, result = securityRequest(t, mux, http.MethodPut, loginSecurityPrefix+"ip-policy", token, securityAdminIP, policy)
	securityExpect(t, http.StatusOK, "", status, result)
	if result["version"] != float64(2) || result["allowlist"].([]any)[0].(map[string]any)["cidr"] != "192.0.2.0/24" {
		t.Fatalf("policy is not normalized or versioned: %#v", result)
	}

	status, result = securityRequest(t, mux, http.MethodPut, loginSecurityPrefix+"ip-policy", token, securityAdminIP, policy)
	securityExpect(t, http.StatusConflict, "policy_conflict", status, result)
	policy.Version = 2
	policy.Allowlist[0].CIDR = "203.0.113.0/24"
	status, result = securityRequest(t, mux, http.MethodPut, loginSecurityPrefix+"ip-policy", token, securityAdminIP, policy)
	securityExpect(t, http.StatusBadRequest, "would_lock_self", status, result)
	status, result = securitySignIn(t, mux, securityOutsideIP, "test-password")
	securityExpect(t, http.StatusForbidden, "ip_not_allowed", status, result)
	if _, ok := result["token"]; ok {
		t.Fatal("denied login returned a session token")
	}
	status, result = securityRequest(t, mux, http.MethodGet, "/api/v1/auth/me", token, securityOutsideIP, nil)
	securityExpect(t, http.StatusOK, "", status, result)

	ban := func(ip string) (int, map[string]any) {
		return securityRequest(t, mux, http.MethodPost, loginSecurityPrefix+"ip-bans", token, securityAdminIP,
			map[string]any{"ip": ip, "durationMinutes": 15})
	}
	status, result = ban(securityAdminIP)
	securityExpect(t, http.StatusBadRequest, "would_lock_self", status, result)
	status, result = ban(securityTrustedIP)
	securityExpect(t, http.StatusOK, "", status, result)
	banID := result["id"].(string)
	status, result = ban(securityTrustedIP)
	securityExpect(t, http.StatusConflict, "already_banned", status, result)
	for i := 0; i < 2; i++ {
		status, result = securitySignIn(t, mux, securityTrustedIP, "test-password")
		securityExpect(t, http.StatusForbidden, "ip_banned", status, result)
	}
	status, result = securityRequest(t, mux, http.MethodDelete, loginSecurityPrefix+"ip-bans/"+banID, token, securityAdminIP, nil)
	securityExpect(t, http.StatusOK, "", status, result)
	status, result = securitySignIn(t, mux, securityTrustedIP, "test-password")
	securityExpect(t, http.StatusOK, "", status, result)
	status, result = securityRequest(t, mux, http.MethodGet, loginSecurityPrefix+"login-events?result=ip_banned&ip="+securityTrustedIP,
		token, securityAdminIP, nil)
	securityExpect(t, http.StatusOK, "", status, result)
	events := result["items"].([]any)
	if len(events) > 2 || len(events) == 0 {
		t.Fatalf("banned login records missing: %#v", events)
	}
	var count float64
	for _, entry := range events {
		count += entry.(map[string]any)["count"].(float64)
	}
	if count != 2 {
		t.Fatalf("banned login attempts count %#v", events)
	}
}

func TestLoginSecurityAutomaticBanUsesConfiguredFailuresAndWindow(t *testing.T) {
	a, mux := testApp(t)
	t.Cleanup(func() { a.db.Close() })
	token := securityFixture(t, a, mux)
	status, result := securityRequest(t, mux, http.MethodPost, loginSecurityPrefix+"reauth", token, securityAdminIP,
		map[string]string{"password": "test-password"})
	securityExpect(t, http.StatusOK, "", status, result)
	policy := loginIPPolicy{Version: 1, AutoBanEnabled: false, Threshold: 2, WindowMinutes: 5, BanMinutes: 3}
	status, result = securityRequest(t, mux, http.MethodPut, loginSecurityPrefix+"ip-policy", token, securityAdminIP, policy)
	securityExpect(t, http.StatusOK, "", status, result)
	for i := 0; i < 2; i++ {
		status, result = securitySignIn(t, mux, securityOutsideIP, "bad-password")
		securityExpect(t, http.StatusUnauthorized, "invalid_credentials", status, result)
	}
	status, result = securitySignIn(t, mux, securityOutsideIP, "test-password")
	securityExpect(t, http.StatusOK, "", status, result)

	policy.Version, policy.AutoBanEnabled = 2, true
	status, result = securityRequest(t, mux, http.MethodPut, loginSecurityPrefix+"ip-policy", token, securityAdminIP, policy)
	securityExpect(t, http.StatusOK, "", status, result)
	if _, err := a.db.Exec("INSERT INTO login_ip_failures VALUES(?,?)", securityTrustedIP, now()-(6*time.Minute).Milliseconds()); err != nil {
		t.Fatal(err)
	}
	status, result = securitySignIn(t, mux, securityTrustedIP, "bad-password")
	securityExpect(t, http.StatusUnauthorized, "invalid_credentials", status, result)
	status, result = securityRequest(t, mux, http.MethodGet, loginSecurityPrefix+"ip-bans", token, securityAdminIP, nil)
	securityExpect(t, http.StatusOK, "", status, result)
	if len(result["items"].([]any)) != 0 {
		t.Fatalf("failure outside configured window should not count: %#v", result)
	}
	status, result = securitySignIn(t, mux, securityTrustedIP, "bad-password")
	securityExpect(t, http.StatusUnauthorized, "invalid_credentials", status, result)
	status, result = securitySignIn(t, mux, securityTrustedIP, "test-password")
	securityExpect(t, http.StatusForbidden, "ip_banned", status, result)
	var created, expires int64
	if err := a.db.QueryRow("SELECT created_at,expires_at FROM login_ip_bans WHERE ip=? AND kind='automatic'", securityTrustedIP).Scan(&created, &expires); err != nil {
		t.Fatal(err)
	}
	if expires-created != (3 * time.Minute).Milliseconds() {
		t.Fatalf("configured ban expiry ignored: created %d expires %d", created, expires)
	}
	if _, err := a.db.Exec("UPDATE login_ip_bans SET expires_at=? WHERE ip=?", now()-1, securityTrustedIP); err != nil {
		t.Fatal(err)
	}
	status, result = securitySignIn(t, mux, securityTrustedIP, "test-password")
	securityExpect(t, http.StatusOK, "", status, result)
}

func TestLoginSecurityUsesOnlyTrustedForwarding(t *testing.T) {
	proxies, err := loginTrustedProxies("10.0.0.10, 10.0.1.2")
	if err != nil {
		t.Fatal(err)
	}
	a := &app{loginProxies: proxies}
	request := httptest.NewRequest(http.MethodGet, "/", nil)
	request.RemoteAddr = "10.0.0.10:50000"
	request.Header.Set("X-Forwarded-For", "198.51.100.99, ::ffff:192.0.2.11, 10.0.1.2")
	request.Header.Set("X-Forwarded-Proto", "https")
	source := a.loginSource(request)
	if source.IP != securityTrustedIP || source.Mode != "trusted_proxy" || !source.Verified || !source.secure {
		t.Fatalf("source from trusted chain: %#v", source)
	}
	request.RemoteAddr = securityOutsideIP + ":51111"
	source = a.loginSource(request)
	if source.IP != securityOutsideIP || source.Mode != "direct" || !source.Verified || source.secure {
		t.Fatalf("source from untrusted peer: %#v", source)
	}
	request.RemoteAddr = "10.0.0.10:50000"
	request.Header.Del("X-Forwarded-For")
	source = a.loginSource(request)
	if source.IP != "" || source.Mode != "unverified" || source.Verified {
		t.Fatalf("missing trusted forwarding accepted: %#v", source)
	}
}

func TestLoginSecurityUnknownProxyDoesNotGetBannedAsClient(t *testing.T) {
	a, mux := testApp(t)
	t.Cleanup(func() { a.db.Close() })
	token := securityFixture(t, a, mux)
	proxyLogin := func() (int, map[string]any) {
		r := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login",
			strings.NewReader(`{"login":"owner","password":"test-password","client":"app"}`))
		r.RemoteAddr = "10.0.0.1:51111"
		r.Header.Set("X-Forwarded-For", securityOutsideIP)
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, r)
		var result map[string]any
		if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil {
			t.Fatal(err)
		}
		return w.Code, result
	}
	// An unconfigured ingress retains pre-upgrade behavior while policy is off.
	status, result := proxyLogin()
	securityExpect(t, http.StatusOK, "", status, result)

	status, result = securityRequest(t, mux, http.MethodPost, loginSecurityPrefix+"reauth", token, securityAdminIP,
		map[string]string{"password": "test-password"})
	securityExpect(t, http.StatusOK, "", status, result)
	policy := loginIPPolicy{Version: 1, AutoBanEnabled: true, Threshold: 2, WindowMinutes: 5, BanMinutes: 3}
	status, result = securityRequest(t, mux, http.MethodPut, loginSecurityPrefix+"ip-policy", token, securityAdminIP, policy)
	securityExpect(t, http.StatusOK, "", status, result)
	status, result = proxyLogin()
	securityExpect(t, http.StatusForbidden, "ip_not_allowed", status, result)
	var ip, reason string
	if err := a.db.QueryRow("SELECT ip,reason FROM login_events WHERE result='ip_not_allowed'").Scan(&ip, &reason); err != nil {
		t.Fatal(err)
	}
	if ip != "" || reason != "无法确认来源 IP" {
		t.Fatalf("unresolved client was misidentified: IP %q, reason %q", ip, reason)
	}
}

func TestLoginSecurityEventCursorAndHostRecovery(t *testing.T) {
	a, mux := testApp(t)
	t.Cleanup(func() { a.db.Close() })
	token := securityFixture(t, a, mux)
	sameTime := now()
	for i := 0; i < 52; i++ {
		if err := writeLoginEvent(a.db, sameTime, "owner", securityOutsideIP, "app", "success", "", false); err != nil {
			t.Fatal(err)
		}
	}
	path := loginSecurityPrefix + "login-events?ip=" + securityOutsideIP
	status, result := securityRequest(t, mux, http.MethodGet, path, token, securityAdminIP, nil)
	securityExpect(t, http.StatusOK, "", status, result)
	if len(result["items"].([]any)) != 50 || result["nextCursor"] == "" {
		t.Fatalf("first page len=%d cursor=%v", len(result["items"].([]any)), result["nextCursor"])
	}
	status, result = securityRequest(t, mux, http.MethodGet, path+"&cursor="+result["nextCursor"].(string), token, securityAdminIP, nil)
	securityExpect(t, http.StatusOK, "", status, result)
	if len(result["items"].([]any)) != 2 || result["nextCursor"] != "" {
		t.Fatalf("second page %#v", result)
	}
	if _, err := a.db.Exec("UPDATE login_ip_policy SET allowlist_enabled=1,allowlist_json=?,auto_ban_enabled=1,version=4", `[{"cidr":"192.0.2.0/24","note":""}]`); err != nil {
		t.Fatal(err)
	}
	if _, err := a.db.Exec(`INSERT INTO login_ip_bans VALUES('ban-fixture',?,'manual','test',?,?),
		('auto-fixture',?,'automatic','test',?,?)`, securityOutsideIP, sameTime, sameTime+60000,
		securityTrustedIP, sameTime, sameTime+60000); err != nil {
		t.Fatal(err)
	}

	data := t.TempDir()
	file := filepath.Join(data, "clara.db")
	if _, err := a.db.Exec("VACUUM INTO '" + strings.ReplaceAll(file, "'", "''") + "'"); err != nil {
		t.Fatal(err)
	}
	if err := runLoginSecurityCommand(data, []string{"disable-allowlist"}); err != nil {
		t.Fatal(err)
	}
	if err := runLoginSecurityCommand(data, []string{"disable-auto-ban"}); err != nil {
		t.Fatal(err)
	}
	if err := runLoginSecurityCommand(data, []string{"unban", "::ffff:" + securityOutsideIP}); err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite", file)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	policy, err := readLoginPolicy(db)
	if err != nil || policy.AllowlistEnabled || policy.AutoBanEnabled || policy.Version != 6 || len(policy.Allowlist) != 1 {
		t.Fatalf("host recovery lost policy rules: %#v, %v", policy, err)
	}
	var bans, audits int
	if err := db.QueryRow("SELECT count(*) FROM login_ip_bans").Scan(&bans); err != nil || bans != 0 {
		t.Fatalf("host recovery bans=%d err=%v", bans, err)
	}
	if err := db.QueryRow("SELECT count(*) FROM login_security_audit WHERE actor='host'").Scan(&audits); err != nil || audits != 3 {
		t.Fatalf("host audit count=%d err=%v", audits, err)
	}
}
