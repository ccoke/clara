package main

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

var feishuEvents = map[string]bool{"new_capsule": true, "comment": true, "like": true}

func (a *app) saveFeishuWebhook(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPut {
		jsonOut(w, 405, nil)
		return
	}
	var in struct {
		Enabled bool     `json:"enabled"`
		URL     string   `json:"url"`
		Events  []string `json:"events"`
	}
	if !body(r, &in) {
		jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
		return
	}
	previous := ""
	_ = a.db.QueryRow("SELECT secret_cipher FROM integration_configs WHERE kind='feishu-webhook'").Scan(&previous)
	in.URL = strings.TrimSpace(in.URL)
	if in.URL != "" && !validFeishuWebhook(in.URL) {
		jsonOut(w, 400, map[string]string{"error": "请填写有效的飞书自定义机器人 HTTPS Webhook 地址"})
		return
	}
	secret := previous
	if in.URL != "" {
		var err error
		secret, err = a.seal(in.URL)
		if err != nil {
			jsonOut(w, 500, nil)
			return
		}
	}
	selected := []string{}
	seen := map[string]bool{}
	for _, event := range in.Events {
		if !feishuEvents[event] {
			jsonOut(w, 400, map[string]string{"error": "飞书订阅事件无效"})
			return
		}
		if !seen[event] {
			selected = append(selected, event)
			seen[event] = true
		}
	}
	if in.Enabled && (secret == "" || len(selected) == 0) {
		jsonOut(w, 400, map[string]string{"error": "启用飞书通知前需填写 Webhook 并选择至少一个事件"})
		return
	}
	config, _ := json.Marshal(map[string]any{"events": selected})
	enabled := 0
	if in.Enabled {
		enabled = 1
	}
	_, err := a.db.Exec(`INSERT INTO integration_configs(kind,enabled,config_json,secret_cipher,updated_at) VALUES('feishu-webhook',?,?,?,?) ON CONFLICT(kind) DO UPDATE SET enabled=excluded.enabled,config_json=excluded.config_json,secret_cipher=CASE WHEN excluded.secret_cipher='' THEN integration_configs.secret_cipher ELSE excluded.secret_cipher END,updated_at=excluded.updated_at`, enabled, string(config), secret, now())
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 200, map[string]any{"saved": true, "enabled": in.Enabled, "secretSet": secret != "", "events": selected})
}

func validFeishuWebhook(endpoint string) bool {
	u, err := url.ParseRequestURI(endpoint)
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" {
		return false
	}
	host := u.Hostname()
	ip := net.ParseIP(host)
	loop := host == "localhost" || (ip != nil && ip.IsLoopback())
	return (u.Scheme == "https" && strings.HasSuffix(host, ".feishu.cn")) ||
		(loop && (u.Scheme == "https" || u.Scheme == "http"))
}

func (a *app) readFeishuWebhook(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	var enabled bool
	var raw, secret string
	err := a.db.QueryRowContext(r.Context(), "SELECT enabled,config_json,secret_cipher FROM integration_configs WHERE kind='feishu-webhook'").Scan(&enabled, &raw, &secret)
	if errors.Is(err, sql.ErrNoRows) {
		jsonOut(w, 200, map[string]any{"enabled": false, "url": "", "events": []string{}})
		return
	}
	var config struct {
		Events []string `json:"events"`
	}
	if err != nil || json.Unmarshal([]byte(raw), &config) != nil {
		jsonOut(w, 500, map[string]string{"error": "无法读取飞书配置"})
		return
	}
	var endpoint string
	if secret != "" {
		endpoint, err = a.open(secret)
		if err != nil {
			jsonOut(w, 500, map[string]string{"error": "无法解密已保存的 Webhook 地址"})
			return
		}
	}
	jsonOut(w, 200, map[string]any{"enabled": enabled, "url": endpoint, "events": config.Events})
}

func (a *app) testFeishuWebhook(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		jsonOut(w, 405, nil)
		return
	}
	var in struct {
		URL string `json:"url"`
	}
	if !body(r, &in) {
		jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
		return
	}
	endpoint := strings.TrimSpace(in.URL)
	if !validFeishuWebhook(endpoint) {
		jsonOut(w, 400, map[string]string{"error": "请填写有效的飞书自定义机器人 HTTPS Webhook 地址"})
		return
	}
	if err := postFeishuText(r.Context(), endpoint, "清来 Clara · 飞书通知测试"); err != nil {
		jsonOut(w, 502, map[string]string{"error": err.Error()})
		return
	}
	jsonOut(w, 200, map[string]bool{"ok": true})
}

func (a *app) notifyFeishu(kind, message string) {
	_, _ = a.enqueueBackgroundTask("feishu_webhook", "", map[string]string{"event": kind, "message": message})
}

func postFeishuText(ctx context.Context, endpoint, message string) error {
	body, _ := json.Marshal(map[string]any{"msg_type": "text", "content": map[string]string{"text": message}})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("Webhook 地址无效")
	}
	req.Header.Set("Content-Type", "application/json")
	client := http.Client{Timeout: 8 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("无法连接飞书，请检查实例网络和 Webhook 地址")
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("飞书返回 HTTP %d", resp.StatusCode)
	}
	var result struct {
		Code       *int `json:"code"`
		StatusCode *int `json:"StatusCode"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&result); err != nil {
		return fmt.Errorf("飞书未返回有效的投递结果")
	}
	code := result.Code
	if code == nil {
		code = result.StatusCode
	}
	if code == nil {
		return fmt.Errorf("飞书未返回有效的投递结果")
	}
	switch *code {
	case 0:
		return nil
	case 19024:
		return fmt.Errorf("飞书机器人拒绝消息：缺少机器人要求的关键词（19024）")
	default:
		return fmt.Errorf("飞书机器人拒绝消息（错误码 %d）", *code)
	}
}
