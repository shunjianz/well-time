package auth

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"time"

	"github.com/go-chi/chi/v5"

	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// maxBodyBytes 限制请求体：这些接口的入参都是小 JSON（信封最大几百字节）。
const maxBodyBytes = 64 << 10

// HTTP 暴露 auth 的接口处理器。
type HTTP struct {
	svc *Service
}

// NewHTTP 构造处理器。
func NewHTTP(svc *Service) *HTTP { return &HTTP{svc: svc} }

// Routes 注册 §7.3 的 #1~#7。
func (h *HTTP) Routes(r chi.Router) {
	r.Post("/auth/sms:send", h.sendSMS)
	r.Post("/auth/sms:verify", h.verifySMS)
	r.Post("/auth/wechat:exchange", h.wechatExchange)
	r.Post("/auth/refresh", h.refresh)
	// register:complete 用的是注册票据，不是用户令牌，因此不套 RequireUser。
	r.Post("/auth/register:complete", h.registerComplete)
	r.With(h.svc.RequireUser).Post("/devices/{id}/revoke", h.revokeDevice)
}

type deviceDTO struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Platform string `json:"platform"`
}

func (d deviceDTO) toInput() DeviceInput {
	return DeviceInput{ID: d.ID, Name: d.Name, Platform: d.Platform}
}

type sendSMSRequest struct {
	Phone string `json:"phone"`
}

type sendSMSResponse struct {
	MaskedPhone      string `json:"maskedPhone"`
	ExpiresInSeconds int    `json:"expiresInSeconds"`
}

func (h *HTTP) sendSMS(w http.ResponseWriter, r *http.Request) {
	var req sendSMSRequest
	if err := decodeJSON(r, &req); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	res, err := h.svc.SendSMS(r.Context(), clientIP(r), req.Phone)
	if err != nil {
		writeRateLimited(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, sendSMSResponse{MaskedPhone: res.MaskedPhone, ExpiresInSeconds: res.ExpiresIn})
}

type verifySMSRequest struct {
	Phone  string    `json:"phone"`
	Code   string    `json:"code"`
	Device deviceDTO `json:"device"`
}

func (h *HTTP) verifySMS(w http.ResponseWriter, r *http.Request) {
	var req verifySMSRequest
	if err := decodeJSON(r, &req); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	res, err := h.svc.VerifySMS(r.Context(), clientIP(r), req.Phone, req.Code, req.Device.toInput())
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, loginPayload(res))
}

type wechatRequest struct {
	Code   string    `json:"code"`
	Device deviceDTO `json:"device"`
}

func (h *HTTP) wechatExchange(w http.ResponseWriter, r *http.Request) {
	var req wechatRequest
	if err := decodeJSON(r, &req); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	if req.Code == "" {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeWechatCodeInvalid, errors.New("缺少 code")))
		return
	}
	res, err := h.svc.WechatLogin(r.Context(), req.Code, req.Device.toInput())
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, loginPayload(res))
}

type refreshRequest struct {
	RefreshToken string `json:"refreshToken"`
}

type tokenPayload struct {
	Registered             bool   `json:"registered"`
	AccessToken            string `json:"accessToken,omitempty"`
	AccessTokenExpiresAt   string `json:"accessTokenExpiresAt,omitempty"`
	RefreshToken           string `json:"refreshToken,omitempty"`
	RefreshTokenExpiresAt  string `json:"refreshTokenExpiresAt,omitempty"`
	RegisterToken          string `json:"registerToken,omitempty"`
	RegisterTokenExpiresAt string `json:"registerTokenExpiresAt,omitempty"`
	MaskedPhone            string `json:"maskedPhone,omitempty"`
}

func (h *HTTP) refresh(w http.ResponseWriter, r *http.Request) {
	var req refreshRequest
	if err := decodeJSON(r, &req); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	pair, err := h.svc.Refresh(r.Context(), req.RefreshToken)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, tokenPayload{
		Registered:            true,
		AccessToken:           pair.AccessToken,
		AccessTokenExpiresAt:  formatTime(pair.AccessExpiresAt),
		RefreshToken:          pair.RefreshToken,
		RefreshTokenExpiresAt: formatTime(pair.RefreshExpiresAt),
	})
}

func loginPayload(res LoginResult) tokenPayload {
	out := tokenPayload{MaskedPhone: res.MaskedPhone}
	if !res.Registered {
		out.RegisterToken = res.RegisterToken
		out.RegisterTokenExpiresAt = formatTime(res.RegisterExpiresAt)
		return out
	}
	out.Registered = true
	if res.Tokens != nil {
		out.AccessToken = res.Tokens.AccessToken
		out.AccessTokenExpiresAt = formatTime(res.Tokens.AccessExpiresAt)
		out.RefreshToken = res.Tokens.RefreshToken
		out.RefreshTokenExpiresAt = formatTime(res.Tokens.RefreshExpiresAt)
	}
	return out
}

