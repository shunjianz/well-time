// 相册的 HTTP 层（§7.4）。
package albums

import (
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

// HTTP 暴露相册接口。
type HTTP struct {
	svc   *Service
	guard func(http.Handler) http.Handler
}

// NewHTTP 构造处理器。
func NewHTTP(svc *Service, guard func(http.Handler) http.Handler) *HTTP {
	return &HTTP{svc: svc, guard: guard}
}

// Routes 注册相册接口。
func (h *HTTP) Routes(r chi.Router) {
	r.With(h.guard).Post("/albums", h.create)
	r.With(h.guard).Get("/albums", h.list)
	r.With(h.guard).Get("/albums/{id}", h.detail)
	r.With(h.guard).Patch("/albums/{id}", h.rename)
	r.With(h.guard).Get("/albums/{id}/items", h.items)
	r.With(h.guard).Post("/albums/{id}/items:batch", h.addItems)
	r.With(h.guard).Post("/albums/{id}/items:remove", h.removeItems)
	r.With(h.guard).Post("/albums/{id}/trash", h.trash)
	r.With(h.guard).Post("/albums/{id}/restore", h.restore)
	r.With(h.guard).Post("/albums/{id}/purge", h.purge)
}

func (h *HTTP) create(w http.ResponseWriter, r *http.Request) {
	p, ok := principal(w, r)
	if !ok {
		return
	}
	var in CreateInput
	if err := decode(w, r, &in); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	out, err := h.svc.Create(r.Context(), p.UserID, in)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, out)
}

func (h *HTTP) list(w http.ResponseWriter, r *http.Request) {
	p, ok := principal(w, r)
	if !ok {
		return
	}
	items, err := h.svc.List(r.Context(), p.UserID, strings.TrimSpace(r.URL.Query().Get("scope")))
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, map[string]any{"items": items})
}

func (h *HTTP) detail(w http.ResponseWriter, r *http.Request) {
	p, ok := principal(w, r)
	if !ok {
		return
	}
	out, err := h.svc.Detail(r.Context(), p.UserID, chi.URLParam(r, "id"))
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, out)
}

func (h *HTTP) rename(w http.ResponseWriter, r *http.Request) {
	p, ok := principal(w, r)
	if !ok {
		return
	}
	var in struct {
		NameCT  string `json:"nameCt"`
		NameAlg string `json:"nameAlg"`
	}
	if err := decode(w, r, &in); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	out, err := h.svc.Rename(r.Context(), p.UserID, chi.URLParam(r, "id"), in.NameCT, in.NameAlg)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, out)
}

func (h *HTTP) items(w http.ResponseWriter, r *http.Request) {
	p, ok := principal(w, r)
	if !ok {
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
	page, err := h.svc.Items(r.Context(), p.UserID, chi.URLParam(r, "id"),
		strings.TrimSpace(q.Get("cursor")), limit, strings.TrimSpace(q.Get("groupBy")))
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, page)
}

func (h *HTTP) addItems(w http.ResponseWriter, r *http.Request) {
	p, ok := principal(w, r)
	if !ok {
		return
	}
	var in struct {
		Items []AddItem `json:"items"`
	}
	if err := decode(w, r, &in); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	added, skipped, err := h.svc.AddItems(r.Context(), p.UserID, chi.URLParam(r, "id"), in.Items)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, map[string]any{"added": added, "skipped": skipped})
}

func (h *HTTP) removeItems(w http.ResponseWriter, r *http.Request) {
	p, ok := principal(w, r)
	if !ok {
		return
	}
	var in struct {
		AssetIDs []string `json:"assetIds"`
	}
	if err := decode(w, r, &in); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	removed, err := h.svc.RemoveItems(r.Context(), p.UserID, chi.URLParam(r, "id"), in.AssetIDs)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, map[string]any{"removed": removed})
}

func (h *HTTP) trash(w http.ResponseWriter, r *http.Request) {
	h.stateChange(w, r, func(userID, albumID string) (Album, error) {
		return h.svc.Trash(r.Context(), userID, albumID)
	})
}

func (h *HTTP) restore(w http.ResponseWriter, r *http.Request) {
	h.stateChange(w, r, func(userID, albumID string) (Album, error) {
		return h.svc.Restore(r.Context(), userID, albumID)
	})
}

func (h *HTTP) stateChange(w http.ResponseWriter, r *http.Request, fn func(string, string) (Album, error)) {
	p, ok := principal(w, r)
	if !ok {
		return
	}
	out, err := fn(p.UserID, chi.URLParam(r, "id"))
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, out)
}

func (h *HTTP) purge(w http.ResponseWriter, r *http.Request) {
	p, ok := principal(w, r)
	if !ok {
		return
	}
	if err := h.svc.Purge(r.Context(), p.UserID, chi.URLParam(r, "id")); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, map[string]any{"queued": true})
}

func principal(w http.ResponseWriter, r *http.Request) (auth.Principal, bool) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return auth.Principal{}, false
	}
	return p, true
}

func decode(w http.ResponseWriter, r *http.Request, out any) error {
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256<<10)).Decode(out); err != nil {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("请求体必须是 JSON"))
	}
	return nil
}
