// assets:batch —— 把已上传完成的密文对象"入账"成素材（§5.1 ⑦、§7.4 ③）。
//
// 三方校验（§7.3 #11）：
//  1. key 必须是"本用户 + 本素材 + 已完成"的上传会话产出的（storage_key 不在请求里出现）；
//  2. storage_objects.library_id 必须等于调用者的云图库；
//  3. 会话状态必须是 completed。
//
// 任一条不满足 → STORAGE_KEY_FORBIDDEN(403)，绝不接受客户端自报的路径（R33）。
package upload

import (
	"context"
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

// AssetFileInput 是素材的一个文件槽位。
type AssetFileInput struct {
	ResourceRole     string `json:"resourceRole"`
	Variant          string `json:"variant"`
	StorageKey       string `json:"storageKey"` // 只用于"检测并拒绝"，永不采信
	CiphertextSize   int64  `json:"ciphertextSize"`
	CiphertextSHA256 string `json:"ciphertextSha256"`
	Alg              string `json:"alg"`
	Header           string `json:"header"` // base64，24 字节
	ChunkSize        int64  `json:"chunkSize"`
	PlaintextSize    int64  `json:"plaintextSize"`
	ContentType      string `json:"contentType"`
	IsRequired       *bool  `json:"isRequired"`
}

// AssetInput 是 assets:batch 的单个素材。
type AssetInput struct {
	AssetID       string           `json:"assetId"`
	MediaType     string           `json:"mediaType"`
	Source        string           `json:"source"`
	DeviceID      string           `json:"deviceId"`
	TakenAt       string           `json:"takenAt"`
	TakenTZOffset *int32           `json:"takenTzOffset"`
	Width         *int32           `json:"width"`
	Height        *int32           `json:"height"`
	DurationMS    *int32           `json:"durationMs"`
	DedupeTag     string           `json:"dedupeTag"`
	HashAlg       string           `json:"hashAlg"`
	Files         []AssetFileInput `json:"files"`
}

// AssetOutcome 是单个素材的入账结果。
type AssetOutcome struct {
	AssetID     string `json:"assetId"`
	VerifyState string `json:"verifyState"`
	Reused      bool   `json:"reused"`
}

// CommitResult 是 assets:batch 的返回。
type CommitResult struct {
	Accepted   int            `json:"accepted"`
	Reused     int            `json:"reused"`
	Seq        int64          `json:"seq"`
	UsageBytes int64          `json:"usageBytes"`
	Assets     []AssetOutcome `json:"assets"`
}

// CommitAssets 处理 POST /assets:batch：幂等、可重放（重放不产生第二份行与第二次计费）。
func (s *Service) CommitAssets(ctx context.Context, userID string, assets []AssetInput) (CommitResult, error) {
	if len(assets) == 0 || len(assets) > MaxBatchAssets {
		return CommitResult{}, httpkit.NewError(contract.CodePreconditionFailed,
			fmt.Errorf("一次需提交 1–%d 个素材", MaxBatchAssets))
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return CommitResult{}, err
	}
	user, err := s.q.GetUser(ctx, userID)
	if err != nil {
		return CommitResult{}, httpkit.NewError(contract.CodeInternal, err)
	}

	// 先把整批的校验做干净，再动数据库：失败不留半成品。
	var (
		totalBytes int64
		totalNew   int
	)
	prepared := make([]preparedAsset, 0, len(assets))
	for _, in := range assets {
		p, err := s.prepareAsset(ctx, userID, lib.ID, in)
		if err != nil {
			return CommitResult{}, err
		}
		if !p.reused {
			totalBytes += p.ciphertextSize
			totalNew++
		}
		prepared = append(prepared, p)
	}
	if totalNew > 0 && user.QuotaBytes > 0 && lib.UsedBytes+totalBytes > user.QuotaBytes {
		return CommitResult{}, httpkit.NewError(contract.CodeQuotaExceeded, errors.New("云图库剩余空间不足")).
			WithDetails(map[string]any{
				"usedBytes": lib.UsedBytes, "quotaBytes": user.QuotaBytes, "needBytes": totalBytes,
			})
	}

	res := CommitResult{Assets: make([]AssetOutcome, 0, len(prepared))}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		for _, p := range prepared {
			if p.reused {
				res.Assets = append(res.Assets, AssetOutcome{AssetID: p.existingID, VerifyState: "verified", Reused: true})
				res.Reused++
				continue
			}
			seqRow, err := q.BumpLibrarySeq(ctx, lib.ID)
			if err != nil {
				return err
			}
			if _, err := q.CreateAsset(ctx, dbgen.CreateAssetParams{
				ID: p.in.AssetID, LibraryID: lib.ID, UploaderUserID: userID,
				MediaType: p.in.MediaType, Source: p.source,
				SourceDeviceID: pgtype.Text{String: p.in.DeviceID, Valid: p.in.DeviceID != ""},
				TakenAt:        p.takenAt,
				Width:          pgtype.Int4{Int32: derefInt32(p.in.Width), Valid: p.in.Width != nil},
				Height:         pgtype.Int4{Int32: derefInt32(p.in.Height), Valid: p.in.Height != nil},
				DurationMs:     pgtype.Int4{Int32: derefInt32(p.in.DurationMS), Valid: p.in.DurationMS != nil},
				DedupeTag:      p.dedupeTag, HashAlg: p.hashAlg,
				TakenTzOffset:  pgtype.Int4{Int32: derefInt32(p.in.TakenTZOffset), Valid: p.in.TakenTZOffset != nil},
				CiphertextSize: p.ciphertextSize, VerifyState: "pending", IsFavorite: false, Seq: seqRow,
			}); err != nil {
				return err
			}
			for _, r := range p.resources {
				if err := q.UpsertAssetResource(ctx, r); err != nil {
					return err
				}
			}
			for _, f := range p.files {
				if err := q.UpsertAssetFile(ctx, f); err != nil {
					return err
				}
			}
			payload, _ := json.Marshal(map[string]any{
				"state": "active", "verifyState": "pending", "source": p.source,
				"mediaType": p.in.MediaType, "ciphertextSize": p.ciphertextSize,
			})
			if _, err := q.InsertChange(ctx, dbgen.InsertChangeParams{
				Scope: "library", ScopeID: lib.ID, Entity: "asset", EntityID: p.in.AssetID,
				Op: "upsert", Payload: payload,
			}); err != nil {
				return err
			}
			// worker 复核：commit 只做"结构 + 会话"校验，对象真实存在与哈希由 verify_asset 再验一次。
			jobPayload, _ := json.Marshal(map[string]string{"assetId": p.in.AssetID, "libraryId": lib.ID})
			if _, err := q.EnqueueJob(ctx, dbgen.EnqueueJobParams{
				Kind: "verify_asset", Payload: jobPayload, RunAfter: pgtype.Timestamptz{Time: time.Now(), Valid: true},
			}); err != nil {
				return err
			}
			// 入账时只是一次"结构 + 会话"校验；对象真实存在与哈希由 worker 的 verify_asset 再验，
			// 通过后才置 verified —— 这是本地清理的唯一准入条件（§8.15.3）。
			res.Assets = append(res.Assets, AssetOutcome{AssetID: p.in.AssetID, VerifyState: "pending"})
			res.Accepted++
		}
		usage, err := q.AddLibraryUsage(ctx, dbgen.AddLibraryUsageParams{
			DeltaBytes: totalBytes, DeltaAssets: int32(totalNew), ID: lib.ID,
		})
		if err != nil {
			return err
		}
		res.UsageBytes = usage.UsedBytes
		latest, err := q.LatestChangeSeq(ctx, dbgen.LatestChangeSeqParams{Scope: "library", ScopeID: lib.ID})
		if err != nil {
			return err
		}
		res.Seq = latest
		return nil
	})
	if err != nil {
		var apiErr *httpkit.APIError
		if errors.As(err, &apiErr) {
			return CommitResult{}, apiErr
		}
		return CommitResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return res, nil
}

