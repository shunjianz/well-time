// 相册成员与 AK 轮换（§8.4.2、§8.4.3）。
//
// 三条硬规则（与架构一一对应）：
//   - **邀请不发钥匙**：邀请只在 `album_members` 落一行 `state='invited'`，不含任何密钥材料；
//   - **接受后由任一在线成员代补信封**：服务端解不开 AK，只能中转别人封装好的密文，
//     所以"补信封"是一个独立的动作（[Service.Rekey] 的 A 类），不要求邀请者在线；
//   - **踢人只能走 rekey**：没有独立的移除成员接口，移出与换锁在同一个事务里完成，
//     杜绝"人已移出、锁没换、新内容还在用旧 AK"的窗口。
package albums

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// 成员相关常量。
const (
	// MaxMembers 是单册成员上限（含待接受的邀请）。
	MaxMembers = 20
	// MaxEnvelopeBytes 是单条 AK 信封的密文上限（ECIES 信封约 104 字节，留足余量）。
	MaxEnvelopeBytes = 512
	// MaxRemovePerRekey 是一次轮换最多移出的成员数（成员上限本身只有 20）。
	MaxRemovePerRekey = MaxMembers
)

// 邀请与轮换允许的角色 / 原因。
var (
	memberRoles = map[string]bool{"view": true, "upload": true}
	// rekeyReasons 与 §8.4.3 的两类语义对应：只有 member_added 是"扩访问集合"。
	rekeyReasons = map[string]bool{
		"member_added":   true, // A 类：只补信封，不换锁
		"from_join":      true, // B 类：from_join 加入，必须推进 epoch
		"member_removed": true, // B 类：移出成员，必须换锁
		"owner_request":  true, // B 类：所有者主动换锁
	}
)

// Member 是成员列表的一行（含代补信封所需的公开身份密钥）。
type Member struct {
	UserID    string `json:"userId"`
	Role      string `json:"role"`
	State     string `json:"state"` // active | invited
	IsSelf    bool   `json:"isSelf"`
	IsOwner   bool   `json:"isOwner"`
	JoinedAt  string `json:"joinedAt,omitempty"`
	InvitedAt string `json:"invitedAt,omitempty"`
	// JoinedEpoch 是该成员"从哪个 epoch 起可见"（from_join 过滤依据）。
	JoinedEpoch int32 `json:"joinedEpoch"`
	// UkPub 是成员公开的 X25519 身份公钥；任一成员用它把 AK 封成他的信封。
	UkPub string `json:"ukPub"`
	// KeyPending 表示该成员当前还缺信封（等别人代补或等所有者换代）。
	KeyPending bool `json:"keyPending"`
}

// KeyEnvelope 是一条 AK 信封（密文，服务端不可解）。
type KeyEnvelope struct {
	Epoch     int32  `json:"epoch"`
	WrappedAk string `json:"wrappedAk"`
	Alg       string `json:"alg"`
}

// KeyRequest 是"待补信封"的一条待办。
type KeyRequest struct {
	UserID string `json:"userId"`
	Epoch  int32  `json:"epoch"`
	// Reason：member_accepted（补齐即可） / epoch_advanced（要先换代，仅所有者能做）。
	Reason string `json:"reason"`
}

// InviteInput 是邀请入参。号码是唯一能定位到账号的入口（账号 ID 不对外分发）。
type InviteInput struct {
	Phone string `json:"phone"`
	Role  string `json:"role"`
}

// EnvelopeInput 是客户端封装好的一条 AK 信封。
type EnvelopeInput struct {
	UserID    string `json:"userId"`
	Epoch     int32  `json:"epoch"`
	WrappedAk string `json:"wrappedAk"`
	Alg       string `json:"alg"`
}

