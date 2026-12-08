package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

type aiCopyRequest struct {
	Provider string   `json:"provider"`
	Endpoint string   `json:"endpoint"`
	Model    string   `json:"model"`
	APIKey   string   `json:"apiKey"`
	Prompt   string   `json:"prompt"`
	Images   [][]byte `json:"-"`
	Vision   bool     `json:"vision,omitempty"`
}

func validateAICopyConfig(provider, endpoint, model string) error {
	if provider != "openai" && provider != "anthropic" {
		return fmt.Errorf("AI 文案提供方无效")
	}
	if strings.TrimSpace(model) == "" {
		return fmt.Errorf("模型名称必填")
	}
	u, err := url.ParseRequestURI(endpoint)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.Fragment != "" {
		return fmt.Errorf("AI 接口地址必须为 HTTPS，且不能包含账号密码")
	}
	return nil
}

func (a *app) savedAICopySecret(ctx context.Context, provider, endpoint string) (string, error) {
	var raw, secret string
	if err := a.db.QueryRowContext(ctx, "SELECT config_json,secret_cipher FROM integration_configs WHERE kind='ai-copy'").Scan(&raw, &secret); err != nil || secret == "" {
		return "", fmt.Errorf("请输入 API Key")
	}
	var saved aiCopyRequest
	_ = json.Unmarshal([]byte(raw), &saved)
	savedURL, _ := aiEndpoint(saved.Provider, saved.Endpoint)
	testURL, _ := aiEndpoint(provider, endpoint)
	if saved.Provider != provider || savedURL != testURL {
		return "", fmt.Errorf("更换接入方式或接口地址后，请重新输入 API Key")
	}
	return secret, nil
}

func (a *app) testAICopy(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		jsonOut(w, 405, nil)
		return
	}
	var in aiCopyRequest
	if !body(r, &in) {
		jsonOut(w, 400, map[string]string{"error": "无效的 JSON"})
		return
	}
	in.Endpoint = strings.TrimSpace(in.Endpoint)
	in.Model = strings.TrimSpace(in.Model)
	if err := validateAICopyConfig(in.Provider, in.Endpoint, in.Model); err != nil {
		jsonOut(w, 400, map[string]string{"error": err.Error()})
		return
	}
	if strings.TrimSpace(in.APIKey) == "" {
		secret, err := a.savedAICopySecret(r.Context(), in.Provider, in.Endpoint)
		if err != nil {
			jsonOut(w, 400, map[string]string{"error": err.Error()})
			return
		}
		key, err := a.open(secret)
		if err != nil || strings.TrimSpace(key) == "" {
			jsonOut(w, 400, map[string]string{"error": "已保存的密钥不可用，请重新输入 API Key"})
			return
		}
		in.APIKey = key
	}

	ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
	defer cancel()
	in.Prompt = "这是连接测试，请只回复 OK。"
	if in.Vision {
		sample, err := aiCopySampleImage()
		if err != nil {
			jsonOut(w, 500, map[string]string{"error": "无法生成测试图片"})
			return
		}
		in.Images = [][]byte{sample}
		in.Prompt = "What color is the attached image? Reply with only the English color name in uppercase. If there is no image, reply NONE."
	}
	start := time.Now()
	out, err := requestAICopy(ctx, in)
	if err != nil {
		jsonOut(w, 502, map[string]string{"error": "API 测试失败：" + err.Error()})
		return
	}
	if in.Vision && !strings.EqualFold(strings.Trim(out, " .!。！"), "RED") {
		jsonOut(w, 502, map[string]string{"error": "视觉测试未通过，模型未正确识别示例图片"})
		return
	}
	if out == "" {
		jsonOut(w, 502, map[string]string{"error": "API 测试失败：服务商未返回文本，请检查所选模型"})
		return
	}
	jsonOut(w, 200, map[string]any{"ok": true, "elapsedMs": time.Since(start).Milliseconds()})
}

func (a *app) generateAICopy(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.current(r); !ok {
		jsonOut(w, 401, map[string]string{"error": "未登录"})
		return
	}
	if r.Method != http.MethodPost {
		jsonOut(w, 405, nil)
		return
	}
	var in struct {
		Context string `json:"context"`
		Tone    string `json:"tone"`
	}
	if !body(r, &in) || strings.TrimSpace(in.Context) == "" {
		jsonOut(w, 400, map[string]string{"error": "请提供胶囊素材说明"})
		return
	}
	var enabled int
	var raw, secret string
	if err := a.db.QueryRow("SELECT enabled,config_json,secret_cipher FROM integration_configs WHERE kind='ai-copy'").Scan(&enabled, &raw, &secret); err != nil || enabled == 0 {
		jsonOut(w, 409, map[string]string{"error": "实例管理员尚未启用 AI 文案"})
		return
	}
	var config struct {
		Provider string `json:"provider"`
		Endpoint string `json:"endpoint"`
		Model    string `json:"model"`
	}
	if json.Unmarshal([]byte(raw), &config) != nil {
		jsonOut(w, 500, nil)
		return
	}
	key, err := a.open(secret)
	if err != nil || key == "" {
		jsonOut(w, 500, map[string]string{"error": "AI 服务凭证不可用"})
		return
	}
	prompt := buildAICopyPrompt(in.Context, in.Tone)
	out, err := requestAICopy(r.Context(), aiCopyRequest{Provider: config.Provider, Endpoint: config.Endpoint, Model: config.Model, APIKey: key, Prompt: prompt})
	if err != nil {
		jsonOut(w, 502, map[string]string{"error": "AI 文案生成失败：" + err.Error()})
		return
	}
	jsonOut(w, 200, map[string]string{"text": out, "provider": config.Provider, "model": config.Model})
}

