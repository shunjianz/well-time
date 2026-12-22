// assets:batch-urls —— 批量签发短时下载地址（§7.3 #13、§4.5）。
//
// 地址只授予**单个对象**，且必须是调用者自己云图库里的素材；返回里带上解密所需的
// 全部公开参数（header、chunkSize、密文哈希、contentType），客户端据此用 `LK` 派生的
// `FK`/`FK_variant` 自行解密——服务端永远看不到明文，也解不开（R1/R16）。
package upload

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"net/http"
	"strings"
	"time"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// MaxBatchURLs 是一次 assets:batch-urls 的上限（§7.3 #13）。
const MaxBatchURLs = 50

// BatchURLItem 是一个请求槽位：素材 + 资源角色 + 变体。
type BatchURLItem struct {
	AssetID      string `json:"assetId"`
	ResourceRole string `json:"resourceRole"`
	Variant      string `json:"variant"`
}

// SignedSlot 是一个已签名的可下载对象。
type SignedSlot struct {
	AssetID      string `json:"assetId"`
	ResourceRole string `json:"resourceRole"`
	Variant      string `json:"variant"`
	URL          string `json:"url"`
	ExpiresAt    string `json:"expiresAt"`
	// 以下字段是客户端解密的必要参数，缺一不可（§5.4 容器布局）。
	CiphertextSize   int64  `json:"ciphertextSize"`
	CiphertextSHA256 string `json:"ciphertextSha256"`
	PlaintextSize    int64  `json:"plaintextSize,omitempty"`
	ContentType      string `json:"contentType,omitempty"`
	Header           string `json:"header"`
	ChunkSize        int32  `json:"chunkSize"`
	Alg              string `json:"alg"`
	IsRequired       bool   `json:"isRequired"`
	// FallbackVariant 提示客户端"这个槽位没有，退一档取"（缩略图缺失时用 preview）。
	// 有值表示本条是替身槽位，客户端不必把它当成"资源丢失"。
	FallbackVariant string `json:"fallbackVariant,omitempty"`
}

// AlbumGate 是相册口令闸门（由 albums 模块实现）。
//
// 签名 URL 是"能直接拿到密文"的接口，所以口令相册必须在这里也卡一道
// （§8.16.2 P1-15）：带 `albumId` 的请求要 `X-Album-Grant`，且素材必须在该相册里。
type AlbumGate interface {
	// CheckGrant 校验 userId 在该相册上的 grantToken；相册无口令时直接放行。
	CheckGrant(ctx context.Context, userID, albumID, token string) error
	// AlbumMediaAssetIDs 返回"在这张相册里且对该成员可见"的素材 ID。
	AlbumMediaAssetIDs(ctx context.Context, userID, albumID string, assetIDs []string) ([]string, error)
}

// BatchURLs 处理 POST /assets:batch-urls。
func (s *Service) BatchURLs(ctx context.Context, userID string, items []BatchURLItem) ([]SignedSlot, error) {
	return s.batchURLs(ctx, userID, "", "", items)
}

// BatchURLsForAlbum 是"相册视图"的签名 URL：必须过口令闸门，素材可以不属于自己的库。
func (s *Service) BatchURLsForAlbum(ctx context.Context, userID, albumID, grant string, items []BatchURLItem) ([]SignedSlot, error) {
	if s.albumGate == nil {
		return nil, httpkit.NewError(contract.CodeAlbumPasswordRequired, nil)
	}
	if err := s.albumGate.CheckGrant(ctx, userID, albumID, grant); err != nil {
		return nil, err
	}
	return s.batchURLs(ctx, userID, albumID, grant, items)
}

