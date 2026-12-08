package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/crypto/bcrypt"
)

const loginSecurityPrefix = "/api/v1/admin/security/"

type loginAdminError struct {
	status  int
	code    string
	message string
}

func (err *loginAdminError) Error() string { return err.message }

func loginAdminFailure(status int, code, message string) error {
	return &loginAdminError{status: status, code: code, message: message}
}

func writeLoginAdminError(w http.ResponseWriter, err error) {
	var public *loginAdminError
	if errors.As(err, &public) {
		jsonOut(w, public.status, map[string]string{"code": public.code, "error": public.message})
		return
	}
	log.Printf("login security administration: %v", err)
	jsonOut(w, http.StatusServiceUnavailable, map[string]string{"error": "暂时无法操作，请重试"})
}

func (a *app) adminLoginSecurity(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	u, ok := a.requireInstanceAdmin(w, r)
	if !ok {
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxLoginBody)
	path := strings.TrimPrefix(r.URL.Path, loginSecurityPrefix)
	var result any
	var err error
	switch {
	case path == "source" && r.Method == http.MethodGet:
		result = a.loginSource(r)
	case path == "login-events" && r.Method == http.MethodGet:
		result, err = a.listLoginEvents(r.URL.Query())
	case path == "ip-policy" && r.Method == http.MethodGet:
		result, err = readLoginPolicy(a.db)
	case path == "ip-policy" && r.Method == http.MethodPut:
		result, err = a.adminUpdateLoginPolicy(r, u)
	case path == "ip-bans" && r.Method == http.MethodGet:
		result, err = a.listLoginBans()
	case path == "ip-bans" && r.Method == http.MethodPost:
		result, err = a.adminCreateLoginBan(r, u)
	case strings.HasPrefix(path, "ip-bans/") && r.Method == http.MethodDelete:
		err = a.adminDeleteLoginBan(r, u, strings.TrimPrefix(path, "ip-bans/"))
	case path == "reauth" && r.Method == http.MethodPost:
		err = a.reauthenticateLoginAdmin(r, u)
	default:
		http.NotFound(w, r)
		return
	}
	if err != nil {
		writeLoginAdminError(w, err)
		return
	}
	if result == nil {
		result = map[string]bool{"ok": true}
	}
	jsonOut(w, http.StatusOK, result)
}

func (a *app) reauthenticateLoginAdmin(r *http.Request, u user) error {
	var input struct{ Password string }
	if !body(r, &input) || input.Password == "" {
		return loginAdminFailure(http.StatusBadRequest, "password_required", "请输入当前密码")
	}
	if !a.allowCaptchaRequest(u.ID, "security-reauth", 8) {
		return loginAdminFailure(http.StatusTooManyRequests, "rate_limited", "验证次数过多，请稍后重试")
	}
	var passwordHash string
	if err := a.db.QueryRow("SELECT password FROM users WHERE id=?", u.ID).Scan(&passwordHash); err != nil {
		return err
	}
	select {
	case loginPasswordChecks <- struct{}{}:
	default:
		return loginAdminFailure(http.StatusTooManyRequests, "rate_limited", "验证服务繁忙，请稍后重试")
	}
	valid := bcrypt.CompareHashAndPassword([]byte(passwordHash), []byte(input.Password)) == nil
	<-loginPasswordChecks
	if !valid {
		return loginAdminFailure(http.StatusForbidden, "invalid_credentials", "密码错误")
	}
	return a.loginTransaction(func(tx *sql.Tx) error {
		at := now()
		updated, err := tx.Exec(`INSERT INTO login_security_reauth(token,at)
			SELECT s.token,? FROM sessions s JOIN users u ON u.id=s.user_id
			WHERE s.token=? AND s.user_id=? AND s.expires_at>? AND u.role='administrator' AND u.password=?
			ON CONFLICT(token) DO UPDATE SET at=excluded.at`, at, sessionToken(r), u.ID, at, passwordHash)
		if err != nil {
			return err
		}
		count, err := updated.RowsAffected()
		if err == nil && count != 1 {
			return loginAdminFailure(http.StatusForbidden, "reauth_required", "请重新登录后再验证身份")
		}
		return err
	})
}

