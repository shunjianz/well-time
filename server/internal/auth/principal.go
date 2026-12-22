package auth

import (
	"context"
	"net/http"
	"strings"

	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// Principal 是已认证调用者的最小身份：只有账号与设备，没有任何密钥材料。
type Principal struct {
	UserID   string
	DeviceID string
}

type principalKey struct{}

// WithPrincipal 把调用者放进 context。
func WithPrincipal(ctx context.Context, p Principal) context.Context {
	return context.WithValue(ctx, principalKey{}, p)
}

// PrincipalFrom 取出调用者。
func PrincipalFrom(ctx context.Context) (Principal, bool) {
	p, ok := ctx.Value(principalKey{}).(Principal)
	return p, ok
}

// RequireUser 是鉴权中间件：Bearer access token + 设备有效性校验。
func (s *Service) RequireUser(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw := bearerToken(r)
		if raw == "" {
			httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
			return
		}
		p, err := s.Authenticate(r.Context(), raw)
		if err != nil {
			httpkit.WriteError(w, r, err)
			return
		}
		next.ServeHTTP(w, r.WithContext(WithPrincipal(r.Context(), p)))
	})
}

// bearerToken 从 Authorization 头取 Bearer 令牌。
func bearerToken(r *http.Request) string {
	h := r.Header.Get("Authorization")
	const prefix = "Bearer "
	if len(h) <= len(prefix) || !strings.EqualFold(h[:len(prefix)], prefix) {
		return ""
	}
	return strings.TrimSpace(h[len(prefix):])
}
