package main

import (
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/netip"
	"strings"
	"time"

	"golang.org/x/crypto/bcrypt"
)

const loginSecurityMigration = `
CREATE TABLE login_ip_policy (
    id INTEGER PRIMARY KEY CHECK(id=1), version INTEGER NOT NULL,
    allowlist_enabled INTEGER NOT NULL, allowlist_json TEXT NOT NULL,
    auto_ban_enabled INTEGER NOT NULL, threshold INTEGER NOT NULL,
    window_minutes INTEGER NOT NULL, ban_minutes INTEGER NOT NULL
);
INSERT INTO login_ip_policy VALUES(1,1,0,'[]',0,8,15,15);
CREATE TABLE login_ip_bans (
    id TEXT PRIMARY KEY, ip TEXT NOT NULL UNIQUE, kind TEXT NOT NULL,
    reason TEXT NOT NULL, created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL
);
CREATE INDEX login_ip_bans_expires ON login_ip_bans(expires_at);
CREATE TABLE login_ip_failures (
    ip TEXT NOT NULL, at INTEGER NOT NULL
);
CREATE INDEX login_ip_failures_ip_at ON login_ip_failures(ip,at);
CREATE INDEX login_ip_failures_at ON login_ip_failures(at);
CREATE TABLE login_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
    account TEXT NOT NULL, ip TEXT NOT NULL, client TEXT NOT NULL,
    result TEXT NOT NULL, reason TEXT NOT NULL, count INTEGER NOT NULL DEFAULT 1,
    bucket INTEGER
);
CREATE INDEX login_events_at_id ON login_events(at,id);
CREATE INDEX login_events_ip_at ON login_events(ip,at);
CREATE INDEX login_events_account_at ON login_events(account,at);
CREATE UNIQUE INDEX login_events_rejections ON login_events(bucket,ip,client,result);
CREATE TABLE login_security_audit (
    id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
    actor TEXT NOT NULL, action TEXT NOT NULL, target TEXT NOT NULL
);
CREATE INDEX login_security_audit_at ON login_security_audit(at);
CREATE TABLE login_security_reauth (
    token TEXT PRIMARY KEY REFERENCES sessions(token) ON DELETE CASCADE, at INTEGER NOT NULL
);`

const loginRetention = 90 * 24 * time.Hour
const loginSecurityRecent = 10 * time.Minute
const maxLoginBody = 64 << 10

// A real bcrypt comparison keeps unknown accounts on the normal verification path.
const unknownLoginHash = "$2a$10$N9qo8uLOickgx2ZMRZoMyeIjZAgcfl7p92ldGxad68LJZdL17lhWy"

var loginPasswordChecks = make(chan struct{}, 8)

type loginAllowRule struct {
	CIDR string `json:"cidr"`
	Note string `json:"note"`
}

type loginIPPolicy struct {
	Version          int64            `json:"version"`
	AllowlistEnabled bool             `json:"allowlistEnabled"`
	Allowlist        []loginAllowRule `json:"allowlist"`
	AutoBanEnabled   bool             `json:"autoBanEnabled"`
	Threshold        int              `json:"threshold"`
	WindowMinutes    int              `json:"windowMinutes"`
	BanMinutes       int              `json:"banMinutes"`
}

type loginSource struct {
	IP       string `json:"ip"`
	Mode     string `json:"mode"`
	Verified bool   `json:"verified"`
	peer     string
	secure   bool
}

func cleanLoginIP(address string) (netip.Addr, error) {
	ip, err := netip.ParseAddr(address)
	if err != nil || ip.Zone() != "" {
		return netip.Addr{}, fmt.Errorf("invalid IP")
	}
	return ip.Unmap(), nil
}

func cleanLoginPrefix(value string) (netip.Prefix, error) {
	value = strings.TrimSpace(value)
	if ip, err := cleanLoginIP(value); err == nil {
		return netip.PrefixFrom(ip, ip.BitLen()), nil
	}
	prefix, err := netip.ParsePrefix(value)
	if err != nil {
		return netip.Prefix{}, err
	}
	if prefix.Addr().Is4In6() {
		if prefix.Bits() < 96 {
			return netip.Prefix{}, fmt.Errorf("invalid mapped IPv4 prefix")
		}
		prefix = netip.PrefixFrom(prefix.Addr().Unmap(), prefix.Bits()-96)
	}
	return prefix.Masked(), nil
}

