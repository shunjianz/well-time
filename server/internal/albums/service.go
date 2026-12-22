// Package albums 是相册容器与引用（§8.0、§8.0.3、§7.4）。
//
// Phase 1-1 的范围：**owner 单成员**。建册即生成 `AK_epoch` 与 owner 信封，
// `album_items` 只存"引用 + 用 AK 包裹的 FK"，因此：
//   - 删册只删引用，照片仍在云图库，`used_bytes` 一个字节不变（§8.10）；
//   - 恢复相册把引用恢复回来，但**已作废的分享链接不恢复**（撤销是单向的）；
//   - 云图库与相册的读取口径分开：相册内时间线只按 `album_items` 走。
//
// 成员的邀请/移除、`AK` 轮换与纪元信封广播在下一轮接入；本包已经按
// "成员 × epoch 一条信封" 的形状写入，后续不需要改数据形状。
package albums

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
	"github.com/well-time/well-time/server/internal/platform/ratelimit"
)

// 相册相关常量。
const (
	// DefaultPageSize 是相册列表与相册内时间线的一页条数。
	DefaultPageSize = 60
	// MaxPageSize 是单页上限。
	MaxPageSize = 200
	// MaxItemsPerBatch 是一次加入 / 移出相册的素材数上限。
	MaxItemsPerBatch = 100
	// MaxAlbumItems 是单册引用上限（保护性上限，远高于真实使用）。
	MaxAlbumItems = 20000
	// RetentionDays 是相册回收站保留天数（§8.10：相册 30 天、素材 60 天）。
	RetentionDays = 30
	// MaxNameCTBytes 是相册名密文上限（名字很短，防止被当对象存储用）。
	MaxNameCTBytes = 1024
)

// 允许的算法标识。
var (
	// nameAlgs 是相册名密文的算法（与 §5.4 的内容加密同一套）。
	nameAlgs = map[string]bool{"xchacha20p1305-1": true}
	// akAlgs 是成员信封的算法。
	//
	// `ecies-x25519-hkdf-1` 是架构口径（成员邀请轮次启用：用成员 UK 公钥封装，服务端不参与）；
	// `xchacha20p1305-lk-1` 是 owner 自封装：AK 直接用本人 LK 包裹（AAD 带 albumId/epoch/userId），
	// 只有解锁的本人能解。单成员阶段两者安全等价，等邀请上线后按 epoch 多行、按 alg 区分即可。
	akAlgs = map[string]bool{
		"ecies-x25519-hkdf-1":            true,
		"xchacha20p1305-lk-1":            true,
		"x25519-xsalsa20poly1305-seal-1": true,
	}
)

// Deps 是相册服务的依赖。
type Deps struct {
	Pool    *pgxpool.Pool
	Queries *dbgen.Queries
	// PhoneKey 是手机号 HMAC 索引键（k_phone）：邀请成员时用它把号码解析成账号。
	PhoneKey []byte
	// Limiter 是口令解锁的限流器；不注入时退回进程内计数（本地开发与测试）。
	Limiter ratelimit.Limiter
	// AuditPepper 是审计里 actor 标识的 HMAC pepper；不注入时退回裸 sha256。
	AuditPepper []byte
}

// Service 实现相册容器与引用。
type Service struct {
	pool        *pgxpool.Pool
	q           *dbgen.Queries
	phoneKey    []byte
	limiter     ratelimit.Limiter
	auditPepper []byte
}

// NewService 构造相册服务。
func NewService(d Deps) (*Service, error) {
	if d.Pool == nil || d.Queries == nil {
		return nil, errors.New("相册服务依赖不完整")
	}
	if len(d.PhoneKey) != 32 {
		return nil, errors.New("相册服务缺少 k_phone（32 字节）")
	}
	limiter := d.Limiter
	if limiter == nil {
		limiter = ratelimit.NewMemory()
	}
	return &Service{
		pool: d.Pool, q: d.Queries, phoneKey: d.PhoneKey,
		limiter: limiter, auditPepper: d.AuditPepper,
	}, nil
}

