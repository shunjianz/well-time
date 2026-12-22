// Package httpkit 提供统一的 HTTP 响应封装与中间件。
//
// 响应格式（§7.3）：成功 {"ok":true,"data":…}，失败 {"ok":false,"error":{"code","message","retryable"}}。
package httpkit

import (
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"

	"github.com/well-time/well-time/server/internal/contract"
)

// Envelope 是统一响应外壳。
type Envelope struct {
	OK    bool        `json:"ok"`
	Data  interface{} `json:"data,omitempty"`
	Error *ErrorBody  `json:"error,omitempty"`
}

// ErrorBody 是失败响应的 error 字段。
type ErrorBody struct {
	Code      string         `json:"code"`
	Message   string         `json:"message"`
	Retryable bool           `json:"retryable"`
	Details   map[string]any `json:"details,omitempty"`
}

// APIError 是业务错误：带契约错误码与可选附加字段。
type APIError struct {
	Code    contract.ErrorCode
	Message string
	Details map[string]any
	Cause   error
}

func (e *APIError) Error() string {
	if e.Cause != nil {
		return string(e.Code) + ": " + e.Cause.Error()
	}
	return string(e.Code) + ": " + e.Message
}

// Unwrap 支持 errors.Is/As 穿透到底层错误。
func (e *APIError) Unwrap() error { return e.Cause }

// NewError 构造业务错误；message 为空时取契约里的默认简述。
func NewError(code contract.ErrorCode, cause error) *APIError {
	def, ok := contract.Lookup(code)
	msg := "请求未能完成"
	if ok {
		msg = def.Message
	}
	return &APIError{Code: code, Message: msg, Cause: cause}
}

// WithDetails 附带客户端需要的结构化字段（如 QUOTA_EXCEEDED 的 usedBytes/quotaBytes/needBytes）。
func (e *APIError) WithDetails(kv map[string]any) *APIError {
	e.Details = kv
	return e
}

// asAPIError 把任意 error 归一成 APIError；未知错误一律 INTERNAL，绝不把内部细节写给客户端。
func asAPIError(err error) *APIError {
	var apiErr *APIError
	if errors.As(err, &apiErr) {
		return apiErr
	}
	return NewError(contract.CodeInternal, err)
}

// WriteData 输出成功响应。
func WriteData(w http.ResponseWriter, status int, data any) {
	writeJSON(w, status, Envelope{OK: true, Data: data})
}

// WriteError 输出失败响应；未知错误只回 INTERNAL，细节进日志。
func WriteError(w http.ResponseWriter, r *http.Request, err error) {
	apiErr := asAPIError(err)
	def, ok := contract.Lookup(apiErr.Code)
	if !ok {
		// 契约里没有的码属于编码问题：对外降级为 INTERNAL，避免泄漏内部语义。
		apiErr = NewError(contract.CodeInternal, err)
		def, _ = contract.Lookup(contract.CodeInternal)
	}
	if def.HTTPStatus >= 500 {
		slog.ErrorContext(r.Context(), "请求处理失败",
			slog.String("code", string(apiErr.Code)),
			slog.String("method", r.Method),
			slog.String("path", r.URL.Path),
			slog.String("err", errText(apiErr)),
		)
	}
	writeJSON(w, def.HTTPStatus, Envelope{OK: false, Error: &ErrorBody{
		Code:      string(apiErr.Code),
		Message:   apiErr.Message,
		Retryable: def.Retryable,
		Details:   apiErr.Details,
	}})
}

func errText(e *APIError) string {
	if e.Cause != nil {
		return e.Cause.Error()
	}
	return e.Message
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	// 业务响应一律不缓存（元数据也不该被中间层留存）。
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(body); err != nil {
		slog.Error("写响应失败", slog.String("err", err.Error()))
	}
}