func loginTrustedProxies(value string) ([]netip.Prefix, error) {
	if strings.TrimSpace(value) == "" {
		return nil, nil
	}
	var proxies []netip.Prefix
	for _, part := range strings.Split(value, ",") {
		prefix, err := cleanLoginPrefix(part)
		if err != nil || prefix.Bits() == 0 {
			return nil, fmt.Errorf("CLARA_TRUSTED_PROXIES contains an invalid address or unrestricted prefix: %q", part)
		}
		proxies = append(proxies, prefix)
	}
	return proxies, nil
}

func (a *app) trustedLoginProxy(ip netip.Addr) bool {
	for _, prefix := range a.loginProxies {
		if prefix.Contains(ip) {
			return true
		}
	}
	return false
}

func (a *app) loginSource(r *http.Request) loginSource {
	rawPeer := r.RemoteAddr
	if peer, err := netip.ParseAddrPort(rawPeer); err == nil {
		rawPeer = peer.Addr().WithZone("").String()
	}
	peer, err := cleanLoginIP(rawPeer)
	if err != nil {
		return loginSource{Mode: "unverified", secure: r.TLS != nil}
	}
	out := loginSource{peer: peer.String(), secure: r.TLS != nil, Mode: "unverified"}
	forwarded := strings.Join(r.Header.Values("X-Forwarded-For"), ",")
	if !a.trustedLoginProxy(peer) {
		// A private peer advertising proxy headers may be an unconfigured ingress.
		// Its peer address is still shown, but is unsuitable for enabling restrictions.
		out.IP = peer.String()
		if (peer.IsPrivate() || peer.IsLoopback() || peer.IsLinkLocalUnicast()) &&
			(forwarded != "" || r.Header.Get("Forwarded") != "" || r.Header.Get("X-Real-IP") != "") {
			return out
		}
		out.Mode, out.Verified = "direct", true
		return out
	}
	if len(forwarded) > 2048 {
		return out
	}
	hops := strings.Split(forwarded, ",")
	if len(hops) > 16 {
		return out
	}
	for i := len(hops) - 1; i >= 0; i-- {
		hop, err := cleanLoginIP(strings.TrimSpace(hops[i]))
		if err != nil {
			return out
		}
		if !a.trustedLoginProxy(hop) {
			out.IP, out.Mode, out.Verified = hop.String(), "trusted_proxy", true
			proto := r.Header.Values("X-Forwarded-Proto")
			if len(proto) == 1 && strings.EqualFold(strings.TrimSpace(proto[0]), "https") {
				out.secure = true
			}
			return out
		}
	}
	return out
}

func (source loginSource) addressKey() string {
	if source.IP != "" {
		return source.IP
	}
	return "unverified:" + source.peer
}

func loginClientLabel(r *http.Request, value string) string {
	switch value {
	case "app", "web":
		return value
	}
	if strings.Contains(r.UserAgent(), "Mozilla/") {
		return "web"
	}
	return "unknown"
}

func (source loginSource) auditIP() string {
	if source.Verified {
		return source.IP
	}
	return ""
}

func (source loginSource) denialReason(result string) string {
	if result == "ip_not_allowed" && !source.Verified {
		return "无法确认来源 IP"
	}
	return ""
}

type loginSecurityDB interface {
	QueryRow(string, ...any) *sql.Row
	Exec(string, ...any) (sql.Result, error)
}

func readLoginPolicy(db loginSecurityDB) (loginIPPolicy, error) {
	var p loginIPPolicy
	var allowlist string
	err := db.QueryRow(`SELECT version,allowlist_enabled,allowlist_json,
		auto_ban_enabled,threshold,window_minutes,ban_minutes FROM login_ip_policy WHERE id=1`).Scan(
		&p.Version, &p.AllowlistEnabled, &allowlist, &p.AutoBanEnabled, &p.Threshold, &p.WindowMinutes, &p.BanMinutes)
	if err == nil {
		err = json.Unmarshal([]byte(allowlist), &p.Allowlist)
	}
	return p, err
}

