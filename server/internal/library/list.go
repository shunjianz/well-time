// 云图库宫格分页（§7.3 #42）：键集分页 + 按天分桶 + 按来源/设备筛选。
package library

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgtype"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// ListParams 是 GET /library/assets 的查询参数。
type ListParams struct {
	// Cursor 是上一页返回的 nextCursor（不透明字符串），空表示第一页。
	Cursor string
	// Limit 为 0 时用 DefaultPageSize。
	Limit int
	// GroupBy 只接受 "" 或 "day"；"day" 时返回日分桶。
	GroupBy string
	// Sources 是来源白名单（多选），空表示不过滤。
	Sources []string
	// DeviceID 是设备筛选（本机安装标识，§6.6），空表示不过滤。
	DeviceID string
}

// AssetItem 是宫格里的一张素材。
type AssetItem struct {
	AssetID    string `json:"assetId"`
	MediaType  string `json:"mediaType"`
	Source     string `json:"source"`
	DeviceID   string `json:"deviceId,omitempty"`
	TakenAt    string `json:"takenAt,omitempty"`
	TakenDay   string `json:"takenDay"`
	Width      int32  `json:"width,omitempty"`
	Height     int32  `json:"height,omitempty"`
	DurationMS int32  `json:"durationMs,omitempty"`
	// DedupeTag 是素材稳定标识（hex），客户端据此重算 FK，换机也能解密（ADR-44）。
	DedupeTag   string `json:"dedupeTag"`
	HashAlg     string `json:"hashAlg"`
	VerifyState string `json:"verifyState"`
	// BackedUp 是"已加密备份完成"的界面口径（§8.15：只有 verified 才准删本机文件）。
	BackedUp       bool     `json:"backedUp"`
	VerifiedAt     string   `json:"verifiedAt,omitempty"`
	IsFavorite     bool     `json:"isFavorite"`
	CiphertextSize int64    `json:"ciphertextSize"`
	Variants       []string `json:"variants"`
	ResourceRoles  []string `json:"resourceRoles"`
}

// DayGroup 是一个日分桶（粘性日期头 + 每桶计数，§8.0.2）。
//
// Count 是**筛选后整天**的数量（含尚未加载的页），不是本页条数：用户看到的
// 「12 月 18 日 · 9 张」必须与筛选结果一致，否则滚动到下一天时数字会跳变。
type DayGroup struct {
	Day      string `json:"day"`
	Count    int64  `json:"count"`
	BackedUp int64  `json:"backedUp"`
	Pending  int64  `json:"pending"`
}

// Page 是宫格的一页。
type Page struct {
	Items      []AssetItem `json:"items"`
	Groups     []DayGroup  `json:"groups"`
	TotalCount int64       `json:"totalCount"`
	NextCursor string      `json:"nextCursor,omitempty"`
	HasMore    bool        `json:"hasMore"`
}

// 游标版本前缀：将来换排序键时旧游标会被识别为非法，而不是被误读成另一页位置。
const cursorVersion = "v1"

// encodeCursor 把 (排序时间, 素材 id) 编成不透明游标。
func encodeCursor(sortAt time.Time, id string) string {
	raw := fmt.Sprintf("%s|%d|%s", cursorVersion, sortAt.UTC().UnixMicro(), id)
	return base64.RawURLEncoding.EncodeToString([]byte(raw))
}

// decodeCursor 解析游标；任何格式不符都按"参数非法"拒绝，不做静默兜底。
func decodeCursor(cursor string) (time.Time, string, error) {
	bad := httpkit.NewError(contract.CodePreconditionFailed, errors.New("cursor 非法，请从第一页重新加载"))
	raw, err := base64.RawURLEncoding.DecodeString(cursor)
	if err != nil {
		return time.Time{}, "", bad
	}
	parts := strings.Split(string(raw), "|")
	if len(parts) != 3 || parts[0] != cursorVersion {
		return time.Time{}, "", bad
	}
	micros, err := strconv.ParseInt(parts[1], 10, 64)
	if err != nil {
		return time.Time{}, "", bad
	}
	if !contract.ValidID(parts[2]) {
		return time.Time{}, "", bad
	}
	return time.UnixMicro(micros).UTC(), parts[2], nil
}