// Album 是相册的读模型（列表与详情共用）。
type Album struct {
	AlbumID    string `json:"albumId"`
	NameCT     string `json:"nameCt"`
	NameAlg    string `json:"nameAlg"`
	KeyEpoch   int32  `json:"keyEpoch"`
	History    string `json:"historyPolicy"`
	AccessMode string `json:"accessMode"`
	// Role 是调用者在本册里的角色（owner / upload / view）。
	Role string `json:"role"`
	// ItemCount 是引用条目数（不是素材数，也不占配额）。
	ItemCount   int64  `json:"itemCount"`
	MemberCount int32  `json:"memberCount"`
	CoverID     string `json:"coverAssetId,omitempty"`
	State       string `json:"state"`
	TrashedAt   string `json:"trashedAt,omitempty"`
	PurgeAfter  string `json:"purgeAfter,omitempty"`
	DaysLeft    int32  `json:"daysLeft,omitempty"`
	CreatedAt   string `json:"createdAt"`
	UpdatedAt   string `json:"updatedAt"`
	// AkWrapped / AkAlg 是调用者自己在这一 epoch 的信封（成员邀请轮次里每人各一条）。
	AkWrapped string `json:"akWrapped,omitempty"`
	AkAlg     string `json:"akAlg,omitempty"`
}

// Item 是相册内的一条（引用 + 素材读字段）。
type Item struct {
	AssetID    string   `json:"assetId"`
	AddedAt    string   `json:"addedAt"`
	KeyEpoch   int32    `json:"keyEpoch"`
	StoryID    string   `json:"storyId,omitempty"`
	WrappedFk  string   `json:"wrappedFk"`
	MediaType  string   `json:"mediaType"`
	Source     string   `json:"source"`
	DeviceID   string   `json:"deviceId,omitempty"`
	TakenAt    string   `json:"takenAt,omitempty"`
	TakenDay   string   `json:"takenDay"`
	DedupeTag  string   `json:"dedupeTag"`
	HashAlg    string   `json:"hashAlg"`
	Verify     string   `json:"verifyState"`
	BackedUp   bool     `json:"backedUp"`
	Size       int64    `json:"ciphertextSize"`
	Width      int32    `json:"width,omitempty"`
	Height     int32    `json:"height,omitempty"`
	DurationMS int32    `json:"durationMs,omitempty"`
	Variants   []string `json:"variants"`
	Roles      []string `json:"resourceRoles"`
}

// DayGroup 是相册内时间线的日分桶（口径与云图库一致）。
type DayGroup struct {
	Day   string `json:"day"`
	Count int64  `json:"count"`
}

// ItemsPage 是相册内时间线的一页。
type ItemsPage struct {
	Items      []Item     `json:"items"`
	Groups     []DayGroup `json:"groups"`
	TotalCount int64      `json:"totalCount"`
	NextCursor string     `json:"nextCursor,omitempty"`
	HasMore    bool       `json:"hasMore"`
}

// CreateInput 是建册入参（ID 由客户端生成，§7.1）。
type CreateInput struct {
	AlbumID       string `json:"albumId"`
	NameCT        string `json:"nameCt"`
	NameAlg       string `json:"nameAlg"`
	AkWrapped     string `json:"akWrapped"`
	AkAlg         string `json:"akAlg"`
	HistoryPolicy string `json:"historyPolicy"`
	AccessMode    string `json:"accessMode"`
}

// AddItem 是"加入相册"的一条：素材 ID + 用当前 AK 包裹的 FK。
type AddItem struct {
	AssetID   string `json:"assetId"`
	WrappedFk string `json:"wrappedFk"`
}