func (p loginIPPolicy) allows(source loginSource) bool {
	if !p.AllowlistEnabled {
		return true
	}
	if !source.Verified {
		return false
	}
	ip, err := netip.ParseAddr(source.IP)
	if err != nil {
		return false
	}
	for _, rule := range p.Allowlist {
		if prefix, err := netip.ParsePrefix(rule.CIDR); err == nil && prefix.Contains(ip) {
			return true
		}
	}
	return false
}

func checkLoginIP(db loginSecurityDB, source loginSource, at int64) (loginIPPolicy, string, error) {
	if source.Verified {
		var banned bool
		if err := db.QueryRow("SELECT EXISTS(SELECT 1 FROM login_ip_bans WHERE ip=? AND expires_at>?)", source.IP, at).Scan(&banned); err != nil {
			return loginIPPolicy{}, "", err
		}
		if banned {
			return loginIPPolicy{}, "ip_banned", nil
		}
	}
	p, err := readLoginPolicy(db)
	if err != nil {
		return p, "", err
	}
	if !p.allows(source) {
		return p, "ip_not_allowed", nil
	}
	if !source.Verified {
		// Do not let an unresolved proxy or a direct client adding proxy headers
		// evade address-based protection, or use the proxy address as a client.
		var hasActiveBan bool
		if err := db.QueryRow("SELECT EXISTS(SELECT 1 FROM login_ip_bans WHERE expires_at>?)", at).Scan(&hasActiveBan); err != nil {
			return p, "", err
		}
		if p.AutoBanEnabled || hasActiveBan {
			return p, "ip_not_allowed", nil
		}
	}
	return p, "", nil
}

func writeLoginEvent(db loginSecurityDB, at int64, account, ip, client, result, reason string, aggregate bool) error {
	var bucket any
	if aggregate {
		bucket = at / 60000
	}
	_, err := db.Exec(`INSERT INTO login_events(at,account,ip,client,result,reason,bucket) VALUES(?,?,?,?,?,?,?)
		ON CONFLICT(bucket,ip,client,result) DO UPDATE SET count=MIN(count+1,2147483647)`,
		at, account, ip, client, result, reason, bucket)
	return err
}

func writeLoginSecurityAudit(db loginSecurityDB, actor, action, target string, at int64) error {
	_, err := db.Exec("INSERT INTO login_security_audit(at,actor,action,target) VALUES(?,?,?,?)", at, actor, action, target)
	return err
}

func (a *app) loginTransaction(run func(*sql.Tx) error) error {
	a.loginMu.Lock()
	defer a.loginMu.Unlock()
	for attempt := 0; ; attempt++ {
		tx, err := a.db.Begin()
		if err == nil {
			if err = run(tx); err == nil {
				err = tx.Commit()
			}
			_ = tx.Rollback()
		}
		if !isSQLiteBusy(err) || attempt == 5 {
			return err
		}
		time.Sleep(time.Duration(25*(1<<attempt)) * time.Millisecond)
	}
}

func recordLoginFailure(tx *sql.Tx, policy loginIPPolicy, source loginSource, at int64, account, client string) error {
	reason := ""
	if policy.AutoBanEnabled && source.Verified {
		if _, err := tx.Exec("INSERT INTO login_ip_failures(ip,at) VALUES(?,?)", source.IP, at); err != nil {
			return err
		}
		var failures int
		cutoff := at - int64(time.Duration(policy.WindowMinutes)*time.Minute/time.Millisecond)
		if err := tx.QueryRow("SELECT COUNT(*) FROM login_ip_failures WHERE ip=? AND at>?", source.IP, cutoff).Scan(&failures); err != nil {
			return err
		}
		if failures >= policy.Threshold {
			reason = "达到自动封禁阈值"
			expires := at + int64(time.Duration(policy.BanMinutes)*time.Minute/time.Millisecond)
			if _, err := tx.Exec(`INSERT INTO login_ip_bans(id,ip,kind,reason,created_at,expires_at)
				VALUES(?,?,'automatic',?,?,?) ON CONFLICT(ip) DO UPDATE SET id=excluded.id,kind=excluded.kind,
				reason=excluded.reason,created_at=excluded.created_at,expires_at=excluded.expires_at`,
				id("ban"), source.IP, reason, at, expires); err != nil {
				return err
			}
			if _, err := tx.Exec("DELETE FROM login_ip_failures WHERE ip=?", source.IP); err != nil {
				return err
			}
			if err := writeLoginSecurityAudit(tx, "system", "automatic_ban", source.IP, at); err != nil {
				return err
			}
		}
	}
	return writeLoginEvent(tx, at, account, source.auditIP(), client, "invalid_credentials", reason, false)
}

