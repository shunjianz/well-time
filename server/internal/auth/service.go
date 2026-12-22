package auth

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
	"github.com/well-time/well-time/server/internal/platform/kms"
	"github.com/well-time/well-time/server/internal/platform/ratelimit"
)

// 短信与设备相关的守卫阈值（§6.5.5、§6.5.3）。
const (
	smsCodeTTL          = 5 * time.Minute
	smsMaxAttempts      = 5
	smsCooldown         = 60 * time.Second
	smsPerPhonePerDay   = 10
	smsPerIPPerHour     = 20
	smsPerIPPerDay      = 100
	maxActiveDevices    = 10
	maxDeviceNameLength = 64
	maxEnvelopeBytes    = 512
	minEnvelopeBytes    = 48 // 32B 密钥 + 16B 认证标签（xchacha20p1305-1）
)

// Deps 是 Service 的依赖集合。
type Deps struct {
	Pool        *pgxpool.Pool
	Queries     *dbgen.Queries
	Limiter     ratelimit.Limiter
	Tokens      *TokenIssuer
	Sender      SMSSender
	Wechat      WechatProvider
	PhoneCipher kms.AEAD
	PhoneKey    []byte // k_phone
	IPPepper    []byte
	RefreshTTL  time.Duration
	// DevSMSFixedCode 非空时（仅 dev）用固定验证码，省掉真实短信成本。
	DevSMSFixedCode string
	// Now 可注入，便于测试时间相关逻辑。
	Now func() time.Time
}

// Service 实现短信/微信登录、令牌轮换、设备绑定与注册初始化。
type Service struct {
	pool        *pgxpool.Pool
	q           *dbgen.Queries
	limiter     ratelimit.Limiter
	tokens      *TokenIssuer
	sender      SMSSender
	wechat      WechatProvider
	phoneCipher kms.AEAD
	kPhone      []byte
	smsPepper   []byte
	ipPepper    []byte
	refreshTTL  time.Duration
	devCode     string
	now         func() time.Time
}

// NewService 装配服务并校验必需依赖。
func NewService(d Deps) (*Service, error) {
	switch {
	case d.Pool == nil || d.Queries == nil:
		return nil, errors.New("auth: 缺少数据库依赖")
	case d.Tokens == nil:
		return nil, errors.New("auth: 缺少令牌签发器")
	case d.Limiter == nil:
		return nil, errors.New("auth: 缺少限流器")
	case d.Sender == nil:
		return nil, errors.New("auth: 缺少短信通道")
	case d.PhoneCipher == nil:
		return nil, errors.New("auth: 缺少 phone_enc 封装器")
	case len(d.PhoneKey) != 32:
		return nil, errors.New("auth: k_phone 必须为 32 字节")
	case len(d.IPPepper) != 32:
		return nil, errors.New("auth: IP pepper 必须为 32 字节")
	case d.RefreshTTL <= 0:
		return nil, errors.New("auth: 刷新令牌 TTL 必须为正")
	}
	now := d.Now
	if now == nil {
		now = time.Now
	}
	return &Service{
		pool:        d.Pool,
		q:           d.Queries,
		limiter:     d.Limiter,
		tokens:      d.Tokens,
		sender:      d.Sender,
		wechat:      d.Wechat,
		phoneCipher: d.PhoneCipher,
		kPhone:      d.PhoneKey,
		smsPepper:   SMSPepper(d.PhoneKey),
		ipPepper:    d.IPPepper,
		refreshTTL:  d.RefreshTTL,
		devCode:     d.DevSMSFixedCode,
		now:         now,
	}, nil
}

// DeviceInput 是客户端自报的设备信息（ID 由客户端生成，§7.1）。
type DeviceInput struct {
	ID       string
	Name     string
	Platform string
}

// TokenPair 是一次登录产出。
type TokenPair struct {
	AccessToken      string
	AccessExpiresAt  time.Time
	RefreshToken     string
	RefreshExpiresAt time.Time
}

// LoginResult 是登录结果：已注册返回令牌，未注册返回只能完成初始化的注册票据。
type LoginResult struct {
	Registered        bool
	Tokens            *TokenPair
	RegisterToken     string
	RegisterExpiresAt time.Time
	MaskedPhone       string
}

// SendSMSResult 是验证码发送结果。
type SendSMSResult struct {
	MaskedPhone string
	ExpiresIn   int
}

