// Package upload 是上传主链（§5.1 ④⑤⑥⑦）：申请上传目标 → 直传 → 完成校验 → 提交素材。
//
// 三条不可让渡的约束：
//   - storage_key 由服务端按 (uid, assetId, role, variant) 计算并绑定 upload_sessions，
//     客户端提交的 key 一律拒绝（R33，STORAGE_KEY_FORBIDDEN）；
//   - 去重只在"同一个云图库"内成立（§5.4），命中即复用已有素材，不新建行、不重复计费；
//   - 素材先进云图库，相册完全不参与（§5.1 ①⑧）。
package upload

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
	"github.com/well-time/well-time/server/internal/platform/objectstore"
	"github.com/well-time/well-time/server/internal/platform/ratelimit"
)

// 上传主链常量（§5.2、§5.5）。
const (
	// MaxBatchUpload 是一次 uploads:batch 的上限。
	MaxBatchUpload = 50
	// MaxBatchAssets 是一次 assets:batch 的上限。
	MaxBatchAssets = 100
	// DefaultPartSize 是分片大小：<1 MiB 走单 PUT，其余按 8 MiB 切片（§5.3 自适应由客户端决定，
	// 服务端只保证"分片地址按此大小切分"，避免客户端自定分片造成服务端无法预算片数）。
	DefaultPartSize = 8 << 20
	// SinglePutThreshold 以下的对象一律单 PUT（§5.5：小文件不走 multipart）。
	SinglePutThreshold = 1 << 20
	// PresignTTL 是预签名 URL 有效期（§5.2：15 分钟）。
	PresignTTL = 15 * time.Minute
	// SessionTTL 是上传会话保留时长（§5.2：24 小时）。
	SessionTTL = 24 * time.Hour
)

// 允许的枚举值（与 §7.2 的列注释一致）。
var (
	roles    = map[string]bool{"photo": true, "live_video": true, "raw": true, "adjustment": true, "depth": true, "other": true}
	variants = map[string]bool{"original": true, "thumb": true, "preview": true, "video_poster": true}
	sources  = map[string]bool{"camera": true, "screenshot": true, "imported": true, "other": true}
)

// Deps 是上传服务的依赖。
type Deps struct {
	Pool    *pgxpool.Pool
	Queries *dbgen.Queries
	Store   objectstore.Store
	Limiter ratelimit.Limiter

	PresignTTL time.Duration
	SessionTTL time.Duration
	PartSize   int64

	// AlbumGate 是相册口令闸门；不注入时"相册视图的签名 URL"直接拒绝。
	AlbumGate AlbumGate
}

// Service 实现上传主链。
type Service struct {
	pool      *pgxpool.Pool
	q         *dbgen.Queries
	store     objectstore.Store
	limiter   ratelimit.Limiter
	ttl       time.Duration
	session   time.Duration
	part      int64
	albumGate AlbumGate
}

// NewService 构造上传服务。
func NewService(d Deps) (*Service, error) {
	if d.Pool == nil || d.Queries == nil || d.Store == nil || d.Limiter == nil {
		return nil, errors.New("上传服务依赖不完整")
	}
	s := &Service{pool: d.Pool, q: d.Queries, store: d.Store,
		limiter: d.Limiter, ttl: d.PresignTTL, session: d.SessionTTL, part: d.PartSize,
		albumGate: d.AlbumGate}
	if s.ttl <= 0 {
		s.ttl = PresignTTL
	}
	if s.session <= 0 {
		s.session = SessionTTL
	}
	if s.part <= 0 {
		s.part = DefaultPartSize
	}
	return s, nil
}

// StorageKey 计算对象 key：由 (uid, assetId, role, variant) 唯一确定，客户端无法影响（R33）。
//
// 与 §5.5 示例的差异：示例里含 yyyymm 前缀，但那会让同一素材在不同月份重传时落到不同 key，
// 破坏"key 可重算"的前提；这里改用 assetId 前两位做二级打散，既保持确定性又能避免热前缀。
func StorageKey(userID, assetID, role, variant string) string {
	prefix := userID
	if len(prefix) > 2 {
		prefix = prefix[:2]
	}
	assetPrefix := assetID
	if len(assetPrefix) > 2 {
		assetPrefix = assetPrefix[:2]
	}
	return fmt.Sprintf("u/%s/%s/%s/%s/%s.%s.bin", prefix, userID, assetPrefix, assetID, role, variant)
}