func (a *app) recordLoginRejection(source loginSource, client, result string) {
	// Keep audit writes bounded even when every rejected request changes its address.
	if !a.allowCaptchaRequest("", "login-rejection-audit", 1200) {
		return
	}
	if err := a.loginTransaction(func(tx *sql.Tx) error {
		return writeLoginEvent(tx, now(), "", source.auditIP(), client, result, source.denialReason(result), true)
	}); err != nil {
		log.Printf("record login rejection: %v", err)
	}
}

func loginDenied(w http.ResponseWriter, code string) {
	status, message := http.StatusForbidden, "当前网络无法登录，请联系管理员"
	result := map[string]any{"code": code}
	switch code {
	case "invalid_credentials":
		status, message = http.StatusUnauthorized, "账号或密码错误"
	case "captcha_failed":
		message = "请先完成滑块验证"
	case "rate_limited":
		status, message = http.StatusTooManyRequests, "登录尝试过多，请稍后重试"
		w.Header().Set("Retry-After", "60")
		result["retryAfterSeconds"] = 60
	}
	result["error"] = message
	jsonOut(w, status, result)
}

func loginTemporaryError(w http.ResponseWriter, err error) {
	log.Printf("login security persistence: %v", err)
	jsonOut(w, http.StatusServiceUnavailable, map[string]string{"error": "登录暂时不可用，请重试"})
}

func (a *app) login(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxLoginBody)
	var in struct{ Login, Password, Client, CaptchaToken string }
	if !body(r, &in) {
		jsonOut(w, http.StatusBadRequest, nil)
		return
	}
	source := a.loginSource(r)
	client := loginClientLabel(r, in.Client)
	if !a.allowCaptchaRequest("", "login-global", 240) {
		a.recordLoginRejection(source, client, "rate_limited")
		loginDenied(w, "rate_limited")
		return
	}
	_, denial, err := checkLoginIP(a.db, source, now())
	if err != nil {
		loginTemporaryError(w, err)
		return
	}
	if denial != "" {
		a.recordLoginRejection(source, client, denial)
		loginDenied(w, denial)
		return
	}
	if !a.allowCaptchaRequest(source.addressKey(), "login-address", 30) {
		a.recordLoginRejection(source, client, "rate_limited")
		loginDenied(w, "rate_limited")
		return
	}
	if a.captchaRequired && !a.consumeCaptchaToken(in.CaptchaToken, "login", r) {
		a.recordLoginRejection(source, client, "captcha_failed")
		loginDenied(w, "captcha_failed")
		return
	}
	accountKey := fmt.Sprintf("%x", sha256.Sum256([]byte(strings.ToLower(in.Login))))
	if !a.allowCaptchaRequest(accountKey, "login-account", 24) {
		a.recordLoginRejection(source, client, "rate_limited")
		loginDenied(w, "rate_limited")
		return
	}
	var u user
	var passwordHash string
	err = a.db.QueryRow("SELECT id,login,name,role,password FROM users WHERE login=?", in.Login).Scan(
		&u.ID, &u.Login, &u.Name, &u.Role, &passwordHash)
	knownAccount := err == nil
	if errors.Is(err, sql.ErrNoRows) {
		passwordHash = unknownLoginHash
	} else if err != nil {
		loginTemporaryError(w, err)
		return
	}
	select {
	case loginPasswordChecks <- struct{}{}:
	case <-r.Context().Done():
		return
	case <-time.After(3 * time.Second):
		a.recordLoginRejection(source, client, "rate_limited")
		loginDenied(w, "rate_limited")
		return
	}
	passwordValid := bcrypt.CompareHashAndPassword([]byte(passwordHash), []byte(in.Password)) == nil && knownAccount
	<-loginPasswordChecks

	var csrf string
	if passwordValid && client != "app" {
		csrfBytes := make([]byte, 32)
		if _, err := rand.Read(csrfBytes); err != nil {
			loginTemporaryError(w, err)
			return
		}
		csrf = hex.EncodeToString(csrfBytes)
	}
	token := id("sess")
	err = a.loginTransaction(func(tx *sql.Tx) error {
		at := now()
		policy, blocked, err := checkLoginIP(tx, source, at)
		denial = blocked
		if err != nil {
			return err
		}
		if denial != "" {
			return writeLoginEvent(tx, at, "", source.auditIP(), client, denial, source.denialReason(denial), true)
		}
		if !passwordValid {
			denial = "invalid_credentials"
			return recordLoginFailure(tx, policy, source, at, boundedLoginText(u.Login, 160), client)
		}
		// Recheck the verified password hash when creating the session so a concurrent
		// password change cannot issue a new session using a previous password.
		res, err := tx.Exec(`INSERT INTO sessions(token,user_id,expires_at)
			SELECT ?,id,? FROM users WHERE id=? AND password=?`, token, at+30*24*3600*1000, u.ID, passwordHash)
		if err != nil {
			return err
		}
		inserted, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if inserted == 0 {
			denial = "invalid_credentials"
			return writeLoginEvent(tx, at, boundedLoginText(u.Login, 160), source.auditIP(), client, denial, "", false)
		}
		if source.Verified {
			// A valid password clears the consecutive failures for this source.
			if _, err := tx.Exec("DELETE FROM login_ip_failures WHERE ip=?", source.IP); err != nil {
				return err
			}
		}
		return writeLoginEvent(tx, at, boundedLoginText(u.Login, 160), source.auditIP(), client, "success", "", false)
	})
	if err != nil {
		loginTemporaryError(w, err)
		return
	}
	if denial != "" {
		loginDenied(w, denial)
		return
	}
	a.addAvatarVersion(&u)
	if client == "app" {
		http.SetCookie(w, &http.Cookie{Name: "clara_session", Value: "", Path: "/", HttpOnly: true, SameSite: http.SameSiteStrictMode, MaxAge: -1})
		http.SetCookie(w, &http.Cookie{Name: "clara_csrf", Value: "", Path: "/", SameSite: http.SameSiteStrictMode, MaxAge: -1})
		jsonOut(w, http.StatusOK, map[string]any{"token": token, "user": u})
		return
	}
	http.SetCookie(w, &http.Cookie{Name: "clara_session", Value: token, Path: "/", HttpOnly: true, Secure: source.secure, SameSite: http.SameSiteStrictMode, MaxAge: 2592000})
	http.SetCookie(w, &http.Cookie{Name: "clara_csrf", Value: csrf, Path: "/", Secure: source.secure, SameSite: http.SameSiteStrictMode, MaxAge: 2592000})
	jsonOut(w, http.StatusOK, map[string]any{"user": u})
}