// RekeyInput 是轮换入参：成员变更 + epoch + 全部信封 + 相册名重加密，一次原子提交。
type RekeyInput struct {
	ExpectedEpoch int32           `json:"expectedEpoch"`
	Reason        string          `json:"reason"`
	Remove        []string        `json:"remove"`
	NameCT        string          `json:"nameCt"`
	NameAlg       string          `json:"nameAlg"`
	Envelopes     []EnvelopeInput `json:"envelopes"`
}

// RekeyResult 是一次轮换的结果。
type RekeyResult struct {
	Album     Album `json:"album"`
	KeyEpoch  int32 `json:"keyEpoch"`
	Rotated   bool  `json:"rotated"`
	Removed   int   `json:"removed"`
	Envelopes int   `json:"envelopes"`
}

// Invite 邀请成员（owner）：只落一行 invited，不含任何密钥材料。
func (s *Service) Invite(ctx context.Context, userID, albumID string, in InviteInput) (Member, error) {
	album, err := s.owned(ctx, userID, albumID)
	if err != nil {
		return Member{}, err
	}
	role := strings.TrimSpace(in.Role)
	if !memberRoles[role] {
		return Member{}, badRequest(fmt.Sprintf("role 只支持 view / upload，实际 %q", in.Role))
	}
	phone, ok := auth.NormalizePhone(in.Phone)
	if !ok {
		return Member{}, badRequest("手机号格式不正确")
	}
	identity, err := s.q.GetIdentityByPhone(ctx, auth.PhoneHash(s.phoneKey, phone))
	if errors.Is(err, pgx.ErrNoRows) {
		return Member{}, httpkit.NewError(contract.CodeAlbumInviteeNotFound, nil)
	}
	if err != nil {
		return Member{}, httpkit.NewError(contract.CodeInternal, err)
	}
	target := identity.UserID
	if target == userID {
		return Member{}, badRequest("不能邀请自己")
	}
	targetUser, err := s.q.GetUser(ctx, target)
	if err != nil {
		return Member{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if targetUser.State != "active" {
		return Member{}, httpkit.NewError(contract.CodeAlbumInviteeNotFound, nil)
	}

	existing, err := s.q.GetAlbumMember(ctx, dbgen.GetAlbumMemberParams{AlbumID: albumID, UserID: target})
	hasRow := err == nil
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return Member{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if hasRow && existing.State == "active" {
		return Member{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("对方已经是这本相册的成员"))
	}
	if hasRow && existing.Role == "owner" {
		return Member{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("不能重复邀请创建者"))
	}

	count, err := s.q.CountAlbumMembers(ctx, albumID)
	if err != nil {
		return Member{}, httpkit.NewError(contract.CodeInternal, err)
	}
	alreadyCounted := hasRow && existing.State == "invited"
	if !alreadyCounted && count >= MaxMembers {
		return Member{}, httpkit.NewError(contract.CodeAlbumMemberLimit,
			fmt.Errorf("一本相册最多 %d 位成员（含待接受的邀请）", MaxMembers))
	}

	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Member{}, err
	}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		if err := q.InviteAlbumMember(ctx, dbgen.InviteAlbumMemberParams{
			AlbumID: albumID, UserID: target, Role: role,
			JoinedEpoch: album.KeyEpoch, InvitedBy: pgtype.Text{String: userID, Valid: true},
		}); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if _, err := q.SyncAlbumMemberCount(ctx, albumID); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		return s.emit(ctx, q, lib.ID, albumID, "upsert", map[string]any{
			"state": "active", "membersChanged": 1, "invitedUserId": target, "role": role,
		})
	})
	if err != nil {
		return Member{}, err
	}
	return Member{
		UserID: target, Role: role, State: "invited", JoinedEpoch: album.KeyEpoch,
		UkPub: encodeB64(targetUser.UkPub), InvitedAt: formatTS(time.Now().UTC()),
	}, nil
}

