package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestOfflineIdentityGuard(t *testing.T) {
	a, _ := testApp(t)
	for _, userID := range []string{"owner", "other"} {
		if _, err := a.db.Exec("INSERT INTO users VALUES(?,?,?,?,?,?)", userID, userID, userID, "", "member", now()); err != nil {
			t.Fatal(err)
		}
	}
	ownerToken, err := a.createSession("owner")
	if err != nil {
		t.Fatal(err)
	}
	otherToken, err := a.createSession("other")
	if err != nil {
		t.Fatal(err)
	}
	var instance string
	if err := a.db.QueryRow("SELECT instance_uuid FROM instance WHERE id=1").Scan(&instance); err != nil {
		t.Fatal(err)
	}
	handler := a.guardOfflineIdentity(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusAccepted)
	}))
	cases := []struct {
		name, token, user, instance, history string
		want                                 int
	}{
		{"legacy", "", "", "", "", http.StatusAccepted},
		{"matching session", ownerToken, "owner", instance, "1", http.StatusAccepted},
		{"expired session", "", "owner", instance, "", http.StatusUnauthorized},
		{"account switch", otherToken, "owner", instance, "", http.StatusConflict},
		{"instance switch", ownerToken, "owner", instance + "-restored", "", http.StatusConflict},
		{"missing instance", ownerToken, "owner", "", "", http.StatusConflict},
		{"history restored", ownerToken, "owner", instance, "0", http.StatusConflict},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodPost, "/api/v1/sync/operations", nil)
			if tc.token != "" {
				req.AddCookie(&http.Cookie{Name: "clara_session", Value: tc.token})
			}
			req.Header.Set("X-Clara-Expected-User", tc.user)
			req.Header.Set("X-Clara-Expected-Instance", tc.instance)
			req.Header.Set("X-Clara-Expected-History", tc.history)
			res := httptest.NewRecorder()
			handler.ServeHTTP(res, req)
			if res.Code != tc.want {
				t.Fatalf("status = %d, want %d, body = %s", res.Code, tc.want, res.Body.String())
			}
		})
	}
}