func (a *app) loginAdminChange(r *http.Request, u user, run func(*sql.Tx, int64) error) error {
	return a.loginTransaction(func(tx *sql.Tx) error {
		at := now()
		var recent int
		err := tx.QueryRow(`SELECT EXISTS(
			SELECT 1 FROM login_security_reauth a JOIN sessions s ON s.token=a.token JOIN users u ON u.id=s.user_id
			WHERE a.token=? AND u.id=? AND u.role='administrator' AND s.expires_at>? AND a.at>? AND a.at<=?
		)`, sessionToken(r), u.ID, at, at-loginSecurityRecent.Milliseconds(), at).Scan(&recent)
		if err != nil {
			return err
		}
		if recent == 0 {
			return loginAdminFailure(http.StatusForbidden, "reauth_required", "请重新验证身份后再修改登录安全设置")
		}
		return run(tx, at)
	})
}

func validateLoginPolicy(p *loginIPPolicy) error {
	if p.Version < 1 || p.Threshold < 1 || p.Threshold > 20 ||
		p.WindowMinutes < 1 || p.WindowMinutes > 60 || p.BanMinutes < 1 || p.BanMinutes > 1440 {
		return loginAdminFailure(http.StatusBadRequest, "invalid_policy", "请检查登录失败次数、统计窗口和封禁时长")
	}
	if len(p.Allowlist) > 256 {
		return loginAdminFailure(http.StatusBadRequest, "invalid_allowlist", "允许列表最多包含 256 条规则")
	}
	if p.Allowlist == nil {
		p.Allowlist = []loginAllowRule{}
	}
	seen := make(map[string]bool, len(p.Allowlist))
	for i, rule := range p.Allowlist {
		prefix, err := cleanLoginPrefix(rule.CIDR)
		if err != nil {
			return loginAdminFailure(http.StatusBadRequest, "invalid_cidr", fmt.Sprintf("第 %d 条规则的 IP 地址或网段无效", i+1))
		}
		cidr := prefix.String()
		if seen[cidr] {
			return loginAdminFailure(http.StatusBadRequest, "duplicate_cidr", fmt.Sprintf("第 %d 条规则重复", i+1))
		}
		seen[cidr] = true
		note := strings.TrimSpace(rule.Note)
		if utf8.RuneCountInString(note) > 120 {
			return loginAdminFailure(http.StatusBadRequest, "invalid_note", fmt.Sprintf("第 %d 条备注最多 120 个字符", i+1))
		}
		p.Allowlist[i] = loginAllowRule{CIDR: cidr, Note: note}
	}
	if p.AllowlistEnabled && len(p.Allowlist) == 0 {
		return loginAdminFailure(http.StatusBadRequest, "empty_allowlist", "先添加允许登录的 IP 地址或网段")
	}
	return nil
}

