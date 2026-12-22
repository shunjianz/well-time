// Package keys 只负责"密钥封装的存取"：服务端只中转密文，不做任何解密与派生（§4.2 api/keys）。
package keys

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"

	"github.com/go-chi/chi/v5"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"

	"github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// DeviceInfo 是设备列表项（不含任何密钥材料）。
type DeviceInfo struct {
	ID         string
	Name       string
	Platform   string
	LastSeenAt pgtype.Timestamptz
	RevokedAt  pgtype.Timestamptz
}

// Profile 是 GET /keys/me 的返回：全部是密文，没有可解材料（§7.3 #6）。
//
// 云图库的 `lk_wrapped` 也在这里返回：换机时"一把恢复码解两种信封"必须在同一次往返里拿到，
// 否则新设备要先猜库 ID 才能取库信封（库 ID 本来就该由服务端告知，§8.14 每用户唯一）。
type Profile struct {
	UserID             string
	MKEnvelopeRecovery []byte
	MKEnvelopePass     []byte
	UKPub              []byte
	UKPrivWrapped      []byte
	MKSalt             []byte
	Argon2Params       json.RawMessage
	LibraryID          string
	LKWrapped          []byte
	LKAlg              string
	LKKeyVersion       int32
	Devices            []DeviceInfo
}

// Service 读取账号的密钥封装。
type Service struct {
	q *dbgen.Queries
}

// NewService 构造。
func NewService(q *dbgen.Queries) *Service { return &Service{q: q} }

// Me 返回当前账号的封装与设备列表。
func (s *Service) Me(ctx context.Context, userID string) (Profile, error) {
	user, err := s.q.GetUser(ctx, userID)
	if errors.Is(err, pgx.ErrNoRows) {
		return Profile{}, httpkit.NewError(contract.CodeMKEnvelopeMissing, err)
	}
	if err != nil {
		return Profile{}, httpkit.NewError(contract.CodeInternal, err)
	}
	devices, err := s.q.ListDevicesByUser(ctx, userID)
	if err != nil {
		return Profile{}, httpkit.NewError(contract.CodeInternal, err)
	}
	out := Profile{
		UserID:             user.ID,
		MKEnvelopeRecovery: user.MkEnvelopeRecovery,
		MKEnvelopePass:     user.MkEnvelopePass,
		UKPub:              user.UkPub,
		UKPrivWrapped:      user.UkPrivWrapped,
		MKSalt:             user.MkSalt,
		Argon2Params:       user.Argon2Params,
		Devices:            make([]DeviceInfo, 0, len(devices)),
	}
	lib, err := s.q.GetLibraryByUser(ctx, userID)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return Profile{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if err == nil {
		out.LibraryID = lib.ID
		out.LKWrapped = lib.LkWrapped
		out.LKAlg = lib.Alg
		out.LKKeyVersion = lib.KeyVersion
	}
	for _, d := range devices {
		out.Devices = append(out.Devices, DeviceInfo{
			ID: d.ID, Name: d.Name, Platform: d.Platform,
			LastSeenAt: d.LastSeenAt, RevokedAt: d.RevokedAt,
		})
	}
	return out, nil
}

// HTTP 暴露 GET /keys/me。
type HTTP struct {
	svc   *Service
	guard func(http.Handler) http.Handler
}

// NewHTTP 构造处理器；guard 是用户态鉴权中间件。
func NewHTTP(svc *Service, guard func(http.Handler) http.Handler) *HTTP {
	return &HTTP{svc: svc, guard: guard}
}

// Routes 注册密钥相关接口。
func (h *HTTP) Routes(r chi.Router) {
	r.With(h.guard).Get("/keys/me", h.me)
}

type devicePayload struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Platform   string `json:"platform"`
	LastSeenAt string `json:"lastSeenAt,omitempty"`
	RevokedAt  string `json:"revokedAt,omitempty"`
}

type meResponse struct {
	UserID             string `json:"userId"`
	MKEnvelopeRecovery string `json:"mkEnvelopeRecovery"`
	MKEnvelopePass     string `json:"mkEnvelopePass,omitempty"`
	UKPub              string `json:"ukPub"`
	UKPrivWrapped      string `json:"ukPrivWrapped"`
	RecoveryKdf        struct {
		Salt   string          `json:"salt"`
		Params json.RawMessage `json:"params"`
	} `json:"recoveryKdf"`
	// Library 是云图库的库钥匙信封；未完成初始化的账号为 null。
	Library *libraryPayload `json:"library,omitempty"`
	Devices []devicePayload `json:"devices"`
}

type libraryPayload struct {
	LibraryID  string `json:"libraryId"`
	LKWrapped  string `json:"lkWrapped"`
	Alg        string `json:"alg"`
	KeyVersion int32  `json:"keyVersion"`
}

func (h *HTTP) me(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	profile, err := h.svc.Me(r.Context(), p.UserID)
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	resp := meResponse{
		UserID:             profile.UserID,
		MKEnvelopeRecovery: base64.StdEncoding.EncodeToString(profile.MKEnvelopeRecovery),
		MKEnvelopePass:     base64.StdEncoding.EncodeToString(profile.MKEnvelopePass),
		UKPub:              base64.StdEncoding.EncodeToString(profile.UKPub),
		UKPrivWrapped:      base64.StdEncoding.EncodeToString(profile.UKPrivWrapped),
		Devices:            make([]devicePayload, 0, len(profile.Devices)),
	}
	resp.RecoveryKdf.Salt = base64.StdEncoding.EncodeToString(profile.MKSalt)
	resp.RecoveryKdf.Params = profile.Argon2Params
	if profile.LibraryID != "" {
		resp.Library = &libraryPayload{
			LibraryID:  profile.LibraryID,
			LKWrapped:  base64.StdEncoding.EncodeToString(profile.LKWrapped),
			Alg:        profile.LKAlg,
			KeyVersion: profile.LKKeyVersion,
		}
	}
	for _, d := range profile.Devices {
		item := devicePayload{ID: d.ID, Name: d.Name, Platform: d.Platform}
		if d.LastSeenAt.Valid {
			item.LastSeenAt = d.LastSeenAt.Time.UTC().Format("2006-01-02T15:04:05Z")
		}
		if d.RevokedAt.Valid {
			item.RevokedAt = d.RevokedAt.Time.UTC().Format("2006-01-02T15:04:05Z")
		}
		resp.Devices = append(resp.Devices, item)
	}
	httpkit.WriteData(w, http.StatusOK, resp)
}