// Members 拉成员与待接受的邀请（任一 active 成员可见）。
func (s *Service) Members(ctx context.Context, userID, albumID string) ([]Member, error) {
	if _, err := s.Detail(ctx, userID, albumID); err != nil {
		return nil, err
	}
	rows, err := s.q.ListAlbumMembers(ctx, albumID)
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	gaps, err := s.q.ListMemberKeyGaps(ctx, albumID)
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	pending := make(map[string]bool, len(gaps))
	for _, g := range gaps {
		pending[g.UserID] = true
	}
	out := make([]Member, 0, len(rows))
	for _, r := range rows {
		m := Member{
			UserID: r.UserID, Role: r.Role, State: r.State,
			IsSelf: r.UserID == userID, IsOwner: r.Role == "owner",
			JoinedEpoch: r.JoinedEpoch, UkPub: encodeB64(r.UkPub), KeyPending: pending[r.UserID],
		}
		if r.JoinedAt.Valid {
			m.JoinedAt = formatTS(r.JoinedAt.Time)
		}
		if r.InvitedAt.Valid {
			m.InvitedAt = formatTS(r.InvitedAt.Time)
		}
		out = append(out, m)
	}
	return out, nil
}

// Accept 接受邀请：置 active 并写入真实的 joined_epoch（本函数不发钥匙）。
func (s *Service) Accept(ctx context.Context, userID, albumID string) (Album, error) {
	if !contract.ValidID(albumID) {
		return Album{}, badRequest("albumId 非法")
	}
	member, err := s.q.GetAlbumMember(ctx, dbgen.GetAlbumMemberParams{AlbumID: albumID, UserID: userID})
	if errors.Is(err, pgx.ErrNoRows) {
		return Album{}, httpkit.NewError(contract.CodeAlbumForbidden, nil)
	}
	if err != nil {
		return Album{}, httpkit.NewError(contract.CodeInternal, err)
	}
	if member.State == "active" {
		// 幂等：重复接受不报错，直接返回当前状态。
		return s.Detail(ctx, userID, albumID)
	}
	if member.State != "invited" {
		return Album{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("没有待接受的邀请"))
	}
	album, err := s.q.GetAlbum(ctx, albumID)
	if err != nil {
		return Album{}, httpkit.NewError(contract.CodeInternal, err)
	}
	// full：能看到全部历史，joined_epoch 从 1 起；from_join：只从"下一代钥匙"起可见。
	joinedEpoch := int32(1)
	if album.HistoryPolicy == "from_join" {
		joinedEpoch = album.KeyEpoch + 1
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Album{}, err
	}
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		rows, err := q.AcceptAlbumMember(ctx, dbgen.AcceptAlbumMemberParams{
			AlbumID: albumID, UserID: userID, JoinedEpoch: joinedEpoch,
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		if rows == 0 {
			return httpkit.NewError(contract.CodePreconditionFailed, errors.New("邀请已失效"))
		}
		if _, err := q.SyncAlbumMemberCount(ctx, albumID); err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		return s.emit(ctx, q, lib.ID, albumID, "upsert", map[string]any{
			"state": "active", "membersChanged": 1, "joinedEpoch": joinedEpoch,
		})
	})
	if err != nil {
		return Album{}, err
	}
	return s.Detail(ctx, userID, albumID)
}