func (a *app) adminUpdateLoginPolicy(r *http.Request, u user) (loginIPPolicy, error) {
	var policy loginIPPolicy
	if !body(r, &policy) {
		return policy, loginAdminFailure(http.StatusBadRequest, "invalid_policy", "登录 IP 规则格式无效")
	}
	if err := validateLoginPolicy(&policy); err != nil {
		return policy, err
	}
	source := a.loginSource(r)
	if (policy.AllowlistEnabled || policy.AutoBanEnabled) && !source.Verified {
		return policy, loginAdminFailure(http.StatusBadRequest, "source_unverified", "当前来源 IP 未确认，请检查反代配置后重试")
	}
	if !policy.allows(source) {
		return policy, loginAdminFailure(http.StatusBadRequest, "would_lock_self", "请先将当前来源 IP 加入允许列表")
	}
	allowlist, err := json.Marshal(policy.Allowlist)
	if err != nil {
		return policy, err
	}
	err = a.loginAdminChange(r, u, func(tx *sql.Tx, at int64) error {
		if policy.AllowlistEnabled {
			var banned bool
			if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM login_ip_bans WHERE ip=? AND expires_at>?)", source.IP, at).Scan(&banned); err != nil {
				return err
			}
			if banned {
				return loginAdminFailure(http.StatusConflict, "would_lock_self", "当前 IP 已封禁，请先解除封禁")
			}
		}
		current, err := readLoginPolicy(tx)
		if err != nil {
			return err
		}
		if current.Version != policy.Version {
			return loginAdminFailure(http.StatusConflict, "policy_conflict", "规则已被修改，请刷新后重试")
		}
		_, err = tx.Exec(`UPDATE login_ip_policy SET version=version+1,allowlist_enabled=?,allowlist_json=?,
			auto_ban_enabled=?,threshold=?,window_minutes=?,ban_minutes=? WHERE id=1`,
			policy.AllowlistEnabled, string(allowlist), policy.AutoBanEnabled, policy.Threshold, policy.WindowMinutes, policy.BanMinutes)
		if err != nil {
			return err
		}
		if current.AutoBanEnabled != policy.AutoBanEnabled || current.Threshold != policy.Threshold || current.WindowMinutes != policy.WindowMinutes {
			if _, err := tx.Exec("DELETE FROM login_ip_failures"); err != nil {
				return err
			}
		}
		return writeLoginSecurityAudit(tx, u.Login, "policy_updated", fmt.Sprintf("v%d", policy.Version+1), at)
	})
	if err == nil {
		policy.Version++
	}
	return policy, err
}

type loginBan struct {
	ID        string `json:"id"`
	IP        string `json:"ip"`
	Reason    string `json:"reason"`
	CreatedAt string `json:"createdAt"`
	ExpiresAt string `json:"expiresAt"`
}

func loginISO(at int64) string { return time.UnixMilli(at).UTC().Format(time.RFC3339Nano) }

func (a *app) listLoginBans() (map[string]any, error) {
	rows, err := a.db.Query("SELECT id,ip,reason,created_at,expires_at FROM login_ip_bans WHERE expires_at>? ORDER BY created_at DESC,id DESC", now())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := []loginBan{}
	for rows.Next() {
		var entry loginBan
		var created, expires int64
		if err := rows.Scan(&entry.ID, &entry.IP, &entry.Reason, &created, &expires); err != nil {
			return nil, err
		}
		entry.CreatedAt, entry.ExpiresAt = loginISO(created), loginISO(expires)
		items = append(items, entry)
	}
	return map[string]any{"items": items}, rows.Err()
}

func (a *app) adminCreateLoginBan(r *http.Request, u user) (loginBan, error) {
	var in struct {
		IP              string
		DurationMinutes int
	}
	if !body(r, &in) {
		return loginBan{}, loginAdminFailure(http.StatusBadRequest, "invalid_ip", "请输入有效的 IPv4 或 IPv6 地址")
	}
	ip, err := cleanLoginIP(strings.TrimSpace(in.IP))
	if err != nil {
		return loginBan{}, loginAdminFailure(http.StatusBadRequest, "invalid_ip", "请输入单个 IPv4 或 IPv6 地址")
	}
	if in.DurationMinutes == 0 {
		in.DurationMinutes = 60
	}
	switch in.DurationMinutes {
	case 15, 60, 1440:
	default:
		return loginBan{}, loginAdminFailure(http.StatusBadRequest, "invalid_duration", "请选择 15 分钟、1 小时或 24 小时")
	}
	source := a.loginSource(r)
	if !source.Verified {
		return loginBan{}, loginAdminFailure(http.StatusBadRequest, "source_unverified", "当前来源 IP 未确认，请先检查反代配置")
	}
	if ip.String() == source.IP {
		return loginBan{}, loginAdminFailure(http.StatusBadRequest, "would_lock_self", "不能封禁当前来源 IP")
	}
	entry := loginBan{ID: id("ban"), IP: ip.String(), Reason: "管理员手动封禁"}
	err = a.loginAdminChange(r, u, func(tx *sql.Tx, at int64) error {
		expires := at + int64(time.Duration(in.DurationMinutes)*time.Minute/time.Millisecond)
		result, err := tx.Exec(`INSERT INTO login_ip_bans(id,ip,kind,reason,created_at,expires_at) VALUES(?,?,'manual',?,?,?)
			ON CONFLICT(ip) DO UPDATE SET id=excluded.id,kind=excluded.kind,reason=excluded.reason,
				created_at=excluded.created_at,expires_at=excluded.expires_at WHERE login_ip_bans.expires_at<=excluded.created_at`,
			entry.ID, entry.IP, entry.Reason, at, expires)
		if err != nil {
			return err
		}
		changed, err := result.RowsAffected()
		if err != nil {
			return err
		}
		if changed == 0 {
			return loginAdminFailure(http.StatusConflict, "already_banned", "该 IP 已被封禁")
		}
		if _, err := tx.Exec("DELETE FROM login_ip_failures WHERE ip=?", entry.IP); err != nil {
			return err
		}
		entry.CreatedAt, entry.ExpiresAt = loginISO(at), loginISO(expires)
		return writeLoginSecurityAudit(tx, u.Login, "manual_ban", entry.IP, at)
	})
	return entry, err
}