// UploadItem 是 uploads:batch 的单个请求项。
type UploadItem struct {
	AssetID          string `json:"assetId"`
	ResourceRole     string `json:"resourceRole"`
	Variant          string `json:"variant"`
	CiphertextSize   int64  `json:"ciphertextSize"`
	CiphertextSHA256 string `json:"ciphertextSha256"`
	ChunkSize        int64  `json:"chunkSize"`
	DedupeTag        string `json:"dedupeTag"`
}

// PresignedPart 是分片地址。
type PresignedPart struct {
	N         int    `json:"n"`
	URL       string `json:"url"`
	ExpiresAt string `json:"expiresAt"`
}

// UploadTarget 是 uploads:batch 的单个返回项。
type UploadTarget struct {
	AssetID        string          `json:"assetId"`
	ResourceRole   string          `json:"resourceRole"`
	Variant        string          `json:"variant"`
	Reused         bool            `json:"reused"`
	StorageKey     string          `json:"storageKey,omitempty"`
	UploadID       string          `json:"uploadId,omitempty"`
	Mode           string          `json:"mode,omitempty"`
	PartSize       int64           `json:"partSize,omitempty"`
	Parts          []PresignedPart `json:"parts,omitempty"`
	Size           int64           `json:"size,omitempty"`
	CompletedParts []int           `json:"completedParts,omitempty"`
	ExpiresAt      string          `json:"expiresAt,omitempty"`
}

// RequestUploads 处理 POST /uploads:batch（§5.1 ④）。
func (s *Service) RequestUploads(ctx context.Context, userID string, items []UploadItem) ([]UploadTarget, error) {
	if len(items) == 0 || len(items) > MaxBatchUpload {
		return nil, httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("一次需提交 1–%d 个上传目标", MaxBatchUpload))
	}
	// 预签名是 CPU 型热点，按用户限流（§5.5：20 req/s）。
	if err := s.allow(ctx, "presign:"+userID, 20, time.Second); err != nil {
		return nil, err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return nil, err
	}

	out := make([]UploadTarget, 0, len(items))
	for _, it := range items {
		if err := validateItem(it); err != nil {
			return nil, err
		}
		role := it.ResourceRole
		if role == "" {
			role = "photo"
		}
		target := UploadTarget{AssetID: it.AssetID, ResourceRole: role, Variant: it.Variant}

		// ① 秒传：同库已有同 dedupeTag 的素材 → 指向"已有素材"的对象，客户端据此把本地记录
		// 合并到已有 assetId，不再上传字节、也不再调 assets:batch 新建行（§5.4 v2.1）。
		key := StorageKey(userID, it.AssetID, role, it.Variant)
		if existing, err := s.q.GetAssetByDedupeTag(ctx, dbgen.GetAssetByDedupeTagParams{
			LibraryID: lib.ID, DedupeTag: mustHex(it.DedupeTag),
		}); err == nil {
			existingKey := StorageKey(userID, existing.ID, role, it.Variant)
			if obj, oerr := s.q.GetStorageObject(ctx, existingKey); oerr == nil && obj.LibraryID == lib.ID {
				target.AssetID = existing.ID
				target.Reused = true
				target.StorageKey = existingKey
				target.Size = obj.CiphertextSize
				out = append(out, target)
				continue
			}
		}

		// ② 断点续传：沿用未完成会话，重新签发地址（分片已传的还在对象存储里）
		if open, err := s.q.GetOpenUploadSession(ctx, dbgen.GetOpenUploadSessionParams{
			UserID: userID, AssetID: it.AssetID, ResourceRole: role, Variant: it.Variant,
		}); err == nil && open.State == "open" {
			if time.Now().After(open.ExpiresAt.Time) {
				_, _ = s.q.AbortUploadSession(ctx, dbgen.AbortUploadSessionParams{ID: open.ID, UserID: userID})
				if open.S3UploadID.Valid {
					_ = s.store.AbortMultipart(ctx, open.StorageKey, open.S3UploadID.String)
				}
			} else {
				resumed, err := s.presign(ctx, open, userID)
				if err != nil {
					return nil, err
				}
				out = append(out, resumed)
				continue
			}
		}

		// ③ 新建会话
		sessionID, err := contract.GenerateID()
		if err != nil {
			return nil, httpkit.NewError(contract.CodeInternal, err)
		}
		mode := "single"
		if it.CiphertextSize >= SinglePutThreshold {
			mode = "multipart"
		}
		var s3ID pgtype.Text
		if mode == "multipart" {
			id, err := s.store.NewMultipart(ctx, key)
			if err != nil {
				return nil, httpkit.NewError(contract.CodeInternal, err)
			}
			s3ID = pgtype.Text{String: id, Valid: true}
		}
		var chunk pgtype.Int4
		if mode == "multipart" {
			chunk = pgtype.Int4{Int32: int32(s.part), Valid: true}
		}
		row, err := s.q.CreateUploadSession(ctx, dbgen.CreateUploadSessionParams{
			ID:             sessionID,
			UserID:         userID,
			AssetID:        it.AssetID,
			ResourceRole:   role,
			Variant:        it.Variant,
			StorageKey:     key,
			S3UploadID:     s3ID,
			Mode:           mode,
			ChunkSize:      chunk,
			ExpectedSize:   it.CiphertextSize,
			ExpectedSha256: mustHex(it.CiphertextSHA256),
			State:          "open",
			ExpiresAt:      pgtype.Timestamptz{Time: time.Now().Add(s.session), Valid: true},
		})
		if err != nil {
			return nil, httpkit.NewError(contract.CodeInternal, err)
		}
		target, err = s.presign(ctx, row, userID)
		if err != nil {
			return nil, err
		}
		out = append(out, target)
	}
	return out, nil
}