type preparedAsset struct {
	in             AssetInput
	source         string
	hashAlg        string
	dedupeTag      []byte
	takenAt        pgtype.Timestamptz
	ciphertextSize int64
	resources      []dbgen.UpsertAssetResourceParams
	files          []dbgen.UpsertAssetFileParams
	reused         bool
	existingID     string
}

// prepareAsset 做纯校验与参数装配，不写库。
func (s *Service) prepareAsset(ctx context.Context, userID, libraryID string, in AssetInput) (preparedAsset, error) {
	p := preparedAsset{in: in, source: in.Source, hashAlg: in.HashAlg}
	if p.source == "" {
		p.source = "camera"
	}
	if p.hashAlg == "" {
		p.hashAlg = "blake3-256-1"
	}
	switch {
	case !contract.ValidID(in.AssetID):
		return p, httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("assetId 非法: %q", in.AssetID))
	case in.MediaType != "photo" && in.MediaType != "video":
		return p, httpkit.NewError(contract.CodePreconditionFailed, errors.New("mediaType 只能是 photo 或 video"))
	case !sources[p.source]:
		return p, httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("source 非法: %q", p.source))
	case p.hashAlg != "blake3-256-1":
		// 哈希去回退且版本化（R34）：只接受当期算法，不做降级
		return p, httpkit.NewError(contract.CodeHashAlgUnsupported, fmt.Errorf("不支持的 hashAlg: %q", p.hashAlg))
	case len(in.Files) == 0 || len(in.Files) > 8:
		return p, httpkit.NewError(contract.CodePreconditionFailed, errors.New("files 需 1–8 项"))
	}
	p.dedupeTag = mustHex(in.DedupeTag)
	if len(p.dedupeTag) != 32 {
		return p, httpkit.NewError(contract.CodePreconditionFailed, errors.New("dedupeTag 必须是 32 字节十六进制"))
	}
	if in.TakenAt != "" {
		t, err := time.Parse(time.RFC3339, in.TakenAt)
		if err != nil {
			return p, httpkit.NewError(contract.CodePreconditionFailed, errors.New("takenAt 必须是 ISO-8601 UTC"))
		}
		p.takenAt = pgtype.Timestamptz{Time: t.UTC(), Valid: true}
	}

	// 幂等：同库同 dedupeTag 已存在 → 返回已有素材，不新建、不重复计费（§5.4 秒传即复用素材）
	if existing, err := s.q.GetAssetByDedupeTag(ctx, dbgen.GetAssetByDedupeTagParams{
		LibraryID: libraryID, DedupeTag: p.dedupeTag,
	}); err == nil {
		p.reused = true
		p.existingID = existing.ID
		return p, nil
	} else if !errors.Is(err, pgx.ErrNoRows) {
		return p, httpkit.NewError(contract.CodeInternal, err)
	}

	var total int64
	seenRoleVariant := map[string]bool{}
	for _, f := range in.Files {
		if strings.TrimSpace(f.StorageKey) != "" {
			// 客户端一旦自报路径就整体拒绝（R33），而不是悄悄忽略
			return p, httpkit.NewError(contract.CodeStorageKeyForbidden, errors.New("请求不得携带 storageKey"))
		}
		role := f.ResourceRole
		if role == "" {
			role = "photo"
		}
		if !roles[role] || !variants[f.Variant] {
			return p, httpkit.NewError(contract.CodePreconditionFailed,
				fmt.Errorf("非法资源槽位: %s/%s", role, f.Variant))
		}
		key := fmt.Sprintf("%s/%s", role, f.Variant)
		if seenRoleVariant[key] {
			return p, httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("重复的资源槽位: %s", key))
		}
		seenRoleVariant[key] = true

		alg := f.Alg
		if alg == "" {
			alg = "xchacha20p1305-1"
		}
		if alg != "xchacha20p1305-1" {
			return p, httpkit.NewError(contract.CodeVersionUnsupported, fmt.Errorf("不支持的 alg: %q", alg))
		}
		header, err := base64.StdEncoding.DecodeString(f.Header)
		if err != nil || len(header) != 24 {
			return p, httpkit.NewError(contract.CodePreconditionFailed, errors.New("header 必须是 24 字节 base64"))
		}
		if f.ChunkSize <= 0 {
			return p, httpkit.NewError(contract.CodePreconditionFailed, errors.New("chunkSize 必须大于 0"))
		}

		// 三方校验：会话必须存在且已完成，分片大小/哈希需与会话声明一致
		storageKey := StorageKey(userID, in.AssetID, role, f.Variant)
		session, err := s.q.GetCompletedSessionByStorageKey(ctx, dbgen.GetCompletedSessionByStorageKeyParams{
			StorageKey: storageKey, UserID: userID, AssetID: in.AssetID,
		})
		if err != nil {
			return p, httpkit.NewError(contract.CodeStorageKeyForbidden,
				fmt.Errorf("没有对应的已完成上传会话: %s/%s", role, f.Variant))
		}
		if session.ExpectedSize != f.CiphertextSize {
			return p, httpkit.NewError(contract.CodeChecksumMismatch, errors.New("文件大小与上传会话声明不一致"))
		}
		if obj, err := s.q.GetStorageObject(ctx, storageKey); err != nil || obj.LibraryID != libraryID {
			return p, httpkit.NewError(contract.CodeStorageKeyForbidden, errors.New("对象不属于当前云图库"))
		}
		total += f.CiphertextSize

		if f.Variant == "original" {
			ct := strings.TrimSpace(f.ContentType)
			if ct == "" || f.PlaintextSize <= 0 {
				// content_type 是唯一格式来源（P1-12），原始资源必须显式声明
				return p, httpkit.NewError(contract.CodePreconditionFailed,
					fmt.Errorf("%s 的原始资源需要 contentType 与 plaintextSize", role))
			}
			required := true
			if f.IsRequired != nil {
				required = *f.IsRequired
			}
			p.resources = append(p.resources, dbgen.UpsertAssetResourceParams{
				AssetID: in.AssetID, Role: role, StorageKey: storageKey, ContentType: ct,
				PlaintextSize: f.PlaintextSize, CiphertextSize: f.CiphertextSize,
				CiphertextSha256: mustHex(f.CiphertextSHA256), Header: header,
				ChunkSize: int32(f.ChunkSize), IsRequired: required,
			})
			continue
		}
		p.files = append(p.files, dbgen.UpsertAssetFileParams{
			AssetID: in.AssetID, ResourceRole: role, Variant: f.Variant, StorageKey: storageKey,
			CiphertextSize: f.CiphertextSize, CiphertextSha256: mustHex(f.CiphertextSHA256),
			Header: header, ChunkSize: int32(f.ChunkSize), Alg: alg,
		})
	}
	if len(p.resources) == 0 {
		return p, httpkit.NewError(contract.CodePreconditionFailed, errors.New("缺少原始资源（variant=original）"))
	}
	p.ciphertextSize = total
	return p, nil
}

func derefInt32(v *int32) int32 {
	if v == nil {
		return 0
	}
	return *v
}