func boundedLoginText(value string, maxLength int) string {
	runes := []rune(value)
	if len(runes) > maxLength {
		return string(runes[:maxLength])
	}
	return value
}

func (a *app) pruneLoginSecurity() error {
	at := now()
	for _, cleanup := range []struct {
		query string
		age   time.Duration
	}{
		{"DELETE FROM login_events WHERE id IN (SELECT id FROM login_events WHERE at<? ORDER BY at LIMIT 1000)", loginRetention},
		{"DELETE FROM login_security_audit WHERE id IN (SELECT id FROM login_security_audit WHERE at<? ORDER BY at LIMIT 1000)", loginRetention},
		{"DELETE FROM login_ip_failures WHERE rowid IN (SELECT rowid FROM login_ip_failures WHERE at<? ORDER BY at LIMIT 1000)", time.Hour},
		{"DELETE FROM login_ip_bans WHERE id IN (SELECT id FROM login_ip_bans WHERE expires_at<=? ORDER BY expires_at LIMIT 1000)", 0},
		{"DELETE FROM login_security_reauth WHERE token IN (SELECT token FROM login_security_reauth WHERE at<? ORDER BY at LIMIT 1000)", loginSecurityRecent},
	} {
		for {
			result, err := a.db.Exec(cleanup.query, at-cleanup.age.Milliseconds())
			if err != nil {
				return err
			}
			deleted, err := result.RowsAffected()
			if err != nil {
				return err
			}
			if deleted < 1000 {
				break
			}
		}
	}
	return nil
}

func (a *app) runLoginSecurityCleanup() {
	ticker := time.NewTicker(time.Hour)
	defer ticker.Stop()
	for {
		if err := a.pruneLoginSecurity(); err != nil {
			log.Printf("clean login security records: %v", err)
		}
		<-ticker.C
	}
}
