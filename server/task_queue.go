package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"
)

type backgroundTask struct {
	ID      string
	Kind    string
	ActorID string
	Payload string
	Attempt int
	Max     int
}

func (a *app) enqueueBackgroundTask(kind, actorID string, payload any) (string, error) {
	raw, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	taskID := id("task")
	_, err = a.db.Exec(`INSERT INTO background_tasks(id,kind,status,payload_json,actor_id,attempts,max_attempts,next_run_at,created_at,updated_at) VALUES(?,?,'pending',?,?,0,5,?,?,?)`, taskID, kind, string(raw), actorID, now(), now(), now())
	return taskID, err
}

func (a *app) backgroundTaskWorker() {
	_, _ = a.db.Exec("UPDATE background_tasks SET status='pending',next_run_at=? WHERE status='running'", now())
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for range ticker.C {
		a.processNextBackgroundTask()
	}
}

func (a *app) processNextBackgroundTask() {
	tx, err := a.db.Begin()
	if err != nil {
		return
	}
	defer tx.Rollback()
	var task backgroundTask
	err = tx.QueryRow(`SELECT id,kind,actor_id,payload_json,attempts,max_attempts FROM background_tasks WHERE status IN ('pending','retry') AND next_run_at<=? ORDER BY created_at LIMIT 1`, now()).Scan(&task.ID, &task.Kind, &task.ActorID, &task.Payload, &task.Attempt, &task.Max)
	if err != nil {
		return
	}
	if _, err = tx.Exec("UPDATE background_tasks SET status='running',attempts=attempts+1,updated_at=? WHERE id=?", now(), task.ID); err != nil {
		return
	}
	if err = tx.Commit(); err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 65*time.Second)
	defer cancel()
	var result any
	switch task.Kind {
	case "feishu_webhook":
		var in struct{ Event, Message string }
		if json.Unmarshal([]byte(task.Payload), &in) != nil {
			err = errors.New("任务数据无效")
		} else {
			err = a.deliverFeishu(ctx, in.Event, in.Message)
		}
	case "ai_copy":
		var in aiCopyTaskInput
		if json.Unmarshal([]byte(task.Payload), &in) != nil {
			err = errors.New("任务数据无效")
		} else {
			result, err = a.runAICopy(ctx, task.ActorID, in)
		}
	default:
		err = errors.New("未知后台任务")
	}
	if err == nil {
		raw, _ := json.Marshal(result)
		_, _ = a.db.Exec("UPDATE background_tasks SET status='succeeded',result_json=?,error_message='',updated_at=? WHERE id=?", string(raw), now(), task.ID)
		return
	}
	if errors.Is(err, errTaskCancelled) {
		_, _ = a.db.Exec("UPDATE background_tasks SET status='cancelled',error_message=?,updated_at=? WHERE id=?", err.Error(), now(), task.ID)
		return
	}
	nextAttempt := task.Attempt + 1
	status := "retry"
	if nextAttempt >= task.Max {
		status = "failed"
	}
	delay := time.Duration(1<<min(nextAttempt, 8)) * time.Second
	_, _ = a.db.Exec("UPDATE background_tasks SET status=?,error_message=?,next_run_at=?,updated_at=? WHERE id=?", status, err.Error(), now()+delay.Milliseconds(), now(), task.ID)
}

var errTaskCancelled = errors.New("集成已停用或授权已撤回")

func (a *app) deliverFeishu(ctx context.Context, event, message string) error {
	var enabled int
	var raw, secret string
	if err := a.db.QueryRow("SELECT enabled,config_json,secret_cipher FROM integration_configs WHERE kind='feishu-webhook'").Scan(&enabled, &raw, &secret); err != nil || enabled == 0 {
		return errTaskCancelled
	}
	var config struct {
		Events []string `json:"events"`
	}
	if json.Unmarshal([]byte(raw), &config) != nil {
		return errors.New("飞书配置不可用")
	}
	allowed := false
	for _, item := range config.Events {
		allowed = allowed || item == event
	}
	if !allowed {
		return errTaskCancelled
	}
	endpoint, err := a.open(secret)
	if err != nil || endpoint == "" {
		return errors.New("飞书凭证不可用")
	}
	return postFeishuText(ctx, endpoint, "清来 Clara · "+message)
}

type aiCopyTaskInput struct {
	Context  string   `json:"context"`
	Tone     string   `json:"tone"`
	MediaIDs []string `json:"mediaIds,omitempty"`
}

func (a *app) runAICopy(ctx context.Context, actorID string, in aiCopyTaskInput) (map[string]string, error) {
	var enabled int
	var raw, secret string
	if err := a.db.QueryRow("SELECT enabled,config_json,secret_cipher FROM integration_configs WHERE kind='ai-copy'").Scan(&enabled, &raw, &secret); err != nil || enabled == 0 {
		return nil, errTaskCancelled
	}
	var config struct{ Provider, Endpoint, Model string }
	if json.Unmarshal([]byte(raw), &config) != nil {
		return nil, errors.New("AI 配置不可用")
	}
	key, err := a.open(secret)
	if err != nil || key == "" {
		return nil, errors.New("AI 服务凭证不可用")
	}
	images, err := a.aiCopyImages(ctx, actorID, in.MediaIDs)
	if err != nil {
		return nil, err
	}
	prompt := buildAICopyPrompt(in.Context, in.Tone)
	if len(images) > 0 {
		prompt += "\n附带的图片包括照片和视频抽帧。请结合可见画面写文案，不要推断具体人物身份、对白、地点或事件；文字素材为空时，仅根据画面生成。"
	}
	text, err := requestAICopy(ctx, aiCopyRequest{Provider: config.Provider, Endpoint: config.Endpoint, Model: config.Model, APIKey: key, Prompt: prompt, Images: images})
	if err == nil && text == "" && len(images) > 0 {
		return nil, errors.New("模型未返回文案，请检查模型的视觉输入支持")
	}
	if err != nil {
		return nil, err
	}
	return map[string]string{"text": text, "provider": config.Provider, "model": config.Model}, nil
}