func buildAICopyPrompt(contextText, tone string) string {
	if strings.TrimSpace(tone) == "" {
		tone = "温暖、真诚、简洁"
	}
	return fmt.Sprintf("请根据以下家庭时间线素材，写一段自然的中文胶囊文案。语气：%s。不要编造素材没有的信息，控制在 120 字以内，只返回文案正文。\n\n素材：\n%s", tone, strings.TrimSpace(contextText))
}

func requestAICopy(ctx context.Context, in aiCopyRequest) (string, error) {
	endpoint, err := aiEndpoint(in.Provider, in.Endpoint)
	if err != nil {
		return "", err
	}
	var content any = in.Prompt
	if len(in.Images) > 0 {
		parts := []any{map[string]string{"type": "text", "text": in.Prompt}}
		for _, image := range in.Images {
			data := base64.StdEncoding.EncodeToString(image)
			if in.Provider == "anthropic" {
				parts = append(parts, map[string]any{"type": "image", "source": map[string]string{"type": "base64", "media_type": "image/jpeg", "data": data}})
			} else {
				parts = append(parts, map[string]any{"type": "image_url", "image_url": map[string]string{"url": "data:image/jpeg;base64," + data}})
			}
		}
		content = parts
	}
	messages := []any{map[string]any{"role": "user", "content": content}}
	var payload any
	if in.Provider == "anthropic" {
		payload = map[string]any{"model": in.Model, "max_tokens": 512, "messages": messages}
	} else if in.Provider == "openai" {
		options := map[string]any{"model": in.Model, "messages": messages}
		if len(in.Images) == 0 {
			options["temperature"] = 0.7
		}
		payload = options
	} else {
		return "", fmt.Errorf("当前启用的生成方式仅支持 OpenAI 兼容接口和 Anthropic")
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return "", fmt.Errorf("AI 接口地址无效")
	}
	req.Header.Set("Content-Type", "application/json")
	if in.Provider == "anthropic" {
		req.Header.Set("x-api-key", in.APIKey)
		req.Header.Set("anthropic-version", "2023-06-01")
	} else {
		req.Header.Set("Authorization", "Bearer "+in.APIKey)
	}
	client := http.Client{Timeout: 60 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			return "", fmt.Errorf("等待服务商响应超时")
		}
		return "", fmt.Errorf("无法连接服务商，请检查接口地址、网络和 HTTPS 证书")
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		if len(in.Images) > 0 && (resp.StatusCode == 400 || resp.StatusCode == 415 || resp.StatusCode == 422) {
			return "", fmt.Errorf("服务商拒绝图片请求（HTTP %d），请检查模型和接口是否支持视觉输入", resp.StatusCode)
		}
		return "", fmt.Errorf("服务商返回 HTTP %d", resp.StatusCode)
	}
	response, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			return "", fmt.Errorf("等待服务商响应超时")
		}
		return "", fmt.Errorf("读取服务商响应失败")
	}
	if in.Provider == "anthropic" {
		var result struct {
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
		}
		if json.Unmarshal(response, &result) != nil || len(result.Content) == 0 {
			return "", fmt.Errorf("服务商响应格式无效")
		}
		return strings.TrimSpace(result.Content[0].Text), nil
	}
	var result struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
	}
	if json.Unmarshal(response, &result) != nil || len(result.Choices) == 0 {
		return "", fmt.Errorf("服务商响应格式无效")
	}
	return strings.TrimSpace(result.Choices[0].Message.Content), nil
}

func aiEndpoint(provider, endpoint string) (string, error) {
	u, err := url.ParseRequestURI(endpoint)
	loopback := false
	if err == nil {
		ip := net.ParseIP(u.Hostname())
		loopback = u.Hostname() == "localhost" || (ip != nil && ip.IsLoopback())
	}
	if err != nil || (u.Scheme != "https" && !(u.Scheme == "http" && loopback)) || u.Host == "" || u.User != nil {
		return "", fmt.Errorf("AI 接口地址无效")
	}
	suffix := "/chat/completions"
	if provider == "anthropic" {
		suffix = "/messages"
		if strings.TrimRight(u.Path, "/") == "" {
			suffix = "/v1/messages"
		}
	} else if provider != "openai" {
		return "", fmt.Errorf("AI 服务商无效")
	}
	u.Path = strings.TrimRight(u.Path, "/")
	if !strings.HasSuffix(u.Path, suffix) {
		u.Path += suffix
	}
	return u.String(), nil
}
