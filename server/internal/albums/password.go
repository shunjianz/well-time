// 相册访问口令与授权令牌（§8.16.2 P1-15）。
//
// 分工：
//   - 口令只用于派生 `KEK_pw`（Argon2id，参数随口令存），`KEK_pw` 再包裹每个 epoch 的 `AK`；
//   - 服务端只存**密文信封**、KDF 参数与 `sha256(verifier)`，不存口令、也不存派生密钥；
//   - 校验通过后发一次性 `grantToken`（TTL 30 分钟，绑定 `userId + albumId`），
//     条目与签名 URL 接口都要带 `X-Album-Grant`，缺失或过期即 `ALBUM_PASSWORD_REQUIRED`。
//
// 所有者例外：修改/关闭口令由所有者自己做，且不要求旧口令（否则忘口令就等于相册报废）；
// 但**读取**一视同仁——所有者自己也要 `grantToken`。
package albums

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// 口令相关常量。
const (
	// GrantTTL 是 grantToken 的有效期（§8.16.2 P1-15：30 分钟）。
	GrantTTL = 30 * time.Minute
	// PasswordAlgArgon2id 是唯一支持的 KDF 标识。
	PasswordAlgArgon2id = "argon2id13-1"
	// 口令信封算法。
	passwordAlgXChaCha = "xchacha20p1305-1"
	// MaxWrappedAkBytes 是口令信封密文上限。
	MaxWrappedAkBytes = 512
	// Argon2 参数允许区间：口径是"低端机不得 OOM"（P1-5），所以上限压到 64 MiB。
	minKdfMemKB = 8 * 1024
	maxKdfMemKB = 64 * 1024
	minKdfOps   = 1
	maxKdfOps   = 10
	maxKdfPar   = 4
	// 限流口径：5 次/5 分钟，且 1 小时内最多 20 次（连续错口令递增冷却）。
	unlockBurstLimit  = 5
	unlockBurstWindow = 5 * time.Minute
	unlockHourLimit   = 20
	unlockHourWindow  = time.Hour
)

// PasswordEnvelope 是某个 epoch 的口令信封（`AK` 用 `KEK_pw` 包裹）。
type PasswordEnvelope struct {
	Epoch     int32  `json:"epoch"`
	WrappedAk string `json:"wrappedAk"`
	Alg       string `json:"alg"`
}

// PasswordInfo 是口令元信息：客户端据此派生 `KEK_pw` 并解信封。
type PasswordInfo struct {
	Enabled   bool               `json:"enabled"`
	KdfAlg    string             `json:"kdfAlg,omitempty"`
	KdfSalt   string             `json:"kdfSalt,omitempty"`
	KdfMem    int32              `json:"kdfMem,omitempty"`
	KdfOps    int32              `json:"kdfOps,omitempty"`
	KdfPar    int32              `json:"kdfPar,omitempty"`
	Alg       string             `json:"alg,omitempty"`
	KeyEpoch  int32              `json:"keyEpoch"`
	Envelopes []PasswordEnvelope `json:"envelopes"`
}

// SetPasswordInput 是设置 / 修改口令入参（全部是密文或派生参数，没有口令本身）。
type SetPasswordInput struct {
	KdfAlg    string `json:"kdfAlg"`
	KdfSalt   string `json:"kdfSalt"`
	KdfMem    int32  `json:"kdfMem"`
	KdfOps    int32  `json:"kdfOps"`
	KdfPar    int32  `json:"kdfPar"`
	Verifier  string `json:"verifier"`
	WrappedAk string `json:"wrappedAk"`
	Alg       string `json:"alg"`
	Epoch     int32  `json:"epoch"`
}

// UnlockInput 是口令解锁入参：只发 verifier，口令从不出设备。
type UnlockInput struct {
	Verifier string `json:"verifier"`
}

// AlbumGrant 是解锁成功后下发的一次性令牌。
type AlbumGrant struct {
	GrantToken string `json:"grantToken"`
	ExpiresAt  string `json:"expiresAt"`
	// TTLSeconds 让客户端不必解析时间。
	TTLSeconds int64 `json:"ttlSeconds"`
}

// ---- 授权令牌的传递 ----

type albumGrantKey struct{}

// WithAlbumGrant 把请求头里的 `X-Album-Grant` 放进 ctx（服务层从这里取）。
func WithAlbumGrant(ctx context.Context, token string) context.Context {
	if token == "" {
		return ctx
	}
	return context.WithValue(ctx, albumGrantKey{}, token)
}

// grantFrom 取当前请求的令牌（没有就是空串）。
func grantFrom(ctx context.Context) string {
	if v, ok := ctx.Value(albumGrantKey{}).(string); ok {
		return v
	}
	return ""
}

