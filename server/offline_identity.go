package main

import (
	"net/http"
	"strconv"
)

// A queued browser request must still act as the account and instance that
// created it. The session cookie can change in another tab between requests.
func (a *app) guardOfflineIdentity(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		expectedUser := r.Header.Get("X-Clara-Expected-User")
		expectedInstance := r.Header.Get("X-Clara-Expected-Instance")
		if expectedUser == "" && expectedInstance == "" {
			next.ServeHTTP(w, r)
			return
		}
		u, ok := a.current(r)
		if !ok {
			jsonOut(w, http.StatusUnauthorized, map[string]string{"error": "请登录离线工作区的账号"})
			return
		}
		var instance string
		var history int64
		if err := a.db.QueryRow("SELECT instance_uuid,history_generation FROM instance WHERE id=1").Scan(&instance, &history); err != nil {
			jsonOut(w, http.StatusInternalServerError, map[string]string{"error": "暂时无法核验实例"})
			return
		}
		if expectedUser != u.ID || expectedInstance != instance {
			jsonOut(w, http.StatusConflict, map[string]string{"code": "offline_account_changed", "error": "账号或实例已切换，请重新核验离线工作区"})
			return
		}
		if expected := r.Header.Get("X-Clara-Expected-History"); expected != "" && expected != strconv.FormatInt(history, 10) {
			jsonOut(w, http.StatusConflict, map[string]string{"code": "offline_history_changed", "error": "实例历史已变化，请重新打开离线工作区"})
			return
		}
		next.ServeHTTP(w, r)
	})
}