// UpdateRole 改权限（owner）：只在 view ↔ upload 之间切换，**不换密钥**。
func (s *Service) UpdateRole(ctx context.Context, userID, albumID, targetUserID, role string) (Member, error) {
	album, err := s.owned(ctx, userID, albumID)
	if err != nil {
		return Member{}, err
	}
	_ = album
	if !contract.ValidID(targetUserID) {
		return Member{}, badRequest("userId 非法")
	}
	if !memberRoles[role] {
		return Member{}, badRequest(fmt.Sprintf("role 只支持 view / upload，实际 %q", role))
	}
	if targetUserID == userID {
		return Member{}, badRequest("不能修改自己的权限")
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Member{}, err
	}
	var rows int64
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		n, err := q.UpdateAlbumMemberRole(ctx, dbgen.UpdateAlbumMemberRoleParams{
			AlbumID: albumID, UserID: targetUserID, Role: role,
		})
		if err != nil {
			return httpkit.NewError(contract.CodeInternal, err)
		}
		rows = n
		if n == 0 {
			return nil
		}
		return s.emit(ctx, q, lib.ID, albumID, "upsert", map[string]any{
			"state": "active", "membersChanged": 1, "roleChangedUserId": targetUserID, "role": role,
		})
	})
	if err != nil {
		return Member{}, err
	}
	if rows == 0 {
		return Member{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("对方不是这本相册的成员"))
	}
	target, err := s.q.GetUser(ctx, targetUserID)
	if err != nil {
		return Member{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return Member{
		UserID: targetUserID, Role: role, State: "active",
		UkPub: encodeB64(target.UkPub), JoinedEpoch: album.KeyEpoch,
	}, nil
}

// Rekey 是**唯一**的成员变更入口（§8.4.3）。
//
// A 类（reason=member_added 且不移出任何已加入成员）：只补信封，epoch 不变，任一 active 成员可提交；
// B 类（移出已加入成员 / from_join 加入 / owner_request）：epoch+1 + 全员信封 + 相册名重加密，仅 owner。
func (s *Service) Rekey(ctx context.Context, userID, albumID string, in RekeyInput) (RekeyResult, error) {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return RekeyResult{}, err
	}
	if album.State != "active" {
		return RekeyResult{}, httpkit.NewError(contract.CodeAlbumForbidden, errors.New("相册在回收站里"))
	}
	reason := strings.TrimSpace(in.Reason)
	if !rekeyReasons[reason] {
		return RekeyResult{}, badRequest(fmt.Sprintf("reason 不受支持: %q", in.Reason))
	}
	if in.ExpectedEpoch != album.KeyEpoch {
		return RekeyResult{}, httpkit.NewError(contract.CodeAlbumEpochConflict, nil).
			WithDetails(map[string]any{"expectedEpoch": album.KeyEpoch})
	}

	members, err := s.q.ListAlbumMembers(ctx, albumID)
	if err != nil {
		return RekeyResult{}, httpkit.NewError(contract.CodeInternal, err)
	}
	byID := make(map[string]dbgen.ListAlbumMembersRow, len(members))
	for _, m := range members {
		byID[m.UserID] = m
	}
	remove, err := s.normalizeRemove(in.Remove, byID)
	if err != nil {
		return RekeyResult{}, err
	}
	removing := make(map[string]bool, len(remove))
	rotating := reason == "from_join" || reason == "owner_request"
	for _, uid := range remove {
		removing[uid] = true
		// 只有"已经拿到过钥匙"的成员被移出才需要换锁；撤掉未接受的邀请不推进 epoch。
		if byID[uid].State == "active" {
			rotating = true
		}
	}
	if rotating && album.Role != "owner" {
		return RekeyResult{}, httpkit.NewError(contract.CodeAlbumRoleInsufficient,
			errors.New("换锁只能由创建者发起"))
	}

	newEpoch := album.KeyEpoch
	nameCT := []byte(nil)
	nameAlg := "xchacha20p1305-1"
	if rotating {
		newEpoch = album.KeyEpoch + 1
		nameCT, err = decodeB64Field("nameCt", in.NameCT, MaxNameCTBytes)
		if err != nil {
			return RekeyResult{}, err
		}
		if in.NameAlg != "" {
			nameAlg = in.NameAlg
		}
		if !nameAlgs[nameAlg] {
			return RekeyResult{}, badRequest("nameAlg 不受支持: " + nameAlg)
		}
	} else if strings.TrimSpace(in.NameCT) != "" {
		// A 类只补信封：改名字要换 epoch，不能混在同一个请求里悄悄做。
		return RekeyResult{}, badRequest("只补信封的请求不能改相册名")
	}

	envelopes, err := s.normalizeEnvelopes(in.Envelopes, byID, removing, newEpoch)
	if err != nil {
		return RekeyResult{}, err
	}
	// B 类要求信封覆盖"剩下的全部 active 成员"：换锁却不能给某个成员配新钥匙，
	// 会留下"新内容已产生、他却永远解不开"的半死状态（§8.4.3）。
	if rotating {
		covered := make(map[string]bool, len(envelopes))
		for _, e := range envelopes {
			covered[e.UserID] = true
		}
		for _, m := range members {
			if m.State != "active" || removing[m.UserID] {
				continue
			}
			if !covered[m.UserID] {
				return RekeyResult{}, badRequest("换锁必须给每位在册成员各一条新信封，缺少 " + m.UserID)
			}
		}
	}

	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return RekeyResult{}, err
	}
	removed := 0
	err = pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		q := s.q.WithTx(tx)
		if rotating {
			epoch, err := q.AdvanceAlbumEpoch(ctx, dbgen.AdvanceAlbumEpochParams{
				ID: albumID, ExpectedEpoch: album.KeyEpoch, NameCt: nameCT, NameAlg: nameAlg,
			})
			if errors.Is(err, pgx.ErrNoRows) {
				return httpkit.NewError(contract.CodeAlbumEpochConflict, nil)
			}
			if err != nil {
				return httpkit.NewError(contract.CodeInternal, err)
			}
			newEpoch = epoch
		}
		if len(remove) > 0 {
			n, err := q.RemoveAlbumMembers(ctx, dbgen.RemoveAlbumMembersParams{
				AlbumID: albumID, UserIds: remove,
			})
			if err != nil {
				return httpkit.NewError(contract.CodeInternal, err)
			}
			removed = int(n)
			if _, err := q.SyncAlbumMemberCount(ctx, albumID); err != nil {
				return httpkit.NewError(contract.CodeInternal, err)
			}
		}
		for _, e := range envelopes {
			if err := q.UpsertAlbumKeyEnvelope(ctx, dbgen.UpsertAlbumKeyEnvelopeParams{
				AlbumID: albumID, UserID: e.UserID, Epoch: e.epoch,
				WrappedAk: e.wrapped, Alg: e.alg, CreatedBy: userID,
			}); err != nil {
				return httpkit.NewError(contract.CodeInternal, err)
			}
		}
		return s.emit(ctx, q, lib.ID, albumID, "upsert", map[string]any{
			"state": "active", "keyEpoch": newEpoch, "rotated": rotating,
			"envelopes": len(envelopes), "removed": removed,
		})
	})
	if err != nil {
		return RekeyResult{}, err
	}
	detail, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return RekeyResult{}, err
	}
	return RekeyResult{
		Album: detail, KeyEpoch: newEpoch, Rotated: rotating,
		Removed: removed, Envelopes: len(envelopes),
	}, nil
}