// PasswordInfo 拉口令元信息：在册成员都能看（否则连"该输什么"都不知道）。
func (s *Service) PasswordInfo(ctx context.Context, userID, albumID string) (PasswordInfo, error) {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return PasswordInfo{}, err
	}
	return s.passwordInfo(ctx, album)
}

func (s *Service) passwordInfo(ctx context.Context, album Album) (PasswordInfo, error) {
	info := PasswordInfo{KeyEpoch: album.KeyEpoch, Envelopes: []PasswordEnvelope{}}
	row, err := s.q.GetAlbumPassword(ctx, album.AlbumID)
	if errors.Is(err, pgx.ErrNoRows) {
		return info, nil
	}
	if err != nil {
		return PasswordInfo{}, httpkit.NewError(contract.CodeInternal, err)
	}
	envelopes, err := s.q.ListAlbumPasswordEnvelopes(ctx, album.AlbumID)
	if err != nil {
		return PasswordInfo{}, httpkit.NewError(contract.CodeInternal, err)
	}
	info.Enabled = true
	info.KdfAlg = row.KdfAlg
	info.KdfSalt = encodeB64(row.KdfSalt)
	info.KdfMem = row.KdfMem
	info.KdfOps = row.KdfOps
	info.KdfPar = row.KdfPar
	if len(envelopes) > 0 {
		info.Alg = envelopes[0].Alg
	}
	for _, e := range envelopes {
		info.Envelopes = append(info.Envelopes, PasswordEnvelope{
			Epoch: e.Epoch, WrappedAk: encodeB64(e.WrappedAk), Alg: e.Alg,
		})
	}
	return info, nil
}

