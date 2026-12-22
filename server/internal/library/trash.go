// 素材回收站（§8.10）：入回收站、恢复、彻底删除。
//
// 三条口径：
//   - 入回收站 = 从宫格消失（`op='delete'`，state=trashed），但仍占配额，60 天后由 worker 彻底删；
//   - 恢复 = 回到宫格（`op='upsert'`，state=active），拍摄时间与分组不变；
//   - 彻底删除只接受**已在回收站**的素材：宫格里的照片必须先经过一次确认，不能一步抹掉。
package library

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/jobs"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// 回收站保留期（§8.10：素材 60 天、相册 30 天）。
const (
	// AssetRetentionDays 是素材在回收站里的保留天数。
	AssetRetentionDays = 60
	// AlbumRetentionDays 是相册在回收站里的保留天数；相册接口随 Phase 0-7 接入，先定死口径。
	AlbumRetentionDays = 30
	// MaxMutateIDs 是单次批量操作的素材数上限（一次删除 100 张已经远超手指能点的范围）。
	MaxMutateIDs = 100
)

// MutateResult 是批量操作的返回：生效的、被跳过的，以及回收站到期时间。
//
// Skipped 不是错误：重复点"删除"、或另一台设备已经删过，都属于幂等成功，
// 客户端据此把按钮置灰而不是弹错误（§5.3 幂等口径）。
type MutateResult struct {
	Updated    []string `json:"updated"`
	Skipped    []string `json:"skipped"`
	PurgeAfter string   `json:"purgeAfter,omitempty"`
}

// TrashedItem 是回收站里的一条。
type TrashedItem struct {
	AssetID        string   `json:"assetId"`
	MediaType      string   `json:"mediaType"`
	Source         string   `json:"source"`
	DeviceID       string   `json:"deviceId,omitempty"`
	TakenDay       string   `json:"takenDay"`
	DedupeTag      string   `json:"dedupeTag"`
	HashAlg        string   `json:"hashAlg"`
	VerifyState    string   `json:"verifyState"`
	CiphertextSize int64    `json:"ciphertextSize"`
	Variants       []string `json:"variants"`
	ResourceRoles  []string `json:"resourceRoles"`
	TrashedAt      string   `json:"trashedAt"`
	// PurgeAfter 是彻底删除的时间；DaysLeft 是界面上的「还有 N 天清空」。
	PurgeAfter string `json:"purgeAfter"`
	DaysLeft   int32  `json:"daysLeft"`
}

// TrashPage 是 GET /library/trash 的一页。
type TrashPage struct {
	Items      []TrashedItem `json:"items"`
	TotalCount int64         `json:"totalCount"`
	NextCursor string        `json:"nextCursor,omitempty"`
	HasMore    bool          `json:"hasMore"`
}