// Create 建册：相册行 + owner 成员 + owner 信封，同一事务。
func (s *Service) Create(ctx context.Context, userID string, in CreateInput) (Album, error) {
	if !contract.ValidID(in.AlbumID) {
		return Album{}, badRequest("albumId 非法")
	}
	nameCT, err := decodeB64Field("nameCt", in.NameCT, MaxNameCTBytes)
	if err != nil {
		return Album{}, err
	}
	akWrapped, err := decodeB64Field("akWrapped", in.AkWrapped, 512)
	if err != nil {
		return Album{}, err
	}
	if in.NameAlg == "" {
		in.NameAlg = "xchacha20p1305-1"
	}
	if !nameAlgs[in.NameAlg] {
		return Album{}, badRequest("nameAlg 不受支持: " + in.NameAlg)
	}
	if in.AkAlg == "" {
		in.AkAlg = "xchacha20p1305-lk-1"
	}
	if !akAlgs[in.AkAlg] {
		return Album{}, badRequest("akAlg 不受支持: " + in.AkAlg)
	}
	if in.HistoryPolicy == "" {
		in.HistoryPolicy = "full"
	}
	if in.HistoryPolicy != "full" && in.HistoryPolicy != "from_join" {
		return Album{}, badRequest("historyPolicy 只支持 full / from_join")
	}
	if in.AccessMode == "" {
		in.AccessMode = "members"
	}
	if in.AccessMode != "members" && in.AccessMode != "members_and_password" {
		return Album{}, badRequest("accessMode 只支持 members / members_and_password")
	}

	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Album{}, err
	}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		row, err := q.CreateAlbum(ctx, dbgen.CreateAlbumParams{
			ID: in.AlbumID, OwnerUserID: userID, NameCt: nameCT, NameAlg: in.NameAlg,
			KeyEpoch: 1, HistoryPolicy: in.HistoryPolicy, AccessMode: in.AccessMode, Seq: 1,
		})
		if err != nil {
			if isUniqueViolation(err) {
				return httpkit.NewError(contract.CodePreconditionFailed, errors.New("这个相册已经存在"))
			}
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if err := q.InsertAlbumMember(ctx, insertOwnerParams(row)); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if err := q.UpsertAlbumKeyEnvelope(ctx, dbgen.UpsertAlbumKeyEnvelopeParams{
			AlbumID: row.ID, UserID: userID, Epoch: 1, WrappedAk: akWrapped, Alg: in.AkAlg, CreatedBy: userID,
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		return s.emit(ctx, q, lib.ID, row.ID, "upsert", map[string]any{
			"state": "active", "albumId": row.ID, "keyEpoch": 1,
		})
	})
	if err != nil {
		return Album{}, err
	}
	return s.Detail(ctx, userID, in.AlbumID)
}

// insertOwnerParams 组 owner 成员行：joined_epoch=1，从第一纪元起可见。
func insertOwnerParams(row dbgen.Albums) dbgen.InsertAlbumMemberParams {
	return dbgen.InsertAlbumMemberParams{
		AlbumID: row.ID, UserID: row.OwnerUserID, Role: "owner", State: "active",
		JoinedEpoch: row.KeyEpoch, InvitedBy: pgtype.Text{String: row.OwnerUserID, Valid: true},
		JoinedAt: pgtype.Timestamptz{Time: time.Now(), Valid: true}, Seq: 1,
	}
}

// List 拉「我创建的 / 我加入的 / 待接受的邀请」。
func (s *Service) List(ctx context.Context, userID, scope string) ([]Album, error) {
	if scope == "" {
		scope = "created"
	}
	if scope != "created" && scope != "joined" && scope != "invited" {
		return nil, badRequest(fmt.Sprintf("scope 只支持 created / joined / invited，实际 %q", scope))
	}
	rows, err := s.q.ListAlbumsForUser(ctx, dbgen.ListAlbumsForUserParams{
		UserID: userID, Scope: scope, RowLimit: 200,
	})
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	out := make([]Album, 0, len(rows))
	if len(rows) == 0 {
		return out, nil
	}
	ids := make([]string, 0, len(rows))
	for _, row := range rows {
		ids = append(ids, row.ID)
	}
	envelopes, err := s.q.ListAlbumKeyEnvelopesForUserByAlbums(ctx, dbgen.ListAlbumKeyEnvelopesForUserByAlbumsParams{
		UserID: userID, AlbumIds: ids,
	})
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	// 同一相册取最新 epoch 的信封：旧 epoch 只用于解历史引用。
	latest := make(map[string]dbgen.AlbumKeyEnvelopes, len(envelopes))
	for _, e := range envelopes {
		if cur, ok := latest[e.AlbumID]; !ok || e.Epoch > cur.Epoch {
			latest[e.AlbumID] = e
		}
	}
	for _, row := range rows {
		item := Album{
			AlbumID: row.ID, NameCT: encodeB64(row.NameCt), NameAlg: row.NameAlg,
			KeyEpoch: row.KeyEpoch, History: row.HistoryPolicy, AccessMode: row.AccessMode,
			Role: row.MemberRole, ItemCount: row.ActiveItemCount, MemberCount: row.MemberCount,
			State: row.State, CreatedAt: formatTSP(row.CreatedAt), UpdatedAt: formatTSP(row.UpdatedAt),
		}
		if row.CoverAssetID.Valid {
			item.CoverID = row.CoverAssetID.String
		}
		if row.TrashedAt.Valid {
			item.TrashedAt = formatTS(row.TrashedAt.Time)
		}
		if row.PurgeAfter.Valid {
			item.PurgeAfter = formatTS(row.PurgeAfter.Time)
			item.DaysLeft = daysLeft(row.PurgeAfter.Time)
		}
		if e, ok := latest[row.ID]; ok {
			item.AkWrapped = encodeB64(e.WrappedAk)
			item.AkAlg = e.Alg
		}
		out = append(out, item)
	}
	return out, nil
}