// presign 为一个会话签发单 PUT 或全部分片地址。
func (s *Service) presign(ctx context.Context, row dbgen.UploadSessions, userID string) (UploadTarget, error) {
	t := UploadTarget{
		AssetID:      row.AssetID,
		ResourceRole: row.ResourceRole,
		Variant:      row.Variant,
		StorageKey:   row.StorageKey,
		Mode:         row.Mode,
		Size:         row.ExpectedSize,
		UploadID:     row.ID,
		ExpiresAt:    row.ExpiresAt.Time.UTC().Format(time.RFC3339),
	}
	expires := time.Now().Add(s.ttl).UTC().Format(time.RFC3339)
	if row.Mode == "single" {
		u, err := s.store.PresignPut(ctx, row.StorageKey, s.ttl)
		if err != nil {
			return UploadTarget{}, httpkit.NewError(contract.CodeInternal, err)
		}
		t.Parts = []PresignedPart{{N: 1, URL: u, ExpiresAt: expires}}
		return t, nil
	}
	partSize := s.part
	if row.ChunkSize.Valid {
		partSize = int64(row.ChunkSize.Int32)
	}
	t.PartSize = partSize
	count := int((row.ExpectedSize + partSize - 1) / partSize)
	if count == 0 {
		count = 1
	}
	parts := make([]PresignedPart, 0, count)
	for n := 1; n <= count; n++ {
		u, err := s.store.PresignPart(ctx, row.StorageKey, row.S3UploadID.String, n, s.ttl)
		if err != nil {
			return UploadTarget{}, httpkit.NewError(contract.CodeInternal, err)
		}
		parts = append(parts, PresignedPart{N: n, URL: u, ExpiresAt: expires})
	}
	t.Parts = parts
	// 断点续传：本地存储能直接报出已收到的分片；云端实现由客户端按本地记录续传。
	if lister, ok := s.store.(interface {
		PartsJSON(uploadID string) ([]byte, bool)
	}); ok {
		if raw, found := lister.PartsJSON(row.S3UploadID.String); found {
			var done []int
			if err := json.Unmarshal(raw, &done); err == nil {
				t.CompletedParts = done
			}
		}
	}
	return t, nil
}

// CompleteResult 是 complete 的返回。
type CompleteResult struct {
	StorageKey string `json:"storageKey"`
	Verified   bool   `json:"verified"`
	Size       int64  `json:"size"`
	SHA256     string `json:"ciphertextSha256"`
}

