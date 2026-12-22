// 故事：相册时间线的一层分组（§7.2、§8.0.2）。
//
// 三条不变量：
//   - 新建只需要 `story_date`（默认今天）+ 可选标题，标题用相册当前 AK 加密；
//   - `album_items.story_id` 可空 —— 空即"散片区"，故事只是分组不是归属；
//   - 删故事只解散分组：条目 `story_id` 置空回到散片，照片、对象与配额一概不动。
//
// 可见性与条目同一口径：只看 `key_epoch >= joined_epoch` 的故事，
// 所以 `from_join` 成员看不到加入前的故事，轮换后旧故事也不用重封标题。
package albums

import (
	"context"
	"encoding/base64"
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

// 故事相关常量。
const (
	// StoriesPerPage 是故事时间线一页的故事数（§8.0.2：20 个故事/页）。
	StoriesPerPage = 20
	// MaxStoriesPerPage 是故事时间线单页上限。
	MaxStoriesPerPage = 50
	// StoryItemsPerPage 是故事详情一页的张数（60 张/页）。
	StoryItemsPerPage = 60
	// MaxStoriesPerAlbum 是单册故事数保护上限。
	MaxStoriesPerAlbum = 2000
	// MaxStoryTitleCTBytes 是故事标题密文上限（标题很短）。
	MaxStoryTitleCTBytes = 512
)

// Story 是故事卡（列表与详情共用；不含地点、结束时间、封面文件，§8.0.2）。
type Story struct {
	StoryID   string `json:"storyId"`
	AlbumID   string `json:"albumId"`
	StoryDate string `json:"storyDate"`
	// TitleCT 为空表示"没起名"：客户端直接按 storyDate 渲染。
	TitleCT   string `json:"titleCt,omitempty"`
	KeyEpoch  int32  `json:"keyEpoch"`
	CreatedBy string `json:"createdBy"`
	IsMine    bool   `json:"isMine"`
	// CanEdit 由服务端算好：owner 永远 true；upload 只在本人创建时为 true；view 一律 false。
	CanEdit   bool   `json:"canEdit"`
	ItemCount int64  `json:"itemCount"`
	CoverID   string `json:"coverAssetId,omitempty"`
	CreatedAt string `json:"createdAt"`
	UpdatedAt string `json:"updatedAt"`
}

// StoriesPage 是故事时间线的一页。
type StoriesPage struct {
	Stories    []Story `json:"stories"`
	TotalCount int64   `json:"totalCount"`
	NextCursor string  `json:"nextCursor,omitempty"`
	HasMore    bool    `json:"hasMore"`
}

// StoryView 是故事详情：故事卡 + 该故事的条目页（独立游标）。
type StoryView struct {
	Story Story     `json:"story"`
	Items ItemsPage `json:"items"`
}

// StoryInput 是新建故事入参（ID 客户端生成）。
type StoryInput struct {
	StoryID   string `json:"storyId"`
	StoryDate string `json:"storyDate"`
	TitleCT   string `json:"titleCt"`
}

// StoryUpdate 是改故事入参：`titleCt` 不传 = 不改，传空串 = 清空标题。
type StoryUpdate struct {
	StoryDate string  `json:"storyDate"`
	TitleCT   *string `json:"titleCt"`
}

// StoryAssign 是"条目归入 / 移出故事"：`storyId` 为空即移出（回散片）。
type StoryAssign struct {
	StoryID  string   `json:"storyId"`
	AssetIDs []string `json:"assetIds"`
}

// ListStories 拉故事时间线（story_date DESC，20 个/页）。
func (s *Service) ListStories(ctx context.Context, userID, albumID, cursor string, limit int) (StoriesPage, error) {
	if limit <= 0 {
		limit = StoriesPerPage
	}
	if limit > MaxStoriesPerPage {
		limit = MaxStoriesPerPage
	}
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return StoriesPage{}, err
	}
	if album.State != "active" {
		return StoriesPage{}, httpkit.NewError(contract.CodeAlbumForbidden, errors.New("相册在回收站里"))
	}
	// 口令相册：故事时间线同样要过 `X-Album-Grant`。
	if err := s.requireGrant(ctx, userID, album); err != nil {
		return StoriesPage{}, err
	}
	var beforeDate pgtype.Date
	var beforeID pgtype.Text
	if cursor != "" {
		date, id, err := decodeStoryCursor(cursor)
		if err != nil {
			return StoriesPage{}, err
		}
		beforeDate = pgtype.Date{Time: date, Valid: true}
		beforeID = pgtype.Text{String: id, Valid: true}
	}
	rows, err := s.q.ListStoriesForAlbum(ctx, dbgen.ListStoriesForAlbumParams{
		UserID: userID, AlbumID: albumID, BeforeDate: beforeDate, BeforeID: beforeID,
		RowLimit: int32(limit + 1),
	})
	if err != nil {
		return StoriesPage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	hasMore := len(rows) > limit
	if hasMore {
		rows = rows[:limit]
	}
	out := StoriesPage{Stories: make([]Story, 0, len(rows))}
	for _, row := range rows {
		story := Story{
			StoryID: row.ID, AlbumID: row.AlbumID, StoryDate: dateOnly(row.StoryDate),
			TitleCT: encodeB64(row.TitleCt), KeyEpoch: row.KeyEpoch, CreatedBy: row.CreatedBy,
			IsMine: row.CreatedBy == userID, CanEdit: storyEditable(album, row.CreatedBy, userID),
			ItemCount: row.ItemCount, CoverID: row.CoverAssetID,
			CreatedAt: formatTSP(row.CreatedAt), UpdatedAt: formatTSP(row.UpdatedAt),
		}
		out.Stories = append(out.Stories, story)
	}
	total, err := s.q.CountStoriesForAlbum(ctx, dbgen.CountStoriesForAlbumParams{UserID: userID, AlbumID: albumID})
	if err != nil {
		return StoriesPage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	out.TotalCount = total
	if hasMore && len(rows) > 0 {
		last := rows[len(rows)-1]
		out.NextCursor = encodeStoryCursor(last.StoryDate.Time, last.ID)
		out.HasMore = true
	}
	return out, nil
}

// CreateStory 建故事：owner 与 upload 都可以，view 不行（§7.3 #56）。
func (s *Service) CreateStory(ctx context.Context, userID, albumID string, in StoryInput) (Story, error) {
	album, err := s.writable(ctx, userID, albumID)
	if err != nil {
		return Story{}, err
	}
	if !contract.ValidID(in.StoryID) {
		return Story{}, badRequest("storyId 非法")
	}
	day, err := parseStoryDate(in.StoryDate)
	if err != nil {
		return Story{}, err
	}
	title, err := decodeStoryTitle(in.TitleCT)
	if err != nil {
		return Story{}, err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Story{}, err
	}
	count, err := s.q.CountStoriesForAlbum(ctx, dbgen.CountStoriesForAlbumParams{UserID: userID, AlbumID: albumID})
	if err != nil {
		return Story{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if count >= MaxStoriesPerAlbum {
		return Story{}, httpkit.NewError(contract.CodePreconditionFailed,
			fmt.Errorf("单册故事最多 %d 个", MaxStoriesPerAlbum))
	}

	var created dbgen.Stories
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		row, err := q.CreateStory(ctx, dbgen.CreateStoryParams{
			ID: in.StoryID, AlbumID: albumID, StoryDate: pgtype.Date{Time: day, Valid: true},
			TitleCt: title, KeyEpoch: album.KeyEpoch, NoteCt: nil, CreatedBy: userID, Seq: 1,
		})
		if err != nil {
			if isUniqueViolation(err) {
				return httpkit.NewError(contract.CodePreconditionFailed, errors.New("这个故事已经存在"))
			}
			return httpkit.NewError(contract.CodeInternal, err)
		}
		created = row
		return s.emit(ctx, q, lib.ID, albumID, "upsert", map[string]any{
			"storyId": row.ID, "storyDate": day.Format("2006-01-02"), "state": "active",
		})
	})
	if err != nil {
		return Story{}, err
	}
	return Story{
		StoryID: created.ID, AlbumID: created.AlbumID, StoryDate: dateOnly(created.StoryDate),
		TitleCT: encodeB64(created.TitleCt), KeyEpoch: created.KeyEpoch, CreatedBy: created.CreatedBy,
		IsMine: true, CanEdit: true, ItemCount: 0,
		CreatedAt: formatTSP(created.CreatedAt), UpdatedAt: formatTSP(created.UpdatedAt),
	}, nil
}

// StoryDetail 拉故事详情 + 第一页条目（60 张/页，独立游标）。
func (s *Service) StoryDetail(ctx context.Context, userID, albumID, storyID, cursor string, limit int) (StoryView, error) {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return StoryView{}, err
	}
	// 口令相册：故事详情同样要过 `X-Album-Grant`。
	if err := s.requireGrant(ctx, userID, album); err != nil {
		return StoryView{}, err
	}
	row, err := s.q.GetStoryForMember(ctx, dbgen.GetStoryForMemberParams{
		UserID: userID, ID: storyID, AlbumID: albumID,
	})
	if errors.Is(err, pgx.ErrNoRows) {
		// 不区分"没这个故事"与"你还看不到"：故事存在性不对非成员泄露。
		return StoryView{}, httpkit.NewError(contract.CodeAlbumForbidden, nil)
	}
	if err != nil {
		return StoryView{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if limit <= 0 {
		limit = StoryItemsPerPage
	}
	page, err := s.ItemsScoped(ctx, userID, albumID, cursor, limit, "day", "story", storyID)
	if err != nil {
		return StoryView{}, err
	}
	count, err := s.q.CountAlbumItemsScoped(ctx, dbgen.CountAlbumItemsScopedParams{
		UserID: userID, AlbumID: albumID, Scope: "story",
		StoryID: pgtype.Text{String: storyID, Valid: true},
	})
	if err != nil {
		return StoryView{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return StoryView{
		Story: Story{
			StoryID: row.ID, AlbumID: row.AlbumID, StoryDate: dateOnly(row.StoryDate),
			TitleCT: encodeB64(row.TitleCt), KeyEpoch: row.KeyEpoch, CreatedBy: row.CreatedBy,
			IsMine: row.CreatedBy == userID, CanEdit: storyEditable(album, row.CreatedBy, userID),
			ItemCount: count, CoverID: coverOf(page),
			CreatedAt: formatTSP(row.CreatedAt), UpdatedAt: formatTSP(row.UpdatedAt),
		},
		Items: page,
	}, nil
}

// UpdateStory 改故事：只是"日期 + 标题"，没有地点、结束时间、封面（§8.0.2）。
func (s *Service) UpdateStory(ctx context.Context, userID, albumID, storyID string, in StoryUpdate) (Story, error) {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return Story{}, err
	}
	row, err := s.requireStory(ctx, userID, albumID, storyID)
	if err != nil {
		return Story{}, err
	}
	if !storyEditable(album, row.CreatedBy, userID) {
		return Story{}, httpkit.NewError(contract.CodeAlbumRoleInsufficient,
			errors.New("只能修改自己创建的故事"))
	}
	day := row.StoryDate.Time
	if strings.TrimSpace(in.StoryDate) != "" {
		parsed, err := parseStoryDate(in.StoryDate)
		if err != nil {
			return Story{}, err
		}
		day = parsed
	}
	title := row.TitleCt
	if in.TitleCT != nil {
		decoded, err := decodeStoryTitle(*in.TitleCT)
		if err != nil {
			return Story{}, err
		}
		title = decoded
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Story{}, err
	}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		n, err := q.UpdateStoryText(ctx, dbgen.UpdateStoryTextParams{
			ID: storyID, TitleCt: title, NoteCt: row.NoteCt,
			StoryDate: pgtype.Date{Time: day, Valid: true}, KeyEpoch: row.KeyEpoch, Seq: 1,
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if n == 0 {
			return httpkit.NewError(contract.CodeAlbumForbidden, nil)
		}
		return s.emit(ctx, q, lib.ID, albumID, "upsert", map[string]any{
			"storyId": storyID, "storyDate": day.Format("2006-01-02"), "state": "active",
		})
	})
	if err != nil {
		return Story{}, err
	}
	updated, err := s.q.GetStory(ctx, storyID)
	if err != nil {
		return Story{}, httpkit.NewError(contract.CodeInternal, err)
	}
	count, err := s.q.CountAlbumItemsScoped(ctx, dbgen.CountAlbumItemsScopedParams{
		UserID: userID, AlbumID: albumID, Scope: "story",
		StoryID: pgtype.Text{String: storyID, Valid: true},
	})
	if err != nil {
		return Story{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return Story{
		StoryID: updated.ID, AlbumID: updated.AlbumID, StoryDate: dateOnly(updated.StoryDate),
		TitleCT: encodeB64(updated.TitleCt), KeyEpoch: updated.KeyEpoch, CreatedBy: updated.CreatedBy,
		IsMine: updated.CreatedBy == userID, CanEdit: storyEditable(album, updated.CreatedBy, userID),
		ItemCount: count, CreatedAt: formatTSP(updated.CreatedAt), UpdatedAt: formatTSP(updated.UpdatedAt),
	}, nil
}

// DeleteStory 删故事：只解散分组，条目回散片，照片与配额不动（§8.0.2）。
func (s *Service) DeleteStory(ctx context.Context, userID, albumID, storyID string) (int64, error) {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return 0, err
	}
	row, err := s.requireStory(ctx, userID, albumID, storyID)
	if err != nil {
		return 0, err
	}
	if !storyEditable(album, row.CreatedBy, userID) {
		return 0, httpkit.NewError(contract.CodeAlbumRoleInsufficient,
			errors.New("只能删除自己创建的故事"))
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return 0, err
	}
	var detached int64
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		n, err := q.DetachStoryItems(ctx, dbgen.DetachStoryItemsParams{
			AlbumID: albumID, StoryID: pgtype.Text{String: storyID, Valid: true},
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		detached = n
		if _, err := q.SoftDeleteStory(ctx, dbgen.SoftDeleteStoryParams{ID: storyID, Seq: 1}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		return s.emit(ctx, q, lib.ID, albumID, "delete", map[string]any{
			"storyId": storyID, "state": "removed", "detached": detached,
		})
	})
	if err != nil {
		return 0, err
	}
	return detached, nil
}

// AssignStory 把一批条目归入 / 移出故事（storyId 为空即回散片）。
//
// 权限：owner 可动任意条目；upload 只能动自己加的条目（可以放进别人建的故事），
// view 直接 403。
func (s *Service) AssignStory(ctx context.Context, userID, albumID string, in StoryAssign) (Assigned int, err error) {
	album, err := s.writable(ctx, userID, albumID)
	if err != nil {
		return 0, err
	}
	ids, err := normalizeIDs(in.AssetIDs)
	if err != nil {
		return 0, err
	}
	if len(ids) > MaxItemsPerBatch {
		return 0, badRequest(fmt.Sprintf("一次最多移动 %d 张，实际 %d 张", MaxItemsPerBatch, len(ids)))
	}
	var storyID pgtype.Text
	if strings.TrimSpace(in.StoryID) != "" {
		if _, err := s.requireStory(ctx, userID, albumID, in.StoryID); err != nil {
			return 0, err
		}
		storyID = pgtype.Text{String: in.StoryID, Valid: true}
	}
	var only pgtype.Text
	if album.Role != "owner" {
		only = pgtype.Text{String: userID, Valid: true}
	}
	assignable, err := s.q.ListAssignableAlbumItems(ctx, dbgen.ListAssignableAlbumItemsParams{
		AlbumID: albumID, AssetIds: ids, OnlyAddedBy: only,
	})
	if err != nil {
		return 0, httpkit.NewError(contract.CodeInternal, err)
	}
	allowed := make(map[string]bool, len(assignable))
	for _, id := range assignable {
		allowed[id] = true
	}
	missing := make([]string, 0, 2)
	for _, id := range ids {
		if !allowed[id] {
			missing = append(missing, id)
		}
	}
	if len(missing) > 0 {
		return 0, httpkit.NewError(contract.CodeAlbumRoleInsufficient,
			errors.New("有照片不在本册，或不是你加进来的")).WithDetails(map[string]any{"missing": missing})
	}

	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return 0, err
	}
	var moved int64
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		n, err := q.SetAlbumItemStory(ctx, dbgen.SetAlbumItemStoryParams{
			AlbumID: albumID, AssetIds: ids, StoryID: storyID, OnlyAddedBy: only,
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		moved = n
		return s.emit(ctx, q, lib.ID, albumID, "upsert", map[string]any{
			"storyId": in.StoryID, "itemsChanged": 0, "moved": moved,
		})
	})
	if err != nil {
		return 0, err
	}
	return int(moved), nil
}

// requireStory 取"我能看见的活跃故事"，不满足时与不存在同样对待。
func (s *Service) requireStory(ctx context.Context, userID, albumID, storyID string) (dbgen.GetStoryForMemberRow, error) {
	if !contract.ValidID(storyID) {
		return dbgen.GetStoryForMemberRow{}, badRequest("storyId 非法")
	}
	row, err := s.q.GetStoryForMember(ctx, dbgen.GetStoryForMemberParams{
		UserID: userID, ID: storyID, AlbumID: albumID,
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return dbgen.GetStoryForMemberRow{}, httpkit.NewError(contract.CodeAlbumForbidden, nil)
	}
	if err != nil {
		return dbgen.GetStoryForMemberRow{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return row, nil
}

// storyEditable 是"谁能改/删这个故事的文案"（§7.3 #56）：owner 任意，upload 仅自己建的。
func storyEditable(album Album, createdBy, userID string) bool {
	switch album.Role {
	case "owner":
		return true
	case "upload":
		return createdBy == userID
	default:
		return false
	}
}

// parseStoryDate 只收 `YYYY-MM-DD`；空值按今天（服务端时区，部署在 Asia/Shanghai）。
func parseStoryDate(raw string) (time.Time, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		now := time.Now()
		return time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, time.UTC), nil
	}
	day, err := time.Parse("2006-01-02", raw)
	if err != nil {
		return time.Time{}, badRequest("storyDate 必须是 YYYY-MM-DD")
	}
	if day.Year() < 1900 || day.Year() > 2100 {
		return time.Time{}, badRequest("storyDate 超出可用范围")
	}
	return day, nil
}

// decodeStoryTitle 解标题密文；空串表示"没起名"（客户端按日期渲染）。
func decodeStoryTitle(value string) ([]byte, error) {
	if strings.TrimSpace(value) == "" {
		return nil, nil
	}
	return decodeB64Field("titleCt", value, MaxStoryTitleCTBytes)
}

// dateOnly 把 date 列格式化成 `YYYY-MM-DD`。
func dateOnly(d pgtype.Date) string {
	if !d.Valid {
		return ""
	}
	return d.Time.Format("2006-01-02")
}

// coverOf 用第一页的第一张当封面（不引入"上传封面"这个字段）。
func coverOf(page ItemsPage) string {
	if len(page.Items) == 0 {
		return ""
	}
	return page.Items[0].AssetID
}

// ---- 故事游标（与条目游标分开：日期 + ID） ----

const storyCursorVersion = "s1"

func encodeStoryCursor(day time.Time, id string) string {
	raw := fmt.Sprintf("%s|%s|%s", storyCursorVersion, day.UTC().Format("2006-01-02"), id)
	return base64.RawURLEncoding.EncodeToString([]byte(raw))
}

func decodeStoryCursor(cursor string) (time.Time, string, error) {
	bad := httpkit.NewError(contract.CodePreconditionFailed, errors.New("cursor 非法，请从第一页重新加载"))
	raw, err := base64.RawURLEncoding.DecodeString(cursor)
	if err != nil {
		return time.Time{}, "", bad
	}
	parts := strings.Split(string(raw), "|")
	if len(parts) != 3 || parts[0] != storyCursorVersion {
		return time.Time{}, "", bad
	}
	day, err := time.Parse("2006-01-02", parts[1])
	if err != nil || !contract.ValidID(parts[2]) {
		return time.Time{}, "", bad
	}
	return day, parts[2], nil
}