func (a *app) aiCopyTasks(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, map[string]string{"error": "未登录"})
		return
	}
	if r.Method != http.MethodPost && r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	var enabled int
	if err := a.db.QueryRow("SELECT enabled FROM integration_configs WHERE kind='ai-copy'").Scan(&enabled); err != nil || enabled == 0 {
		jsonOut(w, http.StatusConflict, map[string]string{"error": "实例管理员尚未启用 AI 文案"})
		return
	}
	if r.Method == http.MethodGet {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	var in aiCopyTaskInput
	if !body(r, &in) || len([]rune(in.Context)) > 8000 {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "文案素材无效或超过 8000 字"})
		return
	}
	if strings.TrimSpace(in.Context) == "" && len(in.MediaIDs) == 0 {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "请填写标题、正文或选用图片和视频"})
		return
	}
	if len(in.MediaIDs) > maxAICopyAttachments {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "最多选择 4 个附件"})
		return
	}
	seen := make(map[string]bool)
	for _, mediaID := range in.MediaIDs {
		if seen[mediaID] {
			jsonOut(w, http.StatusBadRequest, map[string]string{"error": "请勿重复选择同一附件"})
			return
		}
		seen[mediaID] = true
		if _, _, err := a.authorizedMediaFile(r.Context(), mediaID, u.ID); err != nil {
			jsonOut(w, http.StatusForbidden, map[string]string{"error": "所选附件不可访问"})
			return
		}
	}
	taskID, err := a.enqueueBackgroundTask("ai_copy", u.ID, in)
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	jsonOut(w, http.StatusAccepted, map[string]any{"id": taskID, "status": "pending"})
}

func (a *app) aiCopyTaskStatus(w http.ResponseWriter, r *http.Request) {
	u, ok := a.current(r)
	if !ok {
		jsonOut(w, http.StatusUnauthorized, map[string]string{"error": "未登录"})
		return
	}
	if r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	taskID := strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/ai/copy/tasks/"), "/")
	var owner, status, result, errorMessage string
	var attempts int
	if err := a.db.QueryRow("SELECT actor_id,status,result_json,error_message,attempts FROM background_tasks WHERE id=? AND kind='ai_copy'", taskID).Scan(&owner, &status, &result, &errorMessage, &attempts); err != nil || owner != u.ID {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	var output any
	if result != "" {
		_ = json.Unmarshal([]byte(result), &output)
	}
	jsonOut(w, http.StatusOK, map[string]any{"id": taskID, "status": status, "result": output, "error": errorMessage, "attempts": attempts})
}

func (a *app) adminTasks(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.requireInstanceAdmin(w, r); !ok {
		return
	}
	if r.Method != http.MethodGet {
		jsonOut(w, http.StatusMethodNotAllowed, nil)
		return
	}
	rows, err := a.db.Query("SELECT id,kind,status,error_message,attempts,max_attempts,created_at,updated_at FROM background_tasks ORDER BY created_at DESC LIMIT 200")
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	defer rows.Close()
	items := []map[string]any{}
	for rows.Next() {
		var id, kind, status, message string
		var attempts, maxAttempts int
		var createdAt, updatedAt int64
		if rows.Scan(&id, &kind, &status, &message, &attempts, &maxAttempts, &createdAt, &updatedAt) == nil {
			items = append(items, map[string]any{"id": id, "kind": kind, "status": status, "error": message, "attempts": attempts, "maxAttempts": maxAttempts, "createdAt": createdAt, "updatedAt": updatedAt})
		}
	}
	jsonOut(w, http.StatusOK, map[string]any{"items": items})
}

func (a *app) adminTaskActions(w http.ResponseWriter, r *http.Request) {
	if _, ok := a.requireInstanceAdmin(w, r); !ok {
		return
	}
	parts := strings.Split(strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/admin/tasks/"), "/"), "/")
	if len(parts) != 2 || r.Method != http.MethodPost {
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	var result sql.Result
	var err error
	switch parts[1] {
	case "retry":
		result, err = a.db.Exec("UPDATE background_tasks SET status='pending',attempts=0,error_message='',next_run_at=?,updated_at=? WHERE id=? AND status IN ('failed','cancelled')", now(), now(), parts[0])
	case "cancel":
		result, err = a.db.Exec("UPDATE background_tasks SET status='cancelled',error_message='管理员已取消',updated_at=? WHERE id=? AND status IN ('pending','retry')", now(), parts[0])
	default:
		jsonOut(w, http.StatusNotFound, nil)
		return
	}
	if err != nil {
		jsonOut(w, http.StatusInternalServerError, nil)
		return
	}
	changed, _ := result.RowsAffected()
	if changed == 0 {
		jsonOut(w, http.StatusConflict, map[string]string{"error": "任务状态不允许此操作"})
		return
	}
	jsonOut(w, http.StatusOK, map[string]string{"status": "updated"})
}