// ListAssets 处理 GET /library/assets。
func (s *Service) ListAssets(ctx context.Context, userID string, p ListParams) (Page, error) {
	if p.GroupBy != "" && p.GroupBy != "day" {
		return Page{}, httpkit.NewError(contract.CodePreconditionFailed,
			fmt.Errorf("groupBy 只支持 day，实际 %q", p.GroupBy))
	}
	if err := validateSourceFilter(p.Sources); err != nil {
		return Page{}, err
	}
	if p.DeviceID != "" && !contract.ValidID(p.DeviceID) {
		return Page{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("deviceId 非法"))
	}
	limit := p.Limit
	if limit <= 0 {
		limit = DefaultPageSize
	}
	if limit > MaxPageSize {
		limit = MaxPageSize
	}

	var beforeAt pgtype.Timestamptz
	var beforeID pgtype.Text
	if p.Cursor != "" {
		at, id, err := decodeCursor(p.Cursor)
		if err != nil {
			return Page{}, err
		}
		beforeAt = pgtype.Timestamptz{Time: at, Valid: true}
		beforeID = pgtype.Text{String: id, Valid: true}
	}

	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Page{}, err
	}
	// 多取一条用于判断 hasMore；少取一条不额外查询。
	rows, err := s.q.ListLibraryAssetsPage(ctx, dbgen.ListLibraryAssetsPageParams{
		RowLimit:  int32(limit + 1),
		LibraryID: lib.ID,
		Sources:   p.Sources,
		DeviceID:  pgtype.Text{String: p.DeviceID, Valid: p.DeviceID != ""},
		BeforeAt:  beforeAt,
		BeforeID:  beforeID,
	})
	if err != nil {
		return Page{}, httpkit.NewError(contract.CodeInternal, err)
	}
	hasMore := len(rows) > limit
	if hasMore {
		rows = rows[:limit]
	}

	page := Page{Items: make([]AssetItem, 0, len(rows)), Groups: make([]DayGroup, 0, 8)}
	// 日分桶按返回顺序去重：排序是时间倒序，所以桶天然也是倒序，无需再排。
	groupIndex := make(map[string]int, 8)
	for _, r := range rows {
		item := AssetItem{
			AssetID:        r.ID,
			MediaType:      r.MediaType,
			Source:         r.Source,
			TakenDay:       r.TakenDay.Time.Format("2006-01-02"),
			VerifyState:    r.VerifyState,
			DedupeTag:      r.DedupeTag,
			HashAlg:        r.HashAlg,
			BackedUp:       r.VerifyState == "verified",
			IsFavorite:     r.IsFavorite,
			CiphertextSize: r.CiphertextSize,
			Variants:       nonNilStrings(r.Variants),
			ResourceRoles:  nonNilStrings(r.ResourceRoles),
		}
		if r.SourceDeviceID.Valid {
			item.DeviceID = r.SourceDeviceID.String
		}
		if r.TakenAt.Valid {
			item.TakenAt = formatTS(r.TakenAt.Time)
		}
		if r.Width.Valid {
			item.Width = r.Width.Int32
		}
		if r.Height.Valid {
			item.Height = r.Height.Int32
		}
		if r.DurationMs.Valid {
			item.DurationMS = r.DurationMs.Int32
		}
		if r.VerifiedAt.Valid {
			item.VerifiedAt = formatTS(r.VerifiedAt.Time)
		}
		page.Items = append(page.Items, item)

		if p.GroupBy == "day" {
			if _, ok := groupIndex[item.TakenDay]; ok {
				// 同一天只有第一批会出现桶头；计数由窗口函数给出（整天口径），无需累加。
				continue
			}
			groupIndex[item.TakenDay] = len(page.Groups)
			page.Groups = append(page.Groups, DayGroup{
				Day:      item.TakenDay,
				Count:    r.DayCount,
				BackedUp: r.DayVerified,
				Pending:  r.DayCount - r.DayVerified,
			})
		}
	}

	total, err := s.q.CountLibraryAssets(ctx, dbgen.CountLibraryAssetsParams{
		LibraryID: lib.ID,
		Sources:   p.Sources,
		DeviceID:  pgtype.Text{String: p.DeviceID, Valid: p.DeviceID != ""},
	})
	if err != nil {
		return Page{}, httpkit.NewError(contract.CodeInternal, err)
	}
	page.TotalCount = total

	if hasMore && len(rows) > 0 {
		last := rows[len(rows)-1]
		page.NextCursor = encodeCursor(last.SortAt.Time, last.ID)
		page.HasMore = true
	}
	return page, nil
}

// nonNilStrings 保证 JSON 里是 [] 而不是 null，避免客户端多一层判空。
func nonNilStrings(in []string) []string {
	if in == nil {
		return []string{}
	}
	return in
}