// Detail 拉单册（必须是活跃成员）。
func (s *Service) Detail(ctx context.Context, userID, albumID string) (Album, error) {
	if !contract.ValidID(albumID) {
		return Album{}, badRequest("albumId 非法")
	}
	row, err := s.q.GetAlbumForMember(ctx, dbgen.GetAlbumForMemberParams{ID: albumID, UserID: userID})
	if errors.Is(err, pgx.ErrNoRows) {
		// 不区分"不存在"与"不是成员"：相册存在性不对非成员泄露。
		return Album{}, httpkit.NewError(contract.CodeAlbumForbidden, nil)
	}
	if err != nil {
		return Album{}, httpkit.NewError(contract.CodeInternal, err)
	}
	item := Album{
		AlbumID: row.ID, NameCT: encodeB64(row.NameCt), NameAlg: row.NameAlg,
		KeyEpoch: row.KeyEpoch, History: row.HistoryPolicy, AccessMode: row.AccessMode,
		Role: row.MemberRole, ItemCount: row.VisibleItemCount, MemberCount: row.MemberCount,
		State: row.State, CreatedAt: formatTSP(row.CreatedAt), UpdatedAt: formatTSP(row.UpdatedAt),
	}
	if row.CoverAssetID.Valid {
		item.CoverID = row.CoverAssetID.String
	}
	if row.TrashedAt.Valid {
		item.TrashedAt = formatTS(row.TrashedAt.Time)
	}
	if row.PurgeAfter.Valid {
		item.PurgeAfter = formatTS(row.PurgeAfter.Time)
		item.DaysLeft = daysLeft(row.PurgeAfter.Time)
	}
	envelopes, err := s.q.ListAlbumKeyEnvelopesForUser(ctx, dbgen.ListAlbumKeyEnvelopesForUserParams{
		AlbumID: albumID, UserID: userID,
	})
	if err != nil {
		return Album{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if n := len(envelopes); n > 0 {
		e := envelopes[n-1]
		item.AkWrapped = encodeB64(e.WrappedAk)
		item.AkAlg = e.Alg
	}
	return item, nil
}

// Rename 改名（名字重加密后整体替换，AK 与 epoch 不变）。
func (s *Service) Rename(ctx context.Context, userID, albumID, nameCT, nameAlg string) (Album, error) {
	album, err := s.owned(ctx, userID, albumID)
	if err != nil {
		return Album{}, err
	}
	raw, err := decodeB64Field("nameCt", nameCT, MaxNameCTBytes)
	if err != nil {
		return Album{}, err
	}
	if nameAlg == "" {
		nameAlg = "xchacha20p1305-1"
	}
	if !nameAlgs[nameAlg] {
		return Album{}, badRequest("nameAlg 不受支持: " + nameAlg)
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Album{}, err
	}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		rows, err := q.UpdateAlbumName(ctx, dbgen.UpdateAlbumNameParams{
			ID: album.AlbumID, NameCt: raw, NameAlg: nameAlg,
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if rows == 0 {
			return httpkit.NewError(contract.CodeAlbumForbidden, nil)
		}
		return s.emit(ctx, q, lib.ID, album.AlbumID, "upsert", map[string]any{"state": "active", "renamed": true})
	})
	if err != nil {
		return Album{}, err
	}
	return s.Detail(ctx, userID, albumID)
}

// AddItems 把一批素材加入相册（幂等：已在册的条目会被更新而不是重复插入）。
func (s *Service) AddItems(ctx context.Context, userID, albumID string, items []AddItem) (Added int, Skipped []string, err error) {
	album, err := s.writable(ctx, userID, albumID)
	if err != nil {
		return 0, nil, err
	}
	if len(items) == 0 {
		return 0, nil, badRequest("items 不能为空")
	}
	if len(items) > MaxItemsPerBatch {
		return 0, nil, badRequest(fmt.Sprintf("一次最多加入 %d 张，实际 %d 张", MaxItemsPerBatch, len(items)))
	}
	ids := make([]string, 0, len(items))
	wrapped := make(map[string][]byte, len(items))
	for _, item := range items {
		if !contract.ValidID(item.AssetID) {
			return 0, nil, badRequest("assetId 非法: " + item.AssetID)
		}
		raw, err := decodeB64Field("wrappedFk", item.WrappedFk, 512)
		if err != nil {
			return 0, nil, err
		}
		if _, dup := wrapped[item.AssetID]; dup {
			continue
		}
		wrapped[item.AssetID] = raw
		ids = append(ids, item.AssetID)
	}

	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return 0, nil, err
	}
	existing, err := s.q.ListLinkedAssetIDs(ctx, dbgen.ListLinkedAssetIDsParams{
		LibraryID: lib.ID, Ids: ids,
	})
	if err != nil {
		return 0, nil, httpkit.NewError(contract.CodeInternal, err)
	}
	known := make(map[string]bool, len(existing))
	for _, id := range existing {
		known[id] = true
	}
	missing := make([]string, 0, 2)
	for _, id := range ids {
		if !known[id] {
			missing = append(missing, id)
		}
	}
	if len(missing) > 0 {
		return 0, nil, httpkit.NewError(contract.CodeAssetNotInLibrary, errors.New("素材不在本库中")).
			WithDetails(map[string]any{"missing": missing})
	}

	count, err := s.q.CountActiveAlbumItems(ctx, album.AlbumID)
	if err != nil {
		return 0, nil, httpkit.NewError(contract.CodeInternal, err)
	}
	if count+int64(len(ids)) > MaxAlbumItems {
		return 0, nil, httpkit.NewError(contract.CodeAlbumItemLimit,
			fmt.Errorf("单册最多引用 %d 张", MaxAlbumItems))
	}

	added := 0
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		for _, id := range ids {
			if err := q.UpsertAlbumItem(ctx, dbgen.UpsertAlbumItemParams{
				AlbumID: album.AlbumID, AssetID: id, AddedBy: userID, WrappedFk: wrapped[id],
				KeyEpoch: album.KeyEpoch, Seq: 1,
			}); err != nil {
				return httpkit.NewError(contract.CodeInternal, err)
			}
			added++
		}
		if _, err := q.SyncAlbumItemCount(ctx, album.AlbumID); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		return s.emit(ctx, q, lib.ID, album.AlbumID, "upsert", map[string]any{
			"state": "active", "itemsChanged": added,
		})
	})
	if err != nil {
		return 0, nil, err
	}
	return added, nil, nil
}

