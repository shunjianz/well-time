// Package auth 负责"你是谁"：短信登录、微信登录、令牌签发与轮换、设备注册与吊销。
//
// 与本包无关的东西（同样是红线）：
//   - 这里不产生任何解密能力：token 里没有任何密钥材料（§6.5.3、R26）；
//   - 手机号只以 phone_hash（HMAC）与 phone_enc（KMS AEAD）落库，日志只出现脱敏号码（R27）。
package auth

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

// 令牌作用域：注册票据只能完成初始化，不能访问任何数据（§7.3 #2）。
const (
	ScopeUser     = "user"
	ScopeRegister = "register"
)

// issuer 是技术标识（允许出现内部代号，R24）。
const issuer = "well-time"

// ErrInvalidToken 表示令牌不可用（签名/过期/作用域/结构）。
var ErrInvalidToken = errors.New("invalid token")

// PendingIdentity 是注册票据里携带的"已通过验证但尚未绑定账号"的身份。
// 手机号只放哈希与 KMS 密文，票据本身也不含明文（R27）。
type PendingIdentity struct {
	Kind      string // phone | wechat
	AppID     string
	OpenID    string
	UnionID   string
	PhoneHash []byte
	PhoneEnc  []byte
}

// Claims 是校验通过后的令牌内容。
type Claims struct {
	UserID   string
	DeviceID string
	Scope    string
	Identity *PendingIdentity
	Expires  time.Time
}

// tokenClaims 是线上格式（字段名取短，减少头部体积）。
type tokenClaims struct {
	jwt.RegisteredClaims
	Scope     string `json:"scp"`
	DeviceID  string `json:"dev,omitempty"`
	Kind      string `json:"ik,omitempty"`
	AppID     string `json:"app,omitempty"`
	OpenID    string `json:"oid,omitempty"`
	UnionID   string `json:"un,omitempty"`
	PhoneHash string `json:"ph,omitempty"`
	PhoneEnc  string `json:"pe,omitempty"`
}

// TokenIssuer 用 Ed25519 签发 access token（TTL 15 min）与注册票据（TTL 30 min）。
type TokenIssuer struct {
	priv      ed25519.PrivateKey
	pub       ed25519.PublicKey
	accessTTL time.Duration
	// registerTTL 是注册票据有效期：只需覆盖"生成 MK + 抄写恢复码"这段时间。
	registerTTL time.Duration
}

// NewTokenIssuer 用 32 字节种子构造签发器。
func NewTokenIssuer(seed []byte, accessTTL time.Duration) (*TokenIssuer, error) {
	if len(seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("JWT 种子长度应为 %d 字节，实际 %d", ed25519.SeedSize, len(seed))
	}
	if accessTTL <= 0 {
		return nil, errors.New("access token TTL 必须为正")
	}
	priv := ed25519.NewKeyFromSeed(seed)
	pub, ok := priv.Public().(ed25519.PublicKey)
	if !ok {
		return nil, errors.New("Ed25519 公钥类型异常")
	}
	return &TokenIssuer{priv: priv, pub: pub, accessTTL: accessTTL, registerTTL: 30 * time.Minute}, nil
}

// AccessTTL 返回 access token 有效期。
func (i *TokenIssuer) AccessTTL() time.Duration { return i.accessTTL }

// IssueAccess 签发用户态 access token。
func (i *TokenIssuer) IssueAccess(userID, deviceID string) (string, time.Time, error) {
	now := time.Now()
	exp := now.Add(i.accessTTL)
	tok, err := i.sign(tokenClaims{
		RegisteredClaims: jwt.RegisteredClaims{
			Issuer:    issuer,
			Subject:   userID,
			IssuedAt:  jwt.NewNumericDate(now),
			ExpiresAt: jwt.NewNumericDate(exp),
			ID:        randomJTI(),
		},
		Scope:    ScopeUser,
		DeviceID: deviceID,
	})
	return tok, exp, err
}

// IssueRegister 签发注册票据（只能用于 register:complete）。
func (i *TokenIssuer) IssueRegister(id PendingIdentity) (string, time.Time, error) {
	now := time.Now()
	exp := now.Add(i.registerTTL)
	tok, err := i.sign(tokenClaims{
		RegisteredClaims: jwt.RegisteredClaims{
			Issuer:    issuer,
			IssuedAt:  jwt.NewNumericDate(now),
			ExpiresAt: jwt.NewNumericDate(exp),
			ID:        randomJTI(),
		},
		Scope:     ScopeRegister,
		Kind:      id.Kind,
		AppID:     id.AppID,
		OpenID:    id.OpenID,
		UnionID:   id.UnionID,
		PhoneHash: base64.RawURLEncoding.EncodeToString(id.PhoneHash),
		PhoneEnc:  base64.RawURLEncoding.EncodeToString(id.PhoneEnc),
	})
	return tok, exp, err
}

// Verify 校验签名、签发者、有效期并还原 claims。
func (i *TokenIssuer) Verify(raw string) (Claims, error) {
	var tc tokenClaims
	parser := jwt.NewParser(
		jwt.WithValidMethods([]string{jwt.SigningMethodEdDSA.Alg()}),
		jwt.WithIssuer(issuer),
		jwt.WithExpirationRequired(),
	)
	_, err := parser.ParseWithClaims(raw, &tc, func(*jwt.Token) (any, error) { return i.pub, nil })
	if err != nil {
		return Claims{}, fmt.Errorf("%w: %w", ErrInvalidToken, err)
	}
	out := Claims{
		UserID:   tc.Subject,
		DeviceID: tc.DeviceID,
		Scope:    tc.Scope,
	}
	if tc.ExpiresAt != nil {
		out.Expires = tc.ExpiresAt.Time
	}
	if tc.Scope == ScopeRegister {
		phoneHash, err := base64.RawURLEncoding.DecodeString(tc.PhoneHash)
		if err != nil {
			return Claims{}, fmt.Errorf("%w: phone_hash 编码异常", ErrInvalidToken)
		}
		phoneEnc, err := base64.RawURLEncoding.DecodeString(tc.PhoneEnc)
		if err != nil {
			return Claims{}, fmt.Errorf("%w: phone_enc 编码异常", ErrInvalidToken)
		}
		out.Identity = &PendingIdentity{
			Kind:      tc.Kind,
			AppID:     tc.AppID,
			OpenID:    tc.OpenID,
			UnionID:   tc.UnionID,
			PhoneHash: phoneHash,
			PhoneEnc:  phoneEnc,
		}
	}
	return out, nil
}

func (i *TokenIssuer) sign(c tokenClaims) (string, error) {
	tok := jwt.NewWithClaims(jwt.SigningMethodEdDSA, c)
	signed, err := tok.SignedString(i.priv)
	if err != nil {
		return "", fmt.Errorf("签发令牌: %w", err)
	}
	return signed, nil
}

// randomJTI 生成令牌唯一标识（不是安全边界，只用于排障与后续重放检测）。
func randomJTI() string {
	buf := make([]byte, 16)
	if _, err := rand.Read(buf); err != nil {
		return ""
	}
	return base64.RawURLEncoding.EncodeToString(buf)
}