func (s *Service) batchURLs(ctx context.Context, userID, albumID, grant string, items []BatchURLItem) ([]SignedSlot, error) {
	if len(items) == 0 || len(items) > MaxBatchURLs {
		return nil, httpkit.NewError(contract.CodePreconditionFailed,
			fmt.Errorf("一次需请求 1–%d 个对象", MaxBatchURLs))
	}
	// 预签名是 CPU 型热点，按用户限流（与 uploads:batch 同一档，§5.5）。
	if err := s.allow(ctx, "presign:"+userID, 20, time.Second); err != nil {
		return nil, err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return nil, err
	}

	ids := make([]string, 0, len(items))
	seen := make(map[string]bool, len(items))
	for _, it := range items {
		if !contract.ValidID(it.AssetID) {
			return nil, httpkit.NewError(contract.CodePreconditionFailed, fmt.Errorf("assetId 非法: %q", it.AssetID))
		}
		if !seen[it.AssetID] {
			seen[it.AssetID] = true
			ids = append(ids, it.AssetID)
		}
	}

	// 归属校验：少一个都说明越权，整批拒绝（不做"部分成功"，避免客户端把 403 误当成"没有缩略图"）。
	owned, err := s.q.ListActiveAssetIDsInLibrary(ctx, dbgen.ListActiveAssetIDsInLibraryParams{
		LibraryID: lib.ID, Ids: ids,
	})
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	ownedSet := make(map[string]bool, len(owned))
	for _, id := range owned {
		ownedSet[id] = true
	}
	// 相册视图：本册里对我可见的素材同样可以取签名地址（照片属于别的成员也一样）。
	if albumID != "" {
		albumIDs, err := s.albumGate.AlbumMediaAssetIDs(ctx, userID, albumID, ids)
		if err != nil {
			return nil, err
		}
		for _, id := range albumIDs {
			ownedSet[id] = true
		}
	}
	for _, id := range ids {
		if !ownedSet[id] {
			return nil, httpkit.NewError(contract.CodeAssetNotInLibrary,
				fmt.Errorf("素材不在你的云图库中: %s", id)).
				WithDetails(map[string]any{"assetId": id})
		}
	}

	resources, err := s.q.ListAssetResourcesForAssets(ctx, ids)
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	files, err := s.q.ListAssetFilesForAssets(ctx, ids)
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}

	type key struct{ asset, role, variant string }
	slots := make(map[key]SignedSlot, len(resources)+len(files))
	expiresAt := time.Now().Add(s.ttl).UTC().Format(time.RFC3339)
	for _, r := range resources {
		u, err := s.store.PresignGet(ctx, r.StorageKey, s.ttl)
		if err != nil {
			return nil, httpkit.NewError(contract.CodeInternal, err)
		}
		slots[key{r.AssetID, r.Role, "original"}] = SignedSlot{
			AssetID: r.AssetID, ResourceRole: r.Role, Variant: "original", URL: u, ExpiresAt: expiresAt,
			CiphertextSize: r.CiphertextSize, CiphertextSHA256: hex.EncodeToString(r.CiphertextSha256),
			PlaintextSize: r.PlaintextSize, ContentType: r.ContentType,
			Header:    base64.StdEncoding.EncodeToString(r.Header),
			ChunkSize: r.ChunkSize, Alg: "xchacha20p1305-1", IsRequired: r.IsRequired,
		}
	}
	for _, f := range files {
		u, err := s.store.PresignGet(ctx, f.StorageKey, s.ttl)
		if err != nil {
			return nil, httpkit.NewError(contract.CodeInternal, err)
		}
		slots[key{f.AssetID, f.ResourceRole, f.Variant}] = SignedSlot{
			AssetID: f.AssetID, ResourceRole: f.ResourceRole, Variant: f.Variant, URL: u, ExpiresAt: expiresAt,
			CiphertextSize: f.CiphertextSize, CiphertextSHA256: hex.EncodeToString(f.CiphertextSha256),
			Header:    base64.StdEncoding.EncodeToString(f.Header),
			ChunkSize: f.ChunkSize, Alg: f.Alg,
		}
	}

	out := make([]SignedSlot, 0, len(items))
	for _, it := range items {
		role := it.ResourceRole
		if role == "" {
			role = "photo"
		}
		variant := it.Variant
		if variant == "" {
			variant = "thumb"
		}
		if !roles[role] || !variants[variant] {
			return nil, httpkit.NewError(contract.CodePreconditionFailed,
				fmt.Errorf("非法资源槽位: %s/%s", role, variant))
		}
		if slot, ok := slots[key{it.AssetID, role, variant}]; ok {
			out = append(out, slot)
			continue
		}
		// 缩略图缺席时退一档给 preview：宫格宁可多传几十 KB，也不要出现空格子。
		if variant == "thumb" {
			if slot, ok := slots[key{it.AssetID, role, "preview"}]; ok {
				slot.Variant = variant
				slot.FallbackVariant = "preview"
				out = append(out, slot)
				continue
			}
		}
		return nil, httpkit.NewError(contract.CodeAssetNotInLibrary,
			fmt.Errorf("槽位不存在: %s %s/%s", it.AssetID, role, variant)).
			WithDetails(map[string]any{"assetId": it.AssetID, "resourceRole": role, "variant": variant})
	}
	return out, nil
}

type batchURLsRequest struct {
	Items []BatchURLItem `json:"items"`
	// AlbumID 非空表示"在相册视图里取图"：要过口令闸门，素材可以不属于自己的库。
	AlbumID string `json:"albumId"`
}

// batchURLs 处理器：POST /assets:batch-urls。
func (h *HTTP) batchURLs(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	var req batchURLsRequest
	if err := decodeBody(w, r, &req); err != nil {
		return
	}
	var (
		out []SignedSlot
		err error
	)
	if req.AlbumID != "" {
		out, err = h.svc.BatchURLsForAlbum(r.Context(), p.UserID, req.AlbumID,
			strings.TrimSpace(r.Header.Get("X-Album-Grant")), req.Items)
	} else {
		out, err = h.svc.BatchURLs(r.Context(), p.UserID, req.Items)
	}
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, map[string]any{"items": out})
}