// RemoveItems 把一批素材移出相册（只删引用，素材与对象一概不动）。
func (s *Service) RemoveItems(ctx context.Context, userID, albumID string, assetIDs []string) (Removed int, err error) {
	album, err := s.writable(ctx, userID, albumID)
	if err != nil {
		return 0, err
	}
	ids, err := normalizeIDs(assetIDs)
	if err != nil {
		return 0, err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return 0, err
	}
	var removed int64
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		n, err := q.RemoveAlbumItem(ctx, dbgen.RemoveAlbumItemParams{
			AlbumID: album.AlbumID, AssetIds: ids, RemovedBy: pgtype.Text{String: userID, Valid: true},
			RemovedReason: pgtype.Text{String: "manual", Valid: true}, Seq: 1,
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		removed = n
		if _, err := q.SyncAlbumItemCount(ctx, album.AlbumID); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		return s.emit(ctx, q, lib.ID, album.AlbumID, "upsert", map[string]any{
			"state": "active", "itemsChanged": -int(n),
		})
	})
	if err != nil {
		return 0, err
	}
	return int(removed), nil
}

// Items 拉相册内时间线（`groupBy=day` 时带日分桶）。
func (s *Service) Items(ctx context.Context, userID, albumID, cursor string, limit int, groupBy string) (ItemsPage, error) {
	return s.ItemsScoped(ctx, userID, albumID, cursor, limit, groupBy, "all", "")
}