// Keys 拉"我"在该相册的全部信封（只含 epoch >= 我的 joined_epoch）。
func (s *Service) Keys(ctx context.Context, userID, albumID string) ([]KeyEnvelope, error) {
	if _, err := s.Detail(ctx, userID, albumID); err != nil {
		return nil, err
	}
	rows, err := s.q.ListAlbumKeyEnvelopesForUser(ctx, dbgen.ListAlbumKeyEnvelopesForUserParams{
		AlbumID: albumID, UserID: userID,
	})
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	out := make([]KeyEnvelope, 0, len(rows))
	for _, r := range rows {
		out = append(out, KeyEnvelope{Epoch: r.Epoch, WrappedAk: encodeB64(r.WrappedAk), Alg: r.Alg})
	}
	return out, nil
}

// KeyRequests 拉待补信封的待办（任一 active 成员都能看到，谁在线谁代劳）。
func (s *Service) KeyRequests(ctx context.Context, userID, albumID string) ([]KeyRequest, error) {
	album, err := s.Detail(ctx, userID, albumID)
	if err != nil {
		return nil, err
	}
	rows, err := s.q.ListMemberKeyGaps(ctx, albumID)
	if err != nil {
		return nil, httpkit.NewError(contract.CodeInternal, err)
	}
	out := make([]KeyRequest, 0, len(rows))
	for _, r := range rows {
		reason := "member_accepted"
		if r.Epoch > album.KeyEpoch {
			// 需要先换代（from_join 加入或漏配了新 epoch 的信封），只有所有者能处理。
			reason = "epoch_advanced"
		}
		out = append(out, KeyRequest{UserID: r.UserID, Epoch: r.Epoch, Reason: reason})
	}
	return out, nil
}