func (a *app) adminDeleteLoginBan(r *http.Request, u user, id string) error {
	return a.loginAdminChange(r, u, func(tx *sql.Tx, at int64) error {
		var ip string
		err := tx.QueryRow("SELECT ip FROM login_ip_bans WHERE id=?", id).Scan(&ip)
		if errors.Is(err, sql.ErrNoRows) {
			// The ban may have expired before this action arrived.
			return nil
		}
		if err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM login_ip_bans WHERE id=?", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM login_ip_failures WHERE ip=?", ip); err != nil {
			return err
		}
		return writeLoginSecurityAudit(tx, u.Login, "manual_unban", ip, at)
	})
}

type loginEvent struct {
	ID      int64  `json:"id"`
	At      string `json:"at"`
	Account string `json:"account"`
	IP      string `json:"ip"`
	Client  string `json:"client"`
	Result  string `json:"result"`
	Reason  string `json:"reason"`
	Count   int    `json:"count"`
}

func loginEventDate(value string, endInclusive bool) (int64, error) {
	if t, err := time.Parse(time.RFC3339Nano, value); err == nil {
		return t.UnixMilli(), nil
	}
	t, err := time.Parse("2006-01-02", value)
	if err != nil {
		return 0, loginAdminFailure(http.StatusBadRequest, "invalid_date", "登录记录日期格式无效")
	}
	if endInclusive {
		t = t.AddDate(0, 0, 1)
	}
	return t.UnixMilli(), nil
}

func (a *app) listLoginEvents(params url.Values) (map[string]any, error) {
	at := now()
	end, start := at+1, at-(7*24*time.Hour).Milliseconds()
	var err error
	if date := params.Get("end"); date != "" {
		end, err = loginEventDate(date, true)
		if err != nil {
			return nil, err
		}
		start = end - (7 * 24 * time.Hour).Milliseconds()
	}
	if date := params.Get("start"); date != "" {
		start, err = loginEventDate(date, false)
		if err != nil {
			return nil, err
		}
	}
	if start >= end {
		return nil, loginAdminFailure(http.StatusBadRequest, "invalid_date_range", "请选择有效的日期范围")
	}
	start = max(start, at-loginRetention.Milliseconds())
	query := "SELECT id,at,account,ip,client,result,reason,count FROM login_events WHERE at>=? AND at<?"
	args := []any{start, end}
	if value := strings.TrimSpace(params.Get("ip")); value != "" {
		ip, err := cleanLoginIP(value)
		if err != nil {
			return nil, loginAdminFailure(http.StatusBadRequest, "invalid_ip", "请输入有效的来源 IP 地址")
		}
		query += " AND ip=?"
		args = append(args, ip.String())
	}
	if value := strings.TrimSpace(params.Get("account")); value != "" {
		query += " AND account=?"
		args = append(args, boundedLoginText(value, 160))
	}
	if value := params.Get("client"); value != "" {
		switch value {
		case "app", "web", "unknown":
		default:
			return nil, loginAdminFailure(http.StatusBadRequest, "invalid_client", "客户端筛选项无效")
		}
		query += " AND client=?"
		args = append(args, value)
	}
	if value := params.Get("result"); value != "" {
		switch value {
		case "success", "invalid_credentials", "captcha_failed", "ip_banned", "ip_not_allowed", "rate_limited", "mfa_failed":
		default:
			return nil, loginAdminFailure(http.StatusBadRequest, "invalid_result", "登录结果筛选项无效")
		}
		query += " AND result=?"
		args = append(args, value)
	}
	if cursor := params.Get("cursor"); cursor != "" {
		left, right, ok := strings.Cut(cursor, ":")
		cursorAt, dateErr := strconv.ParseInt(left, 10, 64)
		cursorID, idErr := strconv.ParseInt(right, 10, 64)
		if !ok || dateErr != nil || idErr != nil || cursorAt <= 0 || cursorID <= 0 {
			return nil, loginAdminFailure(http.StatusBadRequest, "invalid_cursor", "登录记录分页位置无效")
		}
		query += " AND (at<? OR (at=? AND id<?))"
		args = append(args, cursorAt, cursorAt, cursorID)
	}
	const size = 50
	rows, err := a.db.Query(query+" ORDER BY at DESC,id DESC LIMIT ?", append(args, size+1)...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]loginEvent, 0, size)
	var cursor, last string
	for rows.Next() {
		if len(items) == size {
			cursor = last
			break
		}
		var item loginEvent
		var at int64
		if err := rows.Scan(&item.ID, &at, &item.Account, &item.IP, &item.Client, &item.Result, &item.Reason, &item.Count); err != nil {
			return nil, err
		}
		item.At = loginISO(at)
		items = append(items, item)
		last = fmt.Sprintf("%d:%d", at, item.ID)
	}
	return map[string]any{"items": items, "nextCursor": cursor}, rows.Err()
}