// SetPassword 设置 / 修改口令（仅所有者）。
func (s *Service) SetPassword(ctx context.Context, userID, albumID string, in SetPasswordInput) (PasswordInfo, error) {
	album, err := s.owned(ctx, userID, albumID)
	if err != nil {
		return PasswordInfo{}, err
	}
	if err := validatePasswordInput(in, album.KeyEpoch); err != nil {
		return PasswordInfo{}, err
	}
	salt, _ := base64.StdEncoding.DecodeString(in.KdfSalt)
	verifier, _ := base64.StdEncoding.DecodeString(in.Verifier)
	wrapped, _ := base64.StdEncoding.DecodeString(in.WrappedAk)
	sum := sha256.Sum256(verifier)

	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return PasswordInfo{}, err
	}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		if err := q.UpsertAlbumPassword(ctx, dbgen.UpsertAlbumPasswordParams{
			AlbumID: albumID, KdfAlg: in.KdfAlg, KdfSalt: salt,
			KdfMem: in.KdfMem, KdfOps: in.KdfOps, KdfPar: in.KdfPar,
			VerifierHash: sum[:], CreatedBy: userID,
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if err := q.UpsertAlbumPasswordEnvelope(ctx, dbgen.UpsertAlbumPasswordEnvelopeParams{
			AlbumID: albumID, Epoch: album.KeyEpoch, WrappedAk: wrapped,
			Alg: in.Alg, CreatedBy: userID,
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if _, err := q.SetAlbumAccessMode(ctx, dbgen.SetAlbumAccessModeParams{
			ID: albumID, AccessMode: "members_and_password",
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		// 换口令即作废旧令牌：旧口令的会话不能继续用。
		if _, err := q.RevokeAllAlbumGrants(ctx, albumID); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if err := s.audit(ctx, q, userID, "album.password.set", map[string]any{
			"albumId": albumID, "kdfAlg": in.KdfAlg, "kdfMem": in.KdfMem, "kdfOps": in.KdfOps,
		}); err != nil {
			return err
		}
		return s.emit(ctx, q, lib.ID, albumID, "upsert", map[string]any{
			"state": "active", "accessMode": "members_and_password",
		})
	})
	if err != nil {
		return PasswordInfo{}, err
	}
	updated, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return PasswordInfo{}, err
	}
	return s.passwordInfo(ctx, updated)
}

// DisablePassword 关闭口令：删信封与校验哈希、清 access_mode、作废全部令牌。
func (s *Service) DisablePassword(ctx context.Context, userID, albumID string) error {
	album, err := s.owned(ctx, userID, albumID)
	if err != nil {
		return err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return err
	}
	return pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		if _, err := q.DeleteAlbumPassword(ctx, album.AlbumID); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if _, err := q.DeleteAlbumPasswordEnvelopes(ctx, album.AlbumID); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if _, err := q.RevokeAllAlbumGrants(ctx, album.AlbumID); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if _, err := q.SetAlbumAccessMode(ctx, dbgen.SetAlbumAccessModeParams{
			ID: album.AlbumID, AccessMode: "members",
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if err := s.audit(ctx, q, userID, "album.password.disable", map[string]any{
			"albumId": album.AlbumID,
		}); err != nil {
			return err
		}
		return s.emit(ctx, q, lib.ID, album.AlbumID, "upsert", map[string]any{
			"state": "active", "accessMode": "members",
		})
	})
}

// UnlockWithPassword 校验口令并下发一次性令牌（限流 + 审计）。
func (s *Service) UnlockWithPassword(ctx context.Context, userID, albumID string, in UnlockInput) (AlbumGrant, error) {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return AlbumGrant{}, err
	}
	row, err := s.q.GetAlbumPassword(ctx, album.AlbumID)
	if errors.Is(err, pgx.ErrNoRows) {
		return AlbumGrant{}, httpkit.NewError(contract.CodePreconditionFailed,
			errors.New("这个相册没有设置访问口令"))
	}
	if err != nil {
		return AlbumGrant{}, httpkit.NewError(contract.CodeInternal, err)
	}
	verifier, err := decodeB64Field("verifier", in.Verifier, 64)
	if err != nil {
		return AlbumGrant{}, err
	}

	// 两档限流：短窗口挡连续尝试，长窗口挡慢慢试。
	burstKey := "album-unlock:" + userID + ":" + albumID
	if decision, err := s.limiter.Allow(ctx, burstKey, unlockBurstLimit, unlockBurstWindow); err != nil {
		return AlbumGrant{}, httpkit.NewError(contract.CodeInternal, err)
	} else if !decision.Allowed {
		s.auditFailed(ctx, userID, albumID, "rate_limited")
		return AlbumGrant{}, httpkit.NewError(contract.CodeAlbumPasswordLocked, nil).
			WithDetails(map[string]any{"retryAfterSeconds": int(decision.RetryAfter.Seconds()) + 1})
	}
	if decision, err := s.limiter.Allow(ctx, burstKey+":hour", unlockHourLimit, unlockHourWindow); err != nil {
		return AlbumGrant{}, httpkit.NewError(contract.CodeInternal, err)
	} else if !decision.Allowed {
		s.auditFailed(ctx, userID, albumID, "rate_limited_hourly")
		return AlbumGrant{}, httpkit.NewError(contract.CodeAlbumPasswordLocked, nil).
			WithDetails(map[string]any{"retryAfterSeconds": int(decision.RetryAfter.Seconds()) + 1})
	}

	sum := sha256.Sum256(verifier)
	if subtle.ConstantTimeCompare(sum[:], row.VerifierHash) != 1 {
		s.auditFailed(ctx, userID, albumID, "wrong_password")
		return AlbumGrant{}, httpkit.NewError(contract.CodeAlbumPasswordWrong, nil)
	}

	token, err := newGrantToken()
	if err != nil {
		return AlbumGrant{}, httpkit.NewError(contract.CodeInternal, err)
	}
	hash := sha256.Sum256([]byte(token))
	expires := time.Now().Add(GrantTTL)
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		// 一个成员同时只有一个有效口令会话：新令牌签发即撤旧令牌。
		if _, err := q.RevokeAlbumGrantsForUser(ctx, dbgen.RevokeAlbumGrantsForUserParams{
			AlbumID: albumID, UserID: userID,
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if err := q.InsertAlbumGrant(ctx, dbgen.InsertAlbumGrantParams{
			TokenHash: hash[:], AlbumID: albumID, UserID: userID,
			ExpiresAt: pgtype.Timestamptz{Time: expires, Valid: true},
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		return s.audit(ctx, q, userID, "album.password.unlock", map[string]any{
			"albumId": albumID, "result": "ok",
		})
	})
	if err != nil {
		return AlbumGrant{}, err
	}
	return AlbumGrant{
		GrantToken: token, ExpiresAt: formatTS(expires),
		TTLSeconds: int64(GrantTTL.Seconds()),
	}, nil
}

// CheckGrant 供签名 URL 等"库侧"接口校验相册令牌（接口约定见 library 模块）。
//
// 与读路径同一口径：没设口令的相册直接放行，设了口令就必须带有效令牌。
func (s *Service) CheckGrant(ctx context.Context, userID, albumID, token string) error {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return err
	}
	return s.requireGrantWith(ctx, userID, album, token)
}

// requireGrant 是读路径的统一闸门：口令相册必须带有效 `X-Album-Grant`。
func (s *Service) requireGrant(ctx context.Context, userID string, album Album) error {
	return s.requireGrantWith(ctx, userID, album, grantFrom(ctx))
}

// requireGrantWith 是同一个闸门，但令牌由调用方显式给出（库侧接口没有本模块的中间件）。
func (s *Service) requireGrantWith(ctx context.Context, userID string, album Album, token string) error {
	if album.AccessMode != "members_and_password" {
		return nil
	}
	return s.verifyGrant(ctx, userID, album, token)
}

func (s *Service) verifyGrant(ctx context.Context, userID string, album Album, token string) error {
	if strings.TrimSpace(token) == "" {
		return httpkit.NewError(contract.CodeAlbumPasswordRequired, nil)
	}
	hash := sha256.Sum256([]byte(token))
	row, err := s.q.GetAlbumGrant(ctx, hash[:])
	if errors.Is(err, pgx.ErrNoRows) {
		return httpkit.NewError(contract.CodeAlbumPasswordRequired, nil)
	}
	if err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	if row.AlbumID != album.AlbumID || row.UserID != userID {
		return httpkit.NewError(contract.CodeAlbumPasswordRequired, nil)
	}
	if !row.ExpiresAt.Valid || !row.ExpiresAt.Time.After(time.Now()) {
		return httpkit.NewError(contract.CodeAlbumPasswordRequired, nil)
	}
	return nil
}

// validatePasswordInput 校验口令信封入参（参数越界即 412，避免客户端把低端机打爆）。
func validatePasswordInput(in SetPasswordInput, currentEpoch int32) error {
	if in.KdfAlg != PasswordAlgArgon2id {
		return badRequest("kdfAlg 只支持 " + PasswordAlgArgon2id)
	}
	salt, err := decodeB64Field("kdfSalt", in.KdfSalt, 32)
	if err != nil {
		return err
	}
	if len(salt) != 16 {
		return badRequest("kdfSalt 必须是 16 字节")
	}
	if in.KdfMem < minKdfMemKB || in.KdfMem > maxKdfMemKB {
		return badRequest(fmt.Sprintf("kdfMem 必须在 %d..%d KiB 之间（低端机不得 OOM）", minKdfMemKB, maxKdfMemKB))
	}
	if in.KdfOps < minKdfOps || in.KdfOps > maxKdfOps {
		return badRequest(fmt.Sprintf("kdfOps 必须在 %d..%d 之间", minKdfOps, maxKdfOps))
	}
	if in.KdfPar < 1 || in.KdfPar > maxKdfPar {
		return badRequest(fmt.Sprintf("kdfPar 必须在 1..%d 之间", maxKdfPar))
	}
	if _, err := decodeB64Field("verifier", in.Verifier, 64); err != nil {
		return err
	}
	if _, err := decodeB64Field("wrappedAk", in.WrappedAk, MaxWrappedAkBytes); err != nil {
		return err
	}
	if in.Alg == "" {
		in.Alg = passwordAlgXChaCha
	}
	if in.Alg != passwordAlgXChaCha && in.Alg != "ecies-x25519-hkdf-1" {
		return badRequest("alg 不受支持: " + in.Alg)
	}
	if in.Epoch != currentEpoch {
		return httpkit.NewError(contract.CodeAlbumEpochConflict,
			errors.New("口令信封必须封当前 epoch 的 AK"))
	}
	return nil
}

// newGrantToken 生成 32 字节随机令牌（客户端只看到一次，库里只留哈希）。
func newGrantToken() (string, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(raw), nil
}

// auditFailed 记一笔失败审计（审计失败不该影响主流程）。
func (s *Service) auditFailed(ctx context.Context, userID, albumID, reason string) {
	_ = s.audit(ctx, s.q, userID, "album.password.unlock.failed", map[string]any{
		"albumId": albumID, "reason": reason,
	})
}

// audit 写一条审计（不含内容与密钥，§7.2）。
func (s *Service) audit(ctx context.Context, q *dbgen.Queries, actorID, action string, detail map[string]any) error {
	raw, err := json.Marshal(detail)
	if err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	actor := sha256.Sum256([]byte(actorID))
	actorHash := actor[:]
	if len(s.auditPepper) > 0 {
		mac := hmac.New(sha256.New, s.auditPepper)
		mac.Write([]byte(actorID))
		actorHash = mac.Sum(nil)
	}
	if err := q.InsertAuditLog(ctx, dbgen.InsertAuditLogParams{
		ActorHash: actorHash, Action: action, Detail: raw,
	}); err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	return nil
}

// ---- 小工具 ----

// AlbumMediaAssetIDs 给签名 URL 用的第二种归属校验：
// 素材不在"我自己的库"里，但在"我能解锁的这个相册"里，也允许取签名地址。
func (s *Service) AlbumMediaAssetIDs(ctx context.Context, userID, albumID string, assetIDs []string) ([]string, error) {
	if len(assetIDs) == 0 {
		return nil, nil
	}
	rows, err := s.q.ListAlbumAssetIDsForMedia(ctx, dbgen.ListAlbumAssetIDsForMediaParams{
		UserID: userID, AlbumID: albumID, Ids: assetIDs,
	})
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	return rows, nil
}
