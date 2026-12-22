// 云图库读侧的 HTTP 层（§7.3 #42/#16/#14）。
package library

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/go-chi/chi/v5"

	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// HTTP 暴露云图库读侧接口。
type HTTP struct {
	svc   *Service
	guard func(http.Handler) http.Handler
}

// NewHTTP 构造处理器。
func NewHTTP(svc *Service, guard func(http.Handler) http.Handler) *HTTP {
	return &HTTP{svc: svc, guard: guard}
}

// Routes 注册读侧接口。
//
// `/sync/changes` 也在这里：MVP 阶段云图库是唯一的变更作用域（相册事件随相册一起接入），
// 客户端的增量对账只推这一个游标，拆成两个包只会让事务里写日志的地方多一处耦合。
func (h *HTTP) Routes(r chi.Router) {
	r.With(h.guard).Get("/library/assets", h.listAssets)
	r.With(h.guard).Get("/library/usage", h.usage)
	r.With(h.guard).Get("/sync/changes", h.changes)

	// 回收站（§8.10）：删除 / 恢复 / 清空 / 列表。
	r.With(h.guard).Post("/library/assets:trash", h.trashAssets)
	r.With(h.guard).Post("/library/assets:restore", h.restoreAssets)
	r.With(h.guard).Post("/library/assets:purge", h.purgeAssets)
	r.With(h.guard).Get("/library/trash", h.listTrash)
}

func (h *HTTP) listAssets(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	q := r.URL.Query()
	limit := 0
	if raw := strings.TrimSpace(q.Get("limit")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n <= 0 {
			httpkit.WriteError(w, r, httpkit.NewError(contract.CodePreconditionFailed,
				errors.New("limit 必须是正整数")))
			return
		}
		limit = n
	}
	params := ListParams{
		Cursor:   strings.TrimSpace(q.Get("cursor")),
		Limit:    limit,
		GroupBy:  strings.TrimSpace(q.Get("groupBy")),
		Sources:  nonEmpty(q["source"]),
		DeviceID: strings.TrimSpace(q.Get("deviceId")),
	}
	// 兼容逗号分隔的写法：source=camera,screenshot 与 source=camera&source=screenshot 等价。
	if len(params.Sources) > 0 {
		sources := make([]string, 0, len(params.Sources))
		for _, s := range params.Sources {
			for _, part := range strings.Split(s, ",") {
				if part = strings.TrimSpace(part); part != "" {
					sources = append(sources, part)
				}
			}
		}
		params.Sources = sources
	}

	page, err := h.svc.ListAssets(r.Context(), p.UserID, params)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, page)
}

func (h *HTTP) usage(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	out, err := h.svc.Usage(r.Context(), p.UserID)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, out)
}

func (h *HTTP) changes(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	q := r.URL.Query()
	var since *int64
	if raw := strings.TrimSpace(q.Get("since")); raw != "" {
		n, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || n < 0 {
			httpkit.WriteError(w, r, httpkit.NewError(contract.CodePreconditionFailed,
				errors.New("since 必须是非负整数")))
			return
		}
		since = &n
	}
	limit := 0
	if raw := strings.TrimSpace(q.Get("limit")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n <= 0 {
			httpkit.WriteError(w, r, httpkit.NewError(contract.CodePreconditionFailed,
				errors.New("limit 必须是正整数")))
			return
		}
		limit = n
	}
	page, err := h.svc.Changes(r.Context(), p.UserID, since, limit)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, page)
}

// mutateRequest 是删除 / 恢复 / 清空三个接口的入参（一次最多 100 个）。
type mutateRequest struct {
	AssetIDs []string `json:"assetIds"`
}

func (h *HTTP) trashAssets(w http.ResponseWriter, r *http.Request) {
	h.mutate(w, r, func(ctx context.Context, userID string, ids []string) (MutateResult, error) {
		return h.svc.TrashAssets(ctx, userID, ids)
	})
}

func (h *HTTP) restoreAssets(w http.ResponseWriter, r *http.Request) {
	h.mutate(w, r, func(ctx context.Context, userID string, ids []string) (MutateResult, error) {
		return h.svc.RestoreAssets(ctx, userID, ids)
	})
}

func (h *HTTP) purgeAssets(w http.ResponseWriter, r *http.Request) {
	h.mutate(w, r, func(ctx context.Context, userID string, ids []string) (MutateResult, error) {
		return h.svc.PurgeAssets(ctx, userID, ids)
	})
}

func (h *HTTP) mutate(
	w http.ResponseWriter,
	r *http.Request,
	fn func(context.Context, string, []string) (MutateResult, error),
) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	var req mutateRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&req); err != nil {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodePreconditionFailed,
			errors.New("请求体必须是 JSON，例如 {\"assetIds\":[\"...\"]}")))
		return
	}
	out, err := fn(r.Context(), p.UserID, req.AssetIDs)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, out)
}

func (h *HTTP) listTrash(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	q := r.URL.Query()
	limit := 0
	if raw := strings.TrimSpace(q.Get("limit")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n <= 0 {
			httpkit.WriteError(w, r, httpkit.NewError(contract.CodePreconditionFailed,
				errors.New("limit 必须是正整数")))
			return
		}
		limit = n
	}
	page, err := h.svc.Trash(r.Context(), p.UserID, strings.TrimSpace(q.Get("cursor")), limit)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, page)
}

// nonEmpty 去掉空串，避免 `?source=` 被当成"筛选空来源"。
func nonEmpty(in []string) []string {
	out := make([]string, 0, len(in))
	for _, s := range in {
		if s = strings.TrimSpace(s); s != "" {
			out = append(out, s)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}