// SendSMS 生成并下发验证码。
//
// 不泄露"该号码是否已注册"：无论新老号码，响应与耗时口径一致（§7.3 #1）。
func (s *Service) SendSMS(ctx context.Context, ip, rawPhone string) (SendSMSResult, error) {
	phone, ok := NormalizePhone(rawPhone)
	if !ok {
		return SendSMSResult{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("手机号格式不正确"))
	}
	phoneHash := PhoneHash(s.kPhone, phone)
	ipHash := IPHash(s.ipPepper, ip)
	now := s.now()

	// 单号冷却 60s
	last, err := s.q.LastSMSCodeCreatedAt(ctx, phoneHash)
	if err != nil {
		return SendSMSResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if last.Valid && now.Sub(last.Time) < smsCooldown {
		retry := smsCooldown - now.Sub(last.Time)
		return SendSMSResult{}, rateLimited(retry)
	}

	// 号码日上限
	sentByPhone, err := s.q.CountSMSCodesSince(ctx, dbgen.CountSMSCodesSinceParams{
		Since:     pgtype.Timestamptz{Time: now.Add(-24 * time.Hour), Valid: true},
		PhoneHash: phoneHash,
	})
	if err != nil {
		return SendSMSResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if sentByPhone >= smsPerPhonePerDay {
		return SendSMSResult{}, rateLimited(24 * time.Hour)
	}

	// IP 小时/日上限
	sentByIPHour, err := s.q.CountSMSCodesSince(ctx, dbgen.CountSMSCodesSinceParams{
		Since:  pgtype.Timestamptz{Time: now.Add(-time.Hour), Valid: true},
		IpHash: ipHash,
	})
	if err != nil {
		return SendSMSResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if sentByIPHour >= smsPerIPPerHour {
		return SendSMSResult{}, rateLimited(time.Hour)
	}
	sentByIPDay, err := s.q.CountSMSCodesSince(ctx, dbgen.CountSMSCodesSinceParams{
		Since:  pgtype.Timestamptz{Time: now.Add(-24 * time.Hour), Valid: true},
		IpHash: ipHash,
	})
	if err != nil {
		return SendSMSResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if sentByIPDay >= smsPerIPPerDay {
		return SendSMSResult{}, rateLimited(24 * time.Hour)
	}

	code, err := s.newCode()
	if err != nil {
		return SendSMSResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if _, err := s.q.CreateSMSCode(ctx, dbgen.CreateSMSCodeParams{
		PhoneHash: phoneHash,
		CodeHash:  CodeHash(s.smsPepper, code),
		Purpose:   "login",
		IpHash:    ipHash,
		ExpiresAt: pgtype.Timestamptz{Time: now.Add(smsCodeTTL), Valid: true},
	}); err != nil {
		return SendSMSResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if err := s.sender.Send(ctx, phone, code); err != nil {
		return SendSMSResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return SendSMSResult{MaskedPhone: MaskPhone(phone), ExpiresIn: int(smsCodeTTL.Seconds())}, nil
}

// VerifySMS 校验验证码：已注册直接登录，未注册返回注册票据。
func (s *Service) VerifySMS(ctx context.Context, ip, rawPhone, code string, dev DeviceInput) (LoginResult, error) {
	phone, ok := NormalizePhone(rawPhone)
	if !ok {
		return LoginResult{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("手机号格式不正确"))
	}
	phoneHash := PhoneHash(s.kPhone, phone)

	row, err := s.q.LatestSMSCode(ctx, dbgen.LatestSMSCodeParams{PhoneHash: phoneHash, Purpose: "login"})
	if errors.Is(err, pgx.ErrNoRows) {
		return LoginResult{}, httpkit.NewError(contract.CodeSMSCodeExpired, nil)
	}
	if err != nil {
		return LoginResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if row.Attempts >= smsMaxAttempts {
		// 超限即作废，要求重新发送（§6.5.5）
		_, _ = s.q.ConsumeSMSCode(ctx, row.ID)
		return LoginResult{}, httpkit.NewError(contract.CodeSMSCodeInvalid, errors.New("尝试次数超限"))
	}
	if !EqualHash(row.CodeHash, CodeHash(s.smsPepper, code)) {
		_ = s.q.IncrementSMSCodeAttempts(ctx, row.ID)
		return LoginResult{}, httpkit.NewError(contract.CodeSMSCodeInvalid, nil)
	}
	if consumed, err := s.q.ConsumeSMSCode(ctx, row.ID); err != nil {
		return LoginResult{}, httpkit.NewError(contract.CodeInternal, err)
	} else if consumed == 0 {
		// 并发重放：另一个请求已消费
		return LoginResult{}, httpkit.NewError(contract.CodeSMSCodeInvalid, errors.New("验证码已使用"))
	}

	identity, err := s.q.GetIdentityByPhone(ctx, phoneHash)
	switch {
	case err == nil:
		tokens, err := s.login(ctx, identity.UserID, "phone", dev)
		if err != nil {
			return LoginResult{}, err
		}
		return LoginResult{Registered: true, Tokens: tokens, MaskedPhone: MaskPhone(phone)}, nil
	case errors.Is(err, pgx.ErrNoRows):
		// 未注册：返回注册票据，票据里只放哈希与 KMS 密文
		phoneEnc, err := s.phoneCipher.Seal([]byte(phone), kms.PhoneAAD)
		if err != nil {
			return LoginResult{}, httpkit.NewError(contract.CodeInternal, err)
		}
		token, exp, err := s.tokens.IssueRegister(PendingIdentity{Kind: "phone", PhoneHash: phoneHash, PhoneEnc: phoneEnc})
		if err != nil {
			return LoginResult{}, httpkit.NewError(contract.CodeInternal, err)
		}
		return LoginResult{RegisterToken: token, RegisterExpiresAt: exp, MaskedPhone: MaskPhone(phone)}, nil
	default:
		return LoginResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
}

// WechatLogin 用微信授权码登录；未注册同样返回注册票据。
func (s *Service) WechatLogin(ctx context.Context, code string, dev DeviceInput) (LoginResult, error) {
	if s.wechat == nil {
		return LoginResult{}, httpkit.NewError(contract.CodePreconditionFailed, ErrWechatNotConfigured)
	}
	identity, err := s.wechat.Exchange(ctx, code)
	if errors.Is(err, ErrWechatNotConfigured) {
		return LoginResult{}, httpkit.NewError(contract.CodePreconditionFailed, err)
	}
	if err != nil {
		return LoginResult{}, httpkit.NewError(contract.CodeWechatCodeInvalid, err)
	}

	row, err := s.q.GetIdentityByWechat(ctx, dbgen.GetIdentityByWechatParams{
		AppID:  pgtype.Text{String: identity.AppID, Valid: true},
		OpenID: pgtype.Text{String: identity.OpenID, Valid: true},
	})
	switch {
	case err == nil:
		tokens, err := s.login(ctx, row.UserID, "wechat", dev)
		if err != nil {
			return LoginResult{}, err
		}
		return LoginResult{Registered: true, Tokens: tokens}, nil
	case errors.Is(err, pgx.ErrNoRows):
		token, exp, err := s.tokens.IssueRegister(PendingIdentity{
			Kind:    "wechat",
			AppID:   identity.AppID,
			OpenID:  identity.OpenID,
			UnionID: identity.UnionID,
		})
		if err != nil {
			return LoginResult{}, httpkit.NewError(contract.CodeInternal, err)
		}
		return LoginResult{RegisterToken: token, RegisterExpiresAt: exp}, nil
	default:
		return LoginResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
}

// Refresh 轮换刷新令牌：旧令牌立即失效（§6.5.3）。
func (s *Service) Refresh(ctx context.Context, refreshToken string) (*TokenPair, error) {
	if refreshToken == "" {
		return nil, httpkit.NewError(contract.CodeAuthInvalid, nil)
	}
	dev, err := s.q.GetDeviceByRefreshHash(ctx, HashRefreshToken(refreshToken))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, httpkit.NewError(contract.CodeAuthInvalid, errors.New("刷新令牌无效"))
	}
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	if dev.RevokedAt.Valid {
		return nil, httpkit.NewError(contract.CodeDeviceRevoked, nil)
	}
	user, err := s.q.GetUser(ctx, dev.UserID)
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	if user.State != "active" {
		return nil, httpkit.NewError(contract.CodeAuthInvalid, errors.New("账号状态不允许登录"))
	}

	newRefresh, err := GenerateRefreshToken()
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	rows, err := s.q.UpdateDeviceRefreshHash(ctx, dbgen.UpdateDeviceRefreshHashParams{
		ID:               dev.ID,
		RefreshTokenHash: HashRefreshToken(newRefresh),
	})
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	if rows == 0 {
		return nil, httpkit.NewError(contract.CodeDeviceRevoked, nil)
	}
	return s.tokenPair(dev.UserID, dev.ID, newRefresh)
}

// RevokeDevice 吊销某台设备：该设备的所有令牌立即失效。
func (s *Service) RevokeDevice(ctx context.Context, userID, deviceID string) error {
	if !contract.ValidID(deviceID) {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("设备 ID 非法"))
	}
	rows, err := s.q.RevokeDevice(ctx, dbgen.RevokeDeviceParams{ID: deviceID, UserID: userID})
	if err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	if rows == 0 {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("设备不存在或已吊销"))
	}
	return nil
}

// Authenticate 校验 access token 并确认设备仍有效（吊销即时生效）。
func (s *Service) Authenticate(ctx context.Context, rawToken string) (Principal, error) {
	claims, err := s.tokens.Verify(rawToken)
	if err != nil {
		return Principal{}, httpkit.NewError(contract.CodeAuthInvalid, err)
	}
	if claims.Scope != ScopeUser || claims.UserID == "" || claims.DeviceID == "" {
		return Principal{}, httpkit.NewError(contract.CodeAuthInvalid, errors.New("令牌作用域不符"))
	}
	dev, err := s.q.GetDeviceForUser(ctx, dbgen.GetDeviceForUserParams{ID: claims.DeviceID, UserID: claims.UserID})
	if errors.Is(err, pgx.ErrNoRows) {
		return Principal{}, httpkit.NewError(contract.CodeAuthInvalid, errors.New("设备未注册"))
	}
	if err != nil {
		return Principal{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if dev.RevokedAt.Valid {
		return Principal{}, httpkit.NewError(contract.CodeDeviceRevoked, nil)
	}
	users, err := s.q.GetUser(ctx, claims.UserID)
	if err != nil {
		return Principal{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if users.State != "active" {
		return Principal{}, httpkit.NewError(contract.CodeAuthInvalid, errors.New("账号状态不允许访问"))
	}
	return Principal{UserID: claims.UserID, DeviceID: claims.DeviceID}, nil
}

// VerifyRegisterToken 校验注册票据并返回其中的身份。
func (s *Service) VerifyRegisterToken(token string) (PendingIdentity, error) {
	claims, err := s.tokens.Verify(token)
	if err != nil {
		return PendingIdentity{}, httpkit.NewError(contract.CodeRegisterTokenInvalid, err)
	}
	if claims.Scope != ScopeRegister || claims.Identity == nil {
		return PendingIdentity{}, httpkit.NewError(contract.CodeRegisterTokenInvalid, errors.New("票据作用域不符"))
	}
	return *claims.Identity, nil
}

// login 完成"绑定设备 + 签发令牌"。
func (s *Service) login(ctx context.Context, userID, kind string, dev DeviceInput) (*TokenPair, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	defer func() { _ = tx.Rollback(ctx) }()
	qtx := s.q.WithTx(tx)

	refresh, err := s.bindDevice(ctx, qtx, userID, dev)
	if err != nil {
		return nil, err
	}
	if err := qtx.TouchIdentity(ctx, dbgen.TouchIdentityParams{UserID: userID, Kind: kind}); err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	if err := tx.Commit(ctx); err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	return s.tokenPair(userID, dev.ID, refresh)
}

// bindDevice 注册或复用设备，返回新的刷新令牌。
func (s *Service) bindDevice(ctx context.Context, q *dbgen.Queries, userID string, dev DeviceInput) (string, error) {
	if err := validateDevice(dev); err != nil {
		return "", err
	}
	refresh, err := GenerateRefreshToken()
	if err != nil {
		return "", httpkit.NewError(contract.CodeInternal, err)
	}
	hash := HashRefreshToken(refresh)

	existing, err := q.GetDevice(ctx, dev.ID)
	switch {
	case err == nil:
		if existing.UserID != userID {
			// 设备 ID 属于别人：客户端应当换一个随机 ID
			return "", httpkit.NewError(contract.CodePreconditionFailed, errors.New("设备 ID 已被占用"))
		}
		if existing.RevokedAt.Valid {
			return "", httpkit.NewError(contract.CodeDeviceRevoked, errors.New("设备已吊销，请用新设备重新登录"))
		}
		rows, err := q.UpdateDeviceRefreshHash(ctx, dbgen.UpdateDeviceRefreshHashParams{ID: dev.ID, RefreshTokenHash: hash})
		if err != nil {
			return "", httpkit.NewError(contract.CodeInternal, err)
		}
		if rows == 0 {
			return "", httpkit.NewError(contract.CodeDeviceRevoked, nil)
		}
		return refresh, nil
	case errors.Is(err, pgx.ErrNoRows):
		active, err := q.CountActiveDevices(ctx, userID)
		if err != nil {
			return "", httpkit.NewError(contract.CodeInternal, err)
		}
		if active >= maxActiveDevices {
			return "", httpkit.NewError(contract.CodePreconditionFailed, errors.New("设备数量已达上限，请先在设备管理中吊销一台"))
		}
		if _, err := q.CreateDevice(ctx, dbgen.CreateDeviceParams{
			ID:               dev.ID,
			UserID:           userID,
			Name:             dev.Name,
			Platform:         dev.Platform,
			RefreshTokenHash: hash,
		}); err != nil {
			return "", httpkit.NewError(contract.CodeInternal, err)
		}
		return refresh, nil
	default:
		return "", httpkit.NewError(contract.CodeInternal, err)
	}
}

func validateDevice(dev DeviceInput) error {
	if !contract.ValidID(dev.ID) {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("设备 ID 必须是 16 字符资源 ID"))
	}
	name := strings.TrimSpace(dev.Name)
	if name == "" || utf8.RuneCountInString(name) > maxDeviceNameLength {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("设备名称长度不合法"))
	}
	if dev.Platform != "ios" && dev.Platform != "android" {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("设备平台必须是 ios 或 android"))
	}
	return nil
}

func (s *Service) tokenPair(userID, deviceID, refresh string) (*TokenPair, error) {
	access, exp, err := s.tokens.IssueAccess(userID, deviceID)
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	return &TokenPair{
		AccessToken:      access,
		AccessExpiresAt:  exp,
		RefreshToken:     refresh,
		RefreshExpiresAt: s.now().Add(s.refreshTTL),
	}, nil
}

func (s *Service) newCode() (string, error) {
	if s.devCode != "" {
		return s.devCode, nil
	}
	return GenerateSMSCode()
}

// rateLimited 生成带 Retry-After 秒数的限流错误。
func rateLimited(retry time.Duration) error {
	secs := int(retry.Seconds())
	if secs < 1 {
		secs = 1
	}
	return httpkit.NewError(contract.CodeSMSRateLimited, nil).WithDetails(map[string]any{"retryAfterSeconds": secs})
}

// RegisterInput 是 register:complete 的入参（字段名与 §7.3 #5 一致）。
type RegisterInput struct {
	UserID         string
	MKSalt         []byte
	Argon2Params   json.RawMessage
	MKEnvelopeReco []byte
	MKEnvelopePass []byte
	UKPub          []byte
	UKPrivWrapped  []byte
	LibraryID      string
	LKWrapped      []byte
	LibraryAlg     string
	KeyVersion     int
	Device         DeviceInput
}

// Register 完成首次初始化：建账号、写身份、建云图库、注册设备。
//
// 服务端只校验结构与长度，无法也不应该校验任何密钥内容（§7.3 #5）。
func (s *Service) Register(ctx context.Context, registerToken string, in RegisterInput) (*TokenPair, error) {
	identity, err := s.VerifyRegisterToken(registerToken)
	if err != nil {
		return nil, err
	}
	if err := validateRegisterInput(in); err != nil {
		return nil, err
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	defer func() { _ = tx.Rollback(ctx) }()
	qtx := s.q.WithTx(tx)

	if _, err := qtx.GetUser(ctx, in.UserID); err == nil {
		return nil, httpkit.NewError(contract.CodePreconditionFailed, errors.New("该账号已完成初始化"))
	} else if !errors.Is(err, pgx.ErrNoRows) {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}

	quotaBytes := int64(5368709120) // 5 GiB 免费额度（§8.10）
	if _, err := qtx.CreateUser(ctx, dbgen.CreateUserParams{
		ID:                 in.UserID,
		MkSalt:             in.MKSalt,
		Argon2Params:       in.Argon2Params,
		MkEnvelopeRecovery: in.MKEnvelopeReco,
		MkEnvelopePass:     in.MKEnvelopePass,
		UkPub:              in.UKPub,
		UkPrivWrapped:      in.UKPrivWrapped,
		QuotaBytes:         quotaBytes,
		QuotaPlan:          "free",
	}); err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}

	// 身份落库：手机号只写 phone_hash 与 phone_enc（R27）
	switch identity.Kind {
	case "phone":
		err = qtx.CreatePhoneIdentity(ctx, dbgen.CreatePhoneIdentityParams{
			UserID:    in.UserID,
			PhoneHash: identity.PhoneHash,
			PhoneEnc:  identity.PhoneEnc,
		})
	case "wechat":
		err = qtx.CreateWechatIdentity(ctx, dbgen.CreateWechatIdentityParams{
			UserID:  in.UserID,
			AppID:   pgtype.Text{String: identity.AppID, Valid: identity.AppID != ""},
			OpenID:  pgtype.Text{String: identity.OpenID, Valid: identity.OpenID != ""},
			UnionID: pgtype.Text{String: identity.UnionID, Valid: identity.UnionID != ""},
		})
	default:
		return nil, httpkit.NewError(contract.CodeRegisterTokenInvalid, errors.New("票据身份类型非法"))
	}
	if err != nil {
		if isUniqueViolation(err) {
			return nil, httpkit.NewError(contract.CodeIdentityAlreadyBound, err)
		}
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}

	if _, err := qtx.CreateLibrary(ctx, dbgen.CreateLibraryParams{
		ID:         in.LibraryID,
		UserID:     in.UserID,
		LkWrapped:  in.LKWrapped,
		Alg:        in.LibraryAlg,
		KeyVersion: int32(in.KeyVersion),
		Seq:        1,
	}); err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}

	refresh, err := s.bindDevice(ctx, qtx, in.UserID, in.Device)
	if err != nil {
		return nil, err
	}
	if err := tx.Commit(ctx); err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	return s.tokenPair(in.UserID, in.Device.ID, refresh)
}

// validateRegisterInput 只做结构与长度校验（不校验密钥内容）。
func validateRegisterInput(in RegisterInput) error {
	if !contract.ValidID(in.UserID) {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("userId 必须是 16 字符资源 ID"))
	}
	if !contract.ValidID(in.LibraryID) {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("libraryId 必须是 16 字符资源 ID"))
	}
	if len(in.MKSalt) != 32 {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("mkSalt 必须是 32 字节"))
	}
	if len(in.UKPub) != 32 {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("ukPub 必须是 32 字节（X25519 公钥）"))
	}
	for name, blob := range map[string][]byte{
		"mkEnvelopeRecovery": in.MKEnvelopeReco,
		"ukPrivWrapped":      in.UKPrivWrapped,
		"lkWrapped":          in.LKWrapped,
	} {
		if len(blob) < minEnvelopeBytes || len(blob) > maxEnvelopeBytes {
			return httpkit.NewError(contract.CodePreconditionFailed,
				fmt.Errorf("%s 长度不合法（应为 %d~%d 字节）", name, minEnvelopeBytes, maxEnvelopeBytes))
		}
	}
	if len(in.MKEnvelopePass) > 0 && (len(in.MKEnvelopePass) < minEnvelopeBytes || len(in.MKEnvelopePass) > maxEnvelopeBytes) {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("mkEnvelopePass 长度不合法"))
	}
	if !validArgon2Params(in.Argon2Params) {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("argon2Params 必须形如 {alg:'argon2id',m,t,p}"))
	}
	if in.LibraryAlg != "" && in.LibraryAlg != contract.AlgXChaCha20Poly1305 {
		return httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("不支持的算法套件: %s", in.LibraryAlg))
	}
	if in.KeyVersion != 1 {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("MVP 的 keyVersion 恒为 1"))
	}
	return validateDevice(in.Device)
}

// validArgon2Params 校验 KDF 参数结构（参数随信封存，换参数不改变旧信封可解性，P1-3）。
func validArgon2Params(raw json.RawMessage) bool {
	var p struct {
		Alg string `json:"alg"`
		M   int    `json:"m"`
		T   int    `json:"t"`
		P   int    `json:"p"`
	}
	if err := json.Unmarshal(raw, &p); err != nil {
		return false
	}
	return p.Alg == "argon2id" && p.M >= 65536 && p.T >= 3 && p.P >= 1
}

// isUniqueViolation 判断是否为唯一约束冲突（23505）。
func isUniqueViolation(err error) bool {
	var pgErr *pgconn.PgError
	return errors.As(err, &pgErr) && pgErr.Code == "23505"
}
