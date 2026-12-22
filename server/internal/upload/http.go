// 上传主链的 HTTP 层（§7.3 #8-#11）。
package upload

import (
	"encoding/json"
	"errors"
	"net/http"

	"github.com/go-chi/chi/v5"

	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
	"github.com/well-time/well-time/server/internal/platform/objectstore"
)

// HTTP 暴露上传相关接口。
type HTTP struct {
	svc   *Service
	guard func(http.Handler) http.Handler
}

// NewHTTP 构造处理器。
func NewHTTP(svc *Service, guard func(http.Handler) http.Handler) *HTTP {
	return &HTTP{svc: svc, guard: guard}
}

// Routes 注册上传接口。
func (h *HTTP) Routes(r chi.Router) {
	r.With(h.guard).Post("/uploads:batch", h.requestUploads)
	r.With(h.guard).Post("/uploads/{id}/complete", h.complete)
	r.With(h.guard).Delete("/uploads/{id}", h.abort)
	r.With(h.guard).Post("/assets:batch", h.commitAssets)
	r.With(h.guard).Post("/assets:batch-urls", h.batchURLs)
	r.With(h.guard).Get("/assets/{id}", h.getAsset)
}

type uploadsBatchRequest struct {
	Items []UploadItem `json:"items"`
}

type completeRequest struct {
	Parts []struct {
		N    int    `json:"n"`
		ETag string `json:"etag"`
	} `json:"parts"`
}

type assetsBatchRequest struct {
	Assets []AssetInput `json:"assets"`
}

func (h *HTTP) requestUploads(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	var req uploadsBatchRequest
	if err := decodeBody(w, r, &req); err != nil {
		return
	}
	out, err := h.svc.RequestUploads(r.Context(), p.UserID, req.Items)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, out)
}

func (h *HTTP) complete(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	var req completeRequest
	if err := decodeBody(w, r, &req); err != nil {
		return
	}
	parts := make([]objectstore.Part, 0, len(req.Parts))
	for _, part := range req.Parts {
		if part.N <= 0 {
			httpkit.WriteError(w, r, httpkit.NewError(contract.CodePreconditionFailed, errors.New("分片号必须从 1 开始")))
			return
		}
		parts = append(parts, objectstore.Part{N: part.N, ETag: part.ETag})
	}
	res, err := h.svc.Complete(r.Context(), p.UserID, chi.URLParam(r, "id"), parts)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, res)
}

func (h *HTTP) abort(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	if err := h.svc.Abort(r.Context(), p.UserID, chi.URLParam(r, "id")); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, map[string]any{"aborted": true})
}

func (h *HTTP) commitAssets(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	var req assetsBatchRequest
	if err := decodeBody(w, r, &req); err != nil {
		return
	}
	res, err := h.svc.CommitAssets(r.Context(), p.UserID, req.Assets)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, res)
}

// decodeBody 读取 JSON；未知字段一律忽略，但超出 2 MB 的请求体直接拒绝。
func decodeBody(w http.ResponseWriter, r *http.Request, dst any) error {
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 2<<20)).Decode(dst); err != nil {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodePreconditionFailed, err))
		return err
	}
	return nil
}