// ItemsScoped 是按范围取条目：`all`（整册）/ `loose`（散片区）/ `story`（某个故事）。
//
// 三个范围各自翻页、各有自己的总张数；散片区与故事详情用的是同一个排序键
// （拍摄时间倒序），因此游标格式一致但互不通用。
func (s *Service) ItemsScoped(ctx context.Context, userID, albumID, cursor string, limit int, groupBy, scope, storyID string) (ItemsPage, error) {
	if groupBy != "" && groupBy != "day" {
		return ItemsPage{}, badRequest(fmt.Sprintf("groupBy 只支持 day，实际 %q", groupBy))
	}
	switch scope {
	case "":
		scope = "all"
	case "all", "loose":
	case "story":
		if !contract.ValidID(storyID) {
			return ItemsPage{}, badRequest("scope=story 时必须带合法 storyId")
		}
	default:
		return ItemsPage{}, badRequest(fmt.Sprintf("scope 只支持 all / loose / story，实际 %q", scope))
	}
	if limit <= 0 {
		limit = DefaultPageSize
	}
	if limit > MaxPageSize {
		limit = MaxPageSize
	}
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return ItemsPage{}, err
	}
	// 口令相册：条目必须先过 `X-Album-Grant`（§8.16.2 P1-15）。
	if err := s.requireGrant(ctx, userID, album); err != nil {
		return ItemsPage{}, err
	}
	var beforeAt pgtype.Timestamptz
	var beforeID pgtype.Text
	if cursor != "" {
		at, id, err := decodeCursor(cursor)
		if err != nil {
			return ItemsPage{}, err
		}
		beforeAt = pgtype.Timestamptz{Time: at, Valid: true}
		beforeID = pgtype.Text{String: id, Valid: true}
	}
	rows, err := s.q.ListAlbumItemsWithAssets(ctx, dbgen.ListAlbumItemsWithAssetsParams{
		UserID: userID, AlbumID: albumID, Scope: scope,
		StoryID:  pgtype.Text{String: storyID, Valid: scope == "story"},
		RowLimit: int32(limit + 1), BeforeAt: beforeAt, BeforeID: beforeID,
	})
	if err != nil {
		return ItemsPage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	hasMore := len(rows) > limit
	if hasMore {
		rows = rows[:limit]
	}
	page := ItemsPage{Items: make([]Item, 0, len(rows)), Groups: make([]DayGroup, 0, 8)}
	seenDay := make(map[string]bool, 8)
	for _, r := range rows {
		item := Item{
			AssetID: r.AssetID, AddedAt: formatTSP(r.AddedAt), KeyEpoch: r.KeyEpoch,
			WrappedFk: encodeB64(r.WrappedFk), MediaType: r.MediaType, Source: r.Source,
			TakenDay: r.TakenDay.Time.Format("2006-01-02"), DedupeTag: r.DedupeTag,
			HashAlg: r.HashAlg, Verify: r.VerifyState, BackedUp: r.VerifyState == "verified",
			Size: r.CiphertextSize, Variants: nonNil(r.Variants), Roles: nonNil(r.ResourceRoles),
		}
		if r.StoryID.Valid {
			item.StoryID = r.StoryID.String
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
		page.Items = append(page.Items, item)
		if groupBy == "day" && !seenDay[item.TakenDay] {
			seenDay[item.TakenDay] = true
			page.Groups = append(page.Groups, DayGroup{Day: item.TakenDay, Count: r.DayCount})
		}
	}
	// 总张数按范围各算一次：整册用相册台账（免一次聚合），散片与故事另查。
	if scope == "all" {
		page.TotalCount = album.ItemCount
	} else {
		total, err := s.q.CountAlbumItemsScoped(ctx, dbgen.CountAlbumItemsScopedParams{
			UserID: userID, AlbumID: albumID, Scope: scope,
			StoryID: pgtype.Text{String: storyID, Valid: scope == "story"},
		})
		if err != nil {
			return ItemsPage{}, httpkit.NewError(contract.CodeInternal, err)
		}
		page.TotalCount = total
	}
	if hasMore && len(rows) > 0 {
		last := rows[len(rows)-1]
		page.NextCursor = encodeCursor(last.SortAt.Time, last.AssetID)
		page.HasMore = true
	}
	return page, nil
}

// Trash 删册（进回收站）：只改状态、作废链接，引用与素材都不动。
func (s *Service) Trash(ctx context.Context, userID, albumID string) (Album, error) {
	album, err := s.owned(ctx, userID, albumID)
	if err != nil {
		return Album{}, err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Album{}, err
	}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		rows, err := q.TrashAlbum(ctx, dbgen.TrashAlbumParams{ID: album.AlbumID, RetentionDays: RetentionDays})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if rows == 0 {
			return httpkit.NewError(contract.CodeAlbumForbidden, nil)
		}
		// 删册即作废分享链接（§8.12）；恢复相册不恢复链接。
		if _, err := q.RevokeAlbumShareLinks(ctx, album.AlbumID); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		return s.emit(ctx, q, lib.ID, album.AlbumID, "delete", map[string]any{"state": "trashed"})
	})
	if err != nil {
		return Album{}, err
	}
	return s.Detail(ctx, userID, albumID)
}

