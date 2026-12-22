// 素材读取（§7.3 #12 的最小实现）：只服务"备份完能不能看到"这一条验收，
// 云图库宫格/按天分组/增量同步属于 Phase 0-5。
package upload

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"net/http"
	"time"

	"github.com/go-chi/chi/v5"
	"github.com/jackc/pgx/v5"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// AssetSlot 是一个可下载的对象（原始资源或派生变体）。
type AssetSlot struct {
	Role           string `json:"role"`
	Variant        string `json:"variant"`
	URL            string `json:"url"`
	ExpiresAt      string `json:"expiresAt"`
	CiphertextSize int64  `json:"ciphertextSize"`
	SHA256         string `json:"ciphertextSha256"`
	Header         string `json:"header"`
	ChunkSize      int32  `json:"chunkSize"`
	ContentType    string `json:"contentType,omitempty"`
	PlaintextSize  int64  `json:"plaintextSize,omitempty"`
	IsRequired     bool   `json:"isRequired"`
}

// AssetDetail 是 GET /assets/{id} 的返回。
type AssetDetail struct {
	AssetID        string      `json:"assetId"`
	MediaType      string      `json:"mediaType"`
	Source         string      `json:"source"`
	VerifyState    string      `json:"verifyState"`
	VerifiedAt     string      `json:"verifiedAt,omitempty"`
	TakenAt        string      `json:"takenAt,omitempty"`
	Width          int32       `json:"width,omitempty"`
	Height         int32       `json:"height,omitempty"`
	DurationMS     int32       `json:"durationMs,omitempty"`
	CiphertextSize int64       `json:"ciphertextSize"`
	IsFavorite     bool        `json:"isFavorite"`
	Slots          []AssetSlot `json:"slots"`
}

// GetAsset 返回素材详情与短时下载地址（地址只授予单个对象，§4.5）。
func (s *Service) GetAsset(ctx context.Context, userID, assetID string) (AssetDetail, error) {
	if !contract.ValidID(assetID) {
		return AssetDetail{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("assetId 非法"))
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return AssetDetail{}, err
	}
	asset, err := s.q.GetAssetInLibrary(ctx, dbgen.GetAssetInLibraryParams{ID: assetID, LibraryID: lib.ID})
	if errors.Is(err, pgx.ErrNoRows) {
		return AssetDetail{}, httpkit.NewError(contract.CodeAssetNotInLibrary, err)
	}
	if err != nil {
		return AssetDetail{}, httpkit.NewError(contract.CodeInternal, err)
	}

	out := AssetDetail{
		AssetID: asset.ID, MediaType: asset.MediaType, Source: asset.Source,
		VerifyState: asset.VerifyState, CiphertextSize: asset.CiphertextSize,
		IsFavorite: asset.IsFavorite, Slots: make([]AssetSlot, 0, 4),
	}
	if asset.VerifiedAt.Valid {
		out.VerifiedAt = asset.VerifiedAt.Time.UTC().Format(time.RFC3339)
	}
	if asset.TakenAt.Valid {
		out.TakenAt = asset.TakenAt.Time.UTC().Format(time.RFC3339)
	}
	if asset.Width.Valid {
		out.Width = asset.Width.Int32
	}
	if asset.Height.Valid {
		out.Height = asset.Height.Int32
	}
	if asset.DurationMs.Valid {
		out.DurationMS = asset.DurationMs.Int32
	}

	resources, err := s.q.ListAssetResources(ctx, assetID)
	if err != nil {
		return AssetDetail{}, httpkit.NewError(contract.CodeInternal, err)
	}
	for _, r := range resources {
		u, err := s.store.PresignGet(ctx, r.StorageKey, s.ttl)
		if err != nil {
			return AssetDetail{}, httpkit.NewError(contract.CodeInternal, err)
		}
		out.Slots = append(out.Slots, AssetSlot{
			Role: r.Role, Variant: "original", URL: u,
			ExpiresAt:      time.Now().Add(s.ttl).UTC().Format(time.RFC3339),
			CiphertextSize: r.CiphertextSize, SHA256: hex.EncodeToString(r.CiphertextSha256),
			Header: base64.StdEncoding.EncodeToString(r.Header), ChunkSize: r.ChunkSize,
			ContentType: r.ContentType, PlaintextSize: r.PlaintextSize, IsRequired: r.IsRequired,
		})
	}
	files, err := s.q.ListAssetFiles(ctx, assetID)
	if err != nil {
		return AssetDetail{}, httpkit.NewError(contract.CodeInternal, err)
	}
	for _, f := range files {
		u, err := s.store.PresignGet(ctx, f.StorageKey, s.ttl)
		if err != nil {
			return AssetDetail{}, httpkit.NewError(contract.CodeInternal, err)
		}
		out.Slots = append(out.Slots, AssetSlot{
			Role: f.ResourceRole, Variant: f.Variant, URL: u,
			ExpiresAt:      time.Now().Add(s.ttl).UTC().Format(time.RFC3339),
			CiphertextSize: f.CiphertextSize, SHA256: hex.EncodeToString(f.CiphertextSha256),
			Header: base64.StdEncoding.EncodeToString(f.Header), ChunkSize: f.ChunkSize,
			IsRequired: false,
		})
	}
	return out, nil
}

// asset 处理器：GET /assets/{id}。
func (h *HTTP) getAsset(w http.ResponseWriter, r *http.Request) {
	p, ok := auth.PrincipalFrom(r.Context())
	if !ok {
		httpkit.WriteError(w, r, httpkit.NewError(contract.CodeAuthInvalid, nil))
		return
	}
	detail, err := h.svc.GetAsset(r.Context(), p.UserID, chi.URLParam(r, "id"))
	if err != nil {
		httpkit.WriteError(w, r, err)
		return
	}
	httpkit.WriteData(w, http.StatusOK, detail)
}