type registerKeysDTO struct {
	MKSalt             string          `json:"mkSalt"`
	Argon2Params       json.RawMessage `json:"argon2Params"`
	MKEnvelopeRecovery string          `json:"mkEnvelopeRecovery"`
	MKEnvelopePass     string          `json:"mkEnvelopePass"`
	UKPub              string          `json:"ukPub"`
	UKPrivWrapped      string          `json:"ukPrivWrapped"`
}

type registerLibraryDTO struct {
	ID         string `json:"id"`
	LKWrapped  string `json:"lkWrapped"`
	Alg        string `json:"alg"`
	KeyVersion int    `json:"keyVersion"`
}

type registerRequest struct {
	UserID  string             `json:"userId"`
	Keys    registerKeysDTO    `json:"keys"`
	Library registerLibraryDTO `json:"library"`
	Device  deviceDTO          `json:"device"`
}

func (h *HTTP) registerComplete(w http.ResponseWriter, r *http.Request) {
	var req registerRequest
	if err := decodeJSON(r, &req); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	in, err := req.toInput()
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	pair, err := h.svc.Register(r.Context(), bearerToken(r), in)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, tokenPayload{
		Registered:            true,
		AccessToken:           pair.AccessToken,
		AccessTokenExpiresAt:  formatTime(pair.AccessExpiresAt),
		RefreshToken:          pair.RefreshToken,
		RefreshTokenExpiresAt: formatTime(pair.RefreshExpiresAt),
	})
}

func (req registerRequest) toInput() (RegisterInput, error) {
	in := RegisterInput{
		UserID:       req.UserID,
		Argon2Params: req.Keys.Argon2Params,
		LibraryID:    req.Library.ID,
		LibraryAlg:   req.Library.Alg,
		KeyVersion:   req.Library.KeyVersion,
		Device:       req.Device.toInput(),
	}
	if in.LibraryAlg == "" {
		in.LibraryAlg = contract.AlgXChaCha20Poly1305
	}
	if in.KeyVersion == 0 {
		in.KeyVersion = 1
	}
	var err error
	fields := []struct {
		name string
		src  string
		dst  *[]byte
	}{
		{"mkSalt", req.Keys.MKSalt, &in.MKSalt},
		{"mkEnvelopeRecovery", req.Keys.MKEnvelopeRecovery, &in.MKEnvelopeReco},
		{"mkEnvelopePass", req.Keys.MKEnvelopePass, &in.MKEnvelopePass},
		{"ukPub", req.Keys.UKPub, &in.UKPub},
		{"ukPrivWrapped", req.Keys.UKPrivWrapped, &in.UKPrivWrapped},
		{"lkWrapped", req.Library.LKWrapped, &in.LKWrapped},
	}
	for _, f := range fields {
		if f.src == "" {
			continue // 可选字段（mkEnvelopePass）允许缺省
		}
		if *f.dst, err = decodeBase64(f.name, f.src); err != nil {
			return RegisterInput{}, err
		}
	}
	return in, nil
}

func (h *HTTP) revokeDevice(w http.ResponseWriter, r *http.Request) {
	p, ok := PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	deviceID := chi.URLParam(r, "id")
	if err := h.svc.RevokeDevice(r.Context(), p.UserID, deviceID); err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, map[string]any{"revoked": true, "deviceId": deviceID})
}

// decodeJSON 读取并解析请求体：限制大小、拒绝多余内容。
func decodeJSON(r *http.Request, dst any) error {
	body := http.MaxBytesReader(nil, r.Body, maxBodyBytes)
	dec := json.NewDecoder(body)
	if err := dec.Decode(dst); err != nil {
		return httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("请求体不是合法 JSON: %w", err))
	}
	if err := dec.Decode(&struct{}{}); err != io.EOF {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("请求体只能包含一个 JSON 对象"))
	}
	return nil
}

func decodeBase64(name, raw string) ([]byte, error) {
	b, err := base64.StdEncoding.DecodeString(raw)
	if err != nil {
		return nil, httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("%s 不是合法 base64", name))
	}
	return b, nil
}

// clientIP 取对端地址；网关场景由 RealIP 中间件把 X-Forwarded-For 收敛进 RemoteAddr。
func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func formatTime(t time.Time) string {
	if t.IsZero() {
		return ""
	}
	return t.UTC().Format(time.RFC3339)
}

// writeRateLimited 给 429 响应补 Retry-After 头（§7.5 要求按 Retry-After 退避）。
func writeRateLimited(w http.ResponseWriter, r *http.Request, err error) {
	var apiErr *httpkit.APIError
	if errors.As(err, &apiErr) {
		if v, ok := apiErr.Details["retryAfterSeconds"]; ok {
			if secs, ok := v.(int); ok {
				w.Header().Set("Retry-After", fmt.Sprintf("%d", secs))
			}
		}
	}
	httpkit.WriteError(w, r, err)
}