// Restore 从回收站恢复（30 天内）。
func (s *Service) Restore(ctx context.Context, userID, albumID string) (Album, error) {
	album, err := s.owned(ctx, userID, albumID, true)
	if err != nil {
		return Album{}, err
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Album{}, err
	}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		rows, err := q.RestoreAlbum(ctx, album.AlbumID)
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if rows == 0 {
			return httpkit.NewError(contract.CodeAlbumForbidden, nil)
		}
		return s.emit(ctx, q, lib.ID, album.AlbumID, "upsert", map[string]any{"state": "active"})
	})
	if err != nil {
		return Album{}, err
	}
	return s.Detail(ctx, userID, albumID)
}

// Purge 立即彻底删除相册行（引用随之消失，素材仍在云图库）。
//
// 与素材一致：接口只入队，真正的删除由 worker 执行（顺序与审计集中在一处）。
func (s *Service) Purge(ctx context.Context, userID, albumID string) error {
	album, err := s.owned(ctx, userID, albumID, true)
	if err != nil {
		return err
	}
	if album.State != "trashed" {
		return httpkit.NewError(contract.CodePreconditionFailed,
			errors.New("相册要先删进回收站才能彻底删除"))
	}
	return enqueuePurgeAlbum(ctx, s.q, album.AlbumID)
}

// owned 取"我是 owner"的相册；allowTrashed 为 true 时也接受回收站里的。
func (s *Service) owned(ctx context.Context, userID, albumID string, allowTrashed ...bool) (Album, error) {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return Album{}, err
	}
	if album.Role != "owner" {
		return Album{}, httpkit.NewError(contract.CodeAlbumRoleInsufficient, errors.New("只有创建者能做这个操作"))
	}
	if album.State == "trashed" && (len(allowTrashed) == 0 || !allowTrashed[0]) {
		return Album{}, httpkit.NewError(contract.CodeAlbumForbidden, errors.New("相册在回收站里"))
	}
	return album, nil
}

// writable 取"能往里加/移出条目"的相册（owner 或 upload）。
func (s *Service) writable(ctx context.Context, userID, albumID string) (Album, error) {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return Album{}, err
	}
	if album.State != "active" {
		return Album{}, httpkit.NewError(contract.CodeAlbumForbidden, errors.New("相册在回收站里"))
	}
	if album.Role != "owner" && album.Role != "upload" {
		return Album{}, httpkit.NewError(contract.CodeAlbumRoleInsufficient, errors.New("没有修改权限"))
	}
	return album, nil
}