func runLoginSecurityCommand(dataDir string, args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("usage: clara security disable-allowlist | disable-auto-ban | unban <IP>")
	}
	verb := args[0]
	var ip string
	switch {
	case (verb == "disable-allowlist" || verb == "disable-auto-ban") && len(args) == 1:
	case verb == "unban" && len(args) == 2:
		address, err := cleanLoginIP(args[1])
		if err != nil {
			return fmt.Errorf("provide one IPv4 or IPv6 address")
		}
		ip = address.String()
	default:
		return fmt.Errorf("usage: clara security disable-allowlist | disable-auto-ban | unban <IP>")
	}
	file, err := filepath.Abs(filepath.Join(dataDir, "clara.db"))
	if err != nil {
		return err
	}
	dsn := url.URL{Scheme: "file", Path: file, RawQuery: "mode=rw&_pragma=busy_timeout(5000)&_pragma=foreign_keys(ON)"}
	db, err := sql.Open("sqlite", dsn.String())
	if err != nil {
		return err
	}
	defer db.Close()
	a := &app{db: db}
	err = a.loginTransaction(func(tx *sql.Tx) error {
		at := now()
		if verb == "disable-allowlist" {
			if _, err := tx.Exec("UPDATE login_ip_policy SET allowlist_enabled=0,version=version+1 WHERE id=1 AND allowlist_enabled=1"); err != nil {
				return err
			}

			return writeLoginSecurityAudit(tx, "host", "host_disable_allowlist", "", at)
		}
		if verb == "disable-auto-ban" {
			if _, err := tx.Exec("UPDATE login_ip_policy SET auto_ban_enabled=0,version=version+1 WHERE id=1 AND auto_ban_enabled=1"); err != nil {
				return err
			}
			if _, err := tx.Exec("DELETE FROM login_ip_failures"); err != nil {
				return err
			}
			if _, err := tx.Exec("DELETE FROM login_ip_bans WHERE kind='automatic'"); err != nil {
				return err
			}
			return writeLoginSecurityAudit(tx, "host", "host_disable_auto_ban", "", at)
		}
		if _, err := tx.Exec("DELETE FROM login_ip_bans WHERE ip=?", ip); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM login_ip_failures WHERE ip=?", ip); err != nil {
			return err
		}
		return writeLoginSecurityAudit(tx, "host", "host_unban", ip, at)
	})
	if err == nil {
		fmt.Println("Login security recovery applied.")
	}
	return err
}
