package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestAICopyAPITestUsesDraftWithoutSaving(t *testing.T) {
	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var request struct {
			Model    string              `json:"model"`
			Messages []map[string]string `json:"messages"`
		}
		if err := json.NewDecoder(r.Body).Decode(&request); err != nil || len(request.Messages) != 1 ||
			!strings.Contains(request.Messages[0]["content"], "连接测试") {
			t.Errorf("unexpected test prompt: %v", err)
		}
		switch r.URL.Path {
		case "/v1/chat/completions":
			if request.Model != "draft-model" || r.Header.Get("Authorization") != "Bearer saved-key" {
				t.Error("OpenAI request was not sent with the draft model and saved key")
			}
			fmt.Fprint(w, `{"choices":[{"message":{"content":"OK"}}]}`)
		case "/v1/messages":
			if r.Header.Get("x-api-key") != "draft-key" || r.Header.Get("anthropic-version") == "" {
				t.Error("Anthropic request was not sent with the draft key and version")
			}
			if request.Model == "rejected" {
				w.WriteHeader(http.StatusUnauthorized)
				fmt.Fprint(w, "draft-key")
				return
			}
			fmt.Fprint(w, `{"content":[{"text":"OK"}]}`)
		default:
			t.Errorf("unexpected request path: %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer upstream.Close()
	transport := http.DefaultTransport
	http.DefaultTransport = upstream.Client().Transport
	defer func() { http.DefaultTransport = transport }()

	a, mux := testApp(t)
	call(t, mux, "POST", "/api/v1/auth/setup", "", map[string]string{"Login": "owner", "Password": "secret12", "Name": "Owner"})
	_, login := call(t, mux, "POST", "/api/v1/auth/login", "", map[string]string{"Login": "owner", "Password": "secret12", "Client": "app"})
	token := login["token"].(string)
	const settings = "/api/v1/admin/integrations/ai-copy"
	saved := map[string]any{"provider": "openai", "endpoint": upstream.URL + "/v1", "model": "saved-model", "apiKey": "saved-key"}
	if status, result := call(t, mux, "PUT", settings, token, saved); status != 200 {
		t.Fatalf("save status=%d result=%v", status, result)
	}
	before := a.readIntegrationConfig("ai-copy")
	tests := []struct {
		name, provider, endpoint, model, key, token string
		status                                      int
	}{
		{"unauthenticated", "openai", upstream.URL + "/v1", "draft-model", "", "", 401},
		{"saved key", "openai", upstream.URL + "/v1/chat/completions/", "draft-model", "", token, 200},
		{"draft key", "anthropic", upstream.URL, "draft-model", "draft-key", token, 200},
		{"upstream rejection", "anthropic", upstream.URL, "rejected", "draft-key", token, 502},
		{"different destination", "openai", upstream.URL + "/other", "draft-model", "", token, 400},
		{"removed provider", "chatgpt", upstream.URL, "draft-model", "", token, 400},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			status, result := call(t, mux, "POST", settings+"/test", test.token, map[string]string{
				"provider": test.provider, "endpoint": test.endpoint, "model": test.model, "apiKey": test.key,
			})
			if status != test.status || status == 200 && (result["ok"] != true || result["elapsedMs"] == nil) {
				t.Fatalf("status=%d result=%v", status, result)
			}
			if strings.Contains(fmt.Sprint(result), "saved-key") || strings.Contains(fmt.Sprint(result), "draft-key") {
				t.Fatal("test response exposed credentials")
			}
		})
	}
	after := a.readIntegrationConfig("ai-copy")
	if fmt.Sprint(before) != fmt.Sprint(after) || after["enabled"] != false {
		t.Fatalf("test changed saved settings: before=%v after=%v", before, after)
	}
}