// libraryOf 取调用者的云图库（变更日志写在库作用域，客户端只推一个游标）。
func (s *Service) libraryOf(ctx context.Context, userID string) (dbgen.Libraries, error) {
	lib, err := s.q.GetLibraryByUser(ctx, userID)
	if errors.Is(err, pgx.ErrNoRows) {
		return dbgen.Libraries{}, httpkit.NewError(contract.CodeAuthInvalid, err)
	}
	if err != nil {
		return dbgen.Libraries{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return lib, nil
}

// emit 写一条变更日志（P0-8：所有写路径在同一事务内插入）。
//
// 作用域用 library：本轮的客户端只推一个游标，相册事件挂在同一个日志里，
// 未来的相册同步不需要新增第二个游标（`entity` 已经区分了 album / asset）。
func (s *Service) emit(ctx context.Context, q *dbgen.Queries, libraryID, albumID, op string, payload map[string]any) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	_, err = q.InsertChange(ctx, dbgen.InsertChangeParams{
		Scope: "library", ScopeID: libraryID, Entity: "album", EntityID: albumID, Op: op, Payload: raw,
	})
	if err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	return nil
}

// enqueuePurgeAlbum 把相册删除任务入队（立即到期）。
func enqueuePurgeAlbum(ctx context.Context, q *dbgen.Queries, albumID string) error {
	payload, err := json.Marshal(map[string]string{"albumId": albumID})
	if err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	_, err = q.EnqueueJob(ctx, dbgen.EnqueueJobParams{
		Kind: "purge_album", Payload: payload,
		RunAfter: pgtype.Timestamptz{Time: time.Now(), Valid: true},
	})
	if err != nil {
		return httpkit.NewError(contract.CodeInternal, err)
	}
	return nil
}

// ---- 游标（与云图库同一格式：不透明、带版本、非法即 412） ----

const cursorVersion = "v1"

func encodeCursor(sortAt time.Time, id string) string {
	raw := fmt.Sprintf("%s|%d|%s", cursorVersion, sortAt.UTC().UnixMicro(), id)
	return base64.RawURLEncoding.EncodeToString([]byte(raw))
}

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

// ---- 小工具 ----

func badRequest(message string) error {
	return httpkit.NewError(contract.CodePreconditionFailed, errors.New(message))
}

func formatTS(t time.Time) string { return t.UTC().Format(time.RFC3339) }

// formatTSP 处理可空时间戳（相册表的 created_at / updated_at 允许为空的历史数据）。
func formatTSP(t pgtype.Timestamptz) string {
	if !t.Valid {
		return ""
	}
	return formatTS(t.Time)
}

func encodeB64(raw []byte) string { return base64.StdEncoding.EncodeToString(raw) }

func decodeB64Field(field, value string, max int) ([]byte, error) {
	if value == "" {
		return nil, badRequest(field + " 不能为空")
	}
	raw, err := base64.StdEncoding.DecodeString(value)
	if err != nil {
		return nil, badRequest(field + " 不是合法 base64")
	}
	if len(raw) == 0 || len(raw) > max {
		return nil, badRequest(fmt.Sprintf("%s 长度必须在 1..%d 字节之间", field, max))
	}
	return raw, nil
}

// daysLeft 向上取整：还剩 12 小时也显示「还有 1 天」，不会提前显示 0。
func daysLeft(purgeAfter time.Time) int32 {
	left := purgeAfter.Sub(time.Now().UTC())
	if left <= 0 {
		return 0
	}
	return int32((left + 24*time.Hour - time.Second) / (24 * time.Hour))
}

func nonNil(in []string) []string {
	if in == nil {
		return []string{}
	}
	return in
}

// normalizeIDs 去重并校验格式（批量移出用）。
func normalizeIDs(raw []string) ([]string, error) {
	seen := make(map[string]bool, len(raw))
	out := make([]string, 0, len(raw))
	for _, id := range raw {
		if !contract.ValidID(id) {
			return nil, badRequest("assetId 非法: " + id)
		}
		if seen[id] {
			continue
		}
		seen[id] = true
		out = append(out, id)
	}
	if len(out) == 0 {
		return nil, badRequest("assetIds 不能为空")
	}
	if len(out) > MaxItemsPerBatch {
		return nil, badRequest(fmt.Sprintf("一次最多处理 %d 张，实际 %d 张", MaxItemsPerBatch, len(out)))
	}
	return out, nil
}

// isUniqueViolation 判断是否主键/唯一键冲突（客户端重复建册）。
func isUniqueViolation(err error) bool {
	var pgErr interface{ SQLState() string }
	if errors.As(err, &pgErr) {
		return pgErr.SQLState() == "23505"
	}
	return false
}