// Complete 处理 POST /uploads/{id}/complete（§5.1 ⑥）：合并分片 + 校验大小与哈希。
func (s *Service) Complete(ctx context.Context, userID, sessionID string, parts []objectstore.Part) (CompleteResult, error) {
	row, err := s.q.GetUploadSessionForUser(ctx, dbgen.GetUploadSessionForUserParams{ID: sessionID, UserID: userID})
	if errors.Is(err, pgx.ErrNoRows) {
		return CompleteResult{}, httpkit.NewError(contract.CodeUploadExpired, err)
	}
	if err != nil {
		return CompleteResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if row.State == "aborted" || time.Now().After(row.ExpiresAt.Time) {
		return CompleteResult{}, httpkit.NewError(contract.CodeUploadExpired, fmt.Errorf("会话已过期或已中止"))
	}
	if row.State == "completed" {
		// 幂等：重复 complete 返回首次结果
		return CompleteResult{StorageKey: row.StorageKey, Verified: true, Size: row.ExpectedSize,
			SHA256: hex.EncodeToString(row.ExpectedSha256)}, nil
	}

	if row.Mode == "multipart" {
		if len(parts) == 0 {
			return CompleteResult{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("缺少分片清单"))
		}
		if err := s.store.CompleteMultipart(ctx, row.StorageKey, row.S3UploadID.String, parts); err != nil {
			return CompleteResult{}, httpkit.NewError(contract.CodeInternal, err)
		}
	}

	info, err := s.store.Stat(ctx, row.StorageKey)
	if err != nil {
		return CompleteResult{}, httpkit.NewError(contract.CodeInternal, fmt.Errorf("读取已上传对象失败: %w", err))
	}
	if info.Size != row.ExpectedSize || (len(info.SHA256) > 0 && !equalBytes(info.SHA256, row.ExpectedSha256)) {
		// 校验不过的对象立刻删掉，避免脏对象占配额
		_ = s.store.Delete(ctx, row.StorageKey)
		return CompleteResult{}, httpkit.NewError(contract.CodeChecksumMismatch,
			fmt.Errorf("对象校验失败：声明 %d 字节/%x，实际 %d 字节/%x",
				row.ExpectedSize, row.ExpectedSha256, info.Size, info.SHA256))
	}

	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return CompleteResult{}, err
	}
	if err := s.q.UpsertStorageObject(ctx, dbgen.UpsertStorageObjectParams{
		StorageKey: row.StorageKey, LibraryID: lib.ID, CiphertextSize: info.Size,
	}); err != nil {
		return CompleteResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if _, err := s.q.CompleteUploadSession(ctx, dbgen.CompleteUploadSessionParams{ID: row.ID, UserID: userID}); err != nil {
		return CompleteResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return CompleteResult{StorageKey: row.StorageKey, Verified: true, Size: info.Size,
		SHA256: hex.EncodeToString(row.ExpectedSha256)}, nil
}

// Abort 处理 DELETE /uploads/{id}（§7.3 #10）。
func (s *Service) Abort(ctx context.Context, userID, sessionID string) error {
	row, err := s.q.GetUploadSessionForUser(ctx, dbgen.GetUploadSessionForUserParams{ID: sessionID, UserID: userID})
	if errors.Is(err, pgx.ErrNoRows) {
		return httpkit.NewError(contract.CodeUploadExpired, err)
	}
	if err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	if row.S3UploadID.Valid {
		_ = s.store.AbortMultipart(ctx, row.StorageKey, row.S3UploadID.String)
	}
	if _, err := s.q.AbortUploadSession(ctx, dbgen.AbortUploadSessionParams{ID: sessionID, UserID: userID}); err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	return nil
}

func (s *Service) libraryOf(ctx context.Context, userID string) (dbgen.Libraries, error) {
	lib, err := s.q.GetLibraryByUser(ctx, userID)
	if errors.Is(err, pgx.ErrNoRows) {
		return dbgen.Libraries{}, httpkit.NewError(contract.CodeAssetNotInLibrary, err)
	}
	if err != nil {
		return dbgen.Libraries{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return lib, nil
}

func (s *Service) allow(ctx context.Context, key string, limit int, window time.Duration) error {
	decision, err := s.limiter.Allow(ctx, key, limit, window)
	if err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	if !decision.Allowed {
		return httpkit.NewError(contract.CodeRateLimited, errors.New("预签名请求过于频繁")).
			WithDetails(map[string]any{"retryAfterSeconds": int(decision.RetryAfter.Seconds() + 0.999)})
	}
	return nil
}

func validateItem(it UploadItem) error {
	role := it.ResourceRole
	if role == "" {
		role = "photo"
	}
	switch {
	case !contract.ValidID(it.AssetID):
		return httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("assetId 非法: %q", it.AssetID))
	case !roles[role]:
		return httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("resourceRole 非法: %q", role))
	case !variants[it.Variant]:
		return httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("variant 非法: %q", it.Variant))
	case it.CiphertextSize <= 0:
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("ciphertextSize 必须大于 0"))
	case it.ChunkSize <= 0:
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("chunkSize 必须大于 0"))
	}
	if _, err := hex.DecodeString(strings.TrimSpace(it.DedupeTag)); err != nil || len(mustHex(it.DedupeTag)) != 32 {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("dedupeTag 必须是 32 字节十六进制"))
	}
	if got := mustHex(it.CiphertextSHA256); len(got) != sha256.Size {
		return httpkit.NewError(contract.CodePreconditionFailed, errors.New("ciphertextSha256 必须是 32 字节十六进制"))
	}
	return nil
}

func mustHex(s string) []byte {
	b, err := hex.DecodeString(strings.TrimSpace(s))
	if err != nil {
		return nil
	}
	return b
}

func equalBytes(a, b []byte) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