// TrashAssets 把一批素材放进回收站。
func (s *Service) TrashAssets(ctx context.Context, userID string, rawIDs []string) (MutateResult, error) {
	ids, err := normalizeIDs(rawIDs)
	if err != nil {
		return MutateResult{}, err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return MutateResult{}, err
	}

	out := MutateResult{Updated: []string{}, Skipped: []string{}}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		states, err := q.ListAssetStatesInLibrary(ctx, dbgen.ListAssetStatesInLibraryParams{
			LibraryID: lib.ID, Ids: ids,
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if err := requireAllPresent(ids, states); err != nil {
			return err
		}

		eligible := make([]string, 0, len(states))
		for _, row := range states {
			if row.State == "active" {
				eligible = append(eligible, row.ID)
			} else {
				out.Skipped = append(out.Skipped, row.ID)
			}
		}
		if len(eligible) == 0 {
			return nil
		}
		if _, err := q.TrashAssets(ctx, dbgen.TrashAssetsParams{
			LibraryID: lib.ID, Ids: eligible, RetentionDays: AssetRetentionDays,
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}

		// 到期时间以库里的值为准，回读一次，避免客户端和 worker 看到两个时间。
		after, err := q.ListAssetStatesInLibrary(ctx, dbgen.ListAssetStatesInLibraryParams{
			LibraryID: lib.ID, Ids: eligible,
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		for _, row := range after {
			purgeAfter := ""
			if row.PurgeAfter.Valid {
				purgeAfter = formatTS(row.PurgeAfter.Time)
				out.PurgeAfter = purgeAfter
			}
			payload, err := json.Marshal(map[string]string{
				"state": "trashed", "purgeAfter": purgeAfter,
			})
			if err != nil {
				return httpkit.NewError(contract.CodeInternal, err)
			}
			if _, err := q.InsertChange(ctx, dbgen.InsertChangeParams{
				Scope: "library", ScopeID: lib.ID, Entity: "asset", EntityID: row.ID,
				Op: "delete", Payload: payload,
			}); err != nil {
				return httpkit.NewError(contract.CodeInternal, err)
			}
			out.Updated = append(out.Updated, row.ID)
		}
		return nil
	})
	if err != nil {
		return MutateResult{}, err
	}
	return out, nil
}

// RestoreAssets 把一批素材从回收站恢复到宫格。
func (s *Service) RestoreAssets(ctx context.Context, userID string, rawIDs []string) (MutateResult, error) {
	ids, err := normalizeIDs(rawIDs)
	if err != nil {
		return MutateResult{}, err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return MutateResult{}, err
	}

	out := MutateResult{Updated: []string{}, Skipped: []string{}}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		states, err := q.ListAssetStatesInLibrary(ctx, dbgen.ListAssetStatesInLibraryParams{
			LibraryID: lib.ID, Ids: ids,
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if err := requireAllPresent(ids, states); err != nil {
			return err
		}

		eligible := make([]string, 0, len(states))
		verifyByID := make(map[string]string, len(states))
		for _, row := range states {
			if row.State == "trashed" {
				eligible = append(eligible, row.ID)
				verifyByID[row.ID] = row.VerifyState
			} else {
				out.Skipped = append(out.Skipped, row.ID)
			}
		}
		if len(eligible) == 0 {
			return nil
		}
		if _, err := q.RestoreAssets(ctx, dbgen.RestoreAssetsParams{
			LibraryID: lib.ID, Ids: eligible,
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		for _, id := range eligible {
			// 恢复后客户端窗口里没有这条（它已经不在宫格里了），所以变更要带足
			// 「它在哪一天、备份到哪一步」，让客户端能直接插回分组而不必整页重拉。
			payload, err := json.Marshal(map[string]string{
				"state": "active", "verifyState": verifyByID[id],
			})
			if err != nil {
				return httpkit.NewError(contract.CodeInternal, err)
			}
			if _, err := q.InsertChange(ctx, dbgen.InsertChangeParams{
				Scope: "library", ScopeID: lib.ID, Entity: "asset", EntityID: id,
				Op: "upsert", Payload: payload,
			}); err != nil {
				return httpkit.NewError(contract.CodeInternal, err)
			}
			out.Updated = append(out.Updated, id)
		}
		return nil
	})
	if err != nil {
		return MutateResult{}, err
	}
	return out, nil
}

// PurgeAssets 立刻彻底删除（"清空回收站"）：只接受已在回收站的素材。
//
// 真正的删除交给 worker 的 `purge_asset`：顺序（分享快照 → 对象 → 行）在那里统一，
// 接口只负责入队，因此这里不碰对象存储。
func (s *Service) PurgeAssets(ctx context.Context, userID string, rawIDs []string) (MutateResult, error) {
	ids, err := normalizeIDs(rawIDs)
	if err != nil {
		return MutateResult{}, err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return MutateResult{}, err
	}
	states, err := s.q.ListAssetStatesInLibrary(ctx, dbgen.ListAssetStatesInLibraryParams{
		LibraryID: lib.ID, Ids: ids,
	})
	if err != nil {
		return MutateResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if err := requireAllPresent(ids, states); err != nil {
		return MutateResult{}, err
	}

	out := MutateResult{Updated: []string{}, Skipped: []string{}}
	for _, row := range states {
		if row.State != "trashed" {
			// 宫格里的照片要先经过回收站，不允许一步抹掉。
			out.Skipped = append(out.Skipped, row.ID)
			continue
		}
		if err := jobs.EnqueuePurge(ctx, s.q, row.ID, lib.ID); err != nil {
			return MutateResult{}, httpkit.NewError(contract.CodeInternal, err)
		}
		out.Updated = append(out.Updated, row.ID)
	}
	return out, nil
}

// Trash 处理 GET /library/trash：回收站列表（按删除时间倒序）。
func (s *Service) Trash(ctx context.Context, userID, cursor string, limit int) (TrashPage, error) {
	if limit <= 0 {
		limit = DefaultPageSize
	}
	if limit > MaxPageSize {
		limit = MaxPageSize
	}
	var beforeAt pgtype.Timestamptz
	var beforeID pgtype.Text
	if cursor != "" {
		at, id, err := decodeCursor(cursor)
		if err != nil {
			return TrashPage{}, err
		}
		beforeAt = pgtype.Timestamptz{Time: at, Valid: true}
		beforeID = pgtype.Text{String: id, Valid: true}
	}

	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return TrashPage{}, err
	}
	rows, err := s.q.ListTrashedAssetsPage(ctx, dbgen.ListTrashedAssetsPageParams{
		LibraryID: lib.ID, RowLimit: int32(limit + 1),
		BeforeTrashedAt: beforeAt, BeforeID: beforeID,
	})
	if err != nil {
		return TrashPage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	hasMore := len(rows) > limit
	if hasMore {
		rows = rows[:limit]
	}

	page := TrashPage{Items: make([]TrashedItem, 0, len(rows))}
	now := time.Now().UTC()
	for _, r := range rows {
		item := TrashedItem{
			AssetID:        r.ID,
			MediaType:      r.MediaType,
			Source:         r.Source,
			TakenDay:       r.TakenDay.Time.Format("2006-01-02"),
			DedupeTag:      r.DedupeTag,
			HashAlg:        r.HashAlg,
			VerifyState:    r.VerifyState,
			CiphertextSize: r.CiphertextSize,
			Variants:       nonNilStrings(r.Variants),
			ResourceRoles:  nonNilStrings(r.ResourceRoles),
			TrashedAt:      formatTS(r.TrashedAt.Time),
			PurgeAfter:     formatTS(r.PurgeAfter.Time),
		}
		if r.SourceDeviceID.Valid {
			item.DeviceID = r.SourceDeviceID.String
		}
		// 向上取整：还剩 12 小时也显示「还有 1 天」，不会提前显示 0。
		if left := r.PurgeAfter.Time.Sub(now); left > 0 {
			item.DaysLeft = int32((left + 24*time.Hour - time.Second) / (24 * time.Hour))
		}
		page.Items = append(page.Items, item)
	}

	usage, err := s.q.LibraryTrashedUsage(ctx, lib.ID)
	if err != nil {
		return TrashPage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	page.TotalCount = usage.AssetCount

	if hasMore && len(rows) > 0 {
		last := rows[len(rows)-1]
		page.NextCursor = encodeCursor(last.TrashedAt.Time, last.ID)
		page.HasMore = true
	}
	return page, nil
}

// requireAllPresent 校验整批 id 都属于本库；缺一个就整批拒绝（越权不静默）。
func requireAllPresent(ids []string, rows []dbgen.ListAssetStatesInLibraryRow) error {
	known := make(map[string]bool, len(rows))
	for _, row := range rows {
		known[row.ID] = true
	}
	missing := make([]string, 0, 2)
	for _, id := range ids {
		if !known[id] {
			missing = append(missing, id)
		}
	}
	if len(missing) > 0 {
		return httpkit.NewError(contract.CodeAssetNotInLibrary, errors.New("素材不在本库中")).
			WithDetails(map[string]any{"missing": missing})
	}
	return nil
}

// normalizeIDs 去空白、去重、校验格式与数量上限。
func normalizeIDs(raw []string) ([]string, error) {
	seen := make(map[string]bool, len(raw))
	out := make([]string, 0, len(raw))
	for _, id := range raw {
		if !contract.ValidID(id) {
			return nil, httpkit.NewError(contract.CodePreconditionFailed,
				fmt.Errorf("assetId 非法: %q", id))
		}
		if seen[id] {
			continue
		}
		seen[id] = true
		out = append(out, id)
	}
	if len(out) == 0 {
		return nil, httpkit.NewError(contract.CodePreconditionFailed,
			errors.New("assetIds 不能为空"))
	}
	if len(out) > MaxMutateIDs {
		return nil, httpkit.NewError(contract.CodePreconditionFailed,
			fmt.Errorf("一次最多处理 %d 张，实际 %d 张", MaxMutateIDs, len(out)))
	}
	return out, nil
}