// normalizeRemove 校验移出名单：必须是这本相册的在册成员或待接受邀请，且不能是 owner。
func (s *Service) normalizeRemove(raw []string, byID map[string]dbgen.ListAlbumMembersRow) ([]string, error) {
	if len(raw) > MaxRemovePerRekey {
		return nil, badRequest(fmt.Sprintf("一次最多移出 %d 人", MaxRemovePerRekey))
	}
	seen := make(map[string]bool, len(raw))
	out := make([]string, 0, len(raw))
	for _, uid := range raw {
		uid = strings.TrimSpace(uid)
		if uid == "" || seen[uid] {
			continue
		}
		m, ok := byID[uid]
		if !ok {
			return nil, badRequest("要移出的成员不在本册里: " + uid)
		}
		if m.Role == "owner" {
			return nil, badRequest("不能移出创建者")
		}
		seen[uid] = true
		out = append(out, uid)
	}
	return out, nil
}

// envelope 是解析校验后的信封（epoch 与密文都归一化过）。
type envelope struct {
	UserID  string
	epoch   int32
	wrapped []byte
	alg     string
}

// normalizeEnvelopes 校验信封：epoch 必须是本次请求的目标 epoch，收件人必须仍在册。
func (s *Service) normalizeEnvelopes(raw []EnvelopeInput, byID map[string]dbgen.ListAlbumMembersRow,
	removing map[string]bool, targetEpoch int32) ([]envelope, error) {
	if len(raw) == 0 {
		return nil, badRequest("envelopes 不能为空")
	}
	if len(raw) > MaxMembers {
		return nil, badRequest(fmt.Sprintf("一次最多提交 %d 条信封", MaxMembers))
	}
	seen := make(map[string]bool, len(raw))
	out := make([]envelope, 0, len(raw))
	for _, e := range raw {
		uid := strings.TrimSpace(e.UserID)
		if !contract.ValidID(uid) {
			return nil, badRequest("信封的 userId 非法: " + e.UserID)
		}
		m, ok := byID[uid]
		if !ok || m.State != "active" {
			return nil, badRequest("信封的收件人不是本册的在册成员: " + uid)
		}
		if removing[uid] {
			return nil, badRequest("不能给正在被移出的成员封新信封: " + uid)
		}
		if seen[uid] {
			return nil, badRequest("同一成员只能有一条信封: " + uid)
		}
		if e.Epoch != targetEpoch {
			return nil, httpkit.NewError(contract.CodeAlbumEpochStale, nil).
				WithDetails(map[string]any{"expectedEpoch": targetEpoch})
		}
		if m.JoinedEpoch > targetEpoch {
			return nil, badRequest("该成员从 epoch " + fmt.Sprint(m.JoinedEpoch) + " 起才可见，不需要这条信封")
		}
		alg := e.Alg
		if alg == "" {
			alg = "ecies-x25519-hkdf-1"
		}
		if !akAlgs[alg] {
			return nil, badRequest("akAlg 不受支持: " + alg)
		}
		wrapped, err := decodeB64Field("wrappedAk", e.WrappedAk, MaxEnvelopeBytes)
		if err != nil {
			return nil, err
		}
		seen[uid] = true
		out = append(out, envelope{UserID: uid, epoch: e.Epoch, wrapped: wrapped, alg: alg})
	}
	return out, nil
}

// 编译期确认 pgtype 仍被本文件使用（JoinedAt/InvitedAt 的格式化在上面）。
var _ = pgtype.Timestamptz{}
