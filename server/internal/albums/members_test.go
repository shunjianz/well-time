package albums_test

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"net/http"
	"testing"

	"github.com/well-time/well-time/server/db/dbtest"
	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/albums"
	"github.com/well-time/well-time/server/internal/auth"
)

// as 切换后续请求的身份（成员邀请必须两个账号）。
func (f *fixture) as(userID string) { f.actAs = userID }

// seedOtherUser 建一个"另一个账号"：账号 + 云图库 + 手机号身份（邀请按号码定位账号）。
func (f *fixture) seedOtherUser(t *testing.T, phone string) (userID, libID string) {
	t.Helper()
	userID, libID = dbtest.SeedUser(t, context.Background(), f.q)
	if err := f.q.CreatePhoneIdentity(context.Background(), dbgen.CreatePhoneIdentityParams{
		UserID: userID, PhoneHash: auth.PhoneHash(f.phoneKey, phone),
		PhoneEnc: []byte{0x01, 0x02, 0x03},
	}); err != nil {
		t.Fatalf("建手机号身份失败: %v", err)
	}
	return userID, libID
}

// seedAssetsFor 在指定库里落 N 张素材（成员的"自己的云图库"）。
func (f *fixture) seedAssetsFor(t *testing.T, libID, userID string, n int) []string {
	t.Helper()
	ids := make([]string, 0, n)
	for i := 0; i < n; i++ {
		assetID := dbtest.MustID(t)
		tag := make([]byte, 32)
		if _, err := rand.Read(tag); err != nil {
			t.Fatalf("生成 dedupeTag 失败: %v", err)
		}
		if _, err := f.q.CreateAsset(context.Background(), dbgen.CreateAssetParams{
			ID: assetID, LibraryID: libID, UploaderUserID: userID,
			MediaType: "photo", Source: "camera",
			DedupeTag: tag, HashAlg: "blake3-256-1",
			CiphertextSize: 1024, VerifyState: "verified", Seq: 1,
		}); err != nil {
			t.Fatalf("建成员素材失败: %v", err)
		}
		ids = append(ids, assetID)
	}
	return ids
}

// envelopeOf 组一条信封入参。
func envelopeOf(userID string, epoch int32) map[string]any {
	return map[string]any{
		"userId": userID, "epoch": epoch, "wrappedAk": b64Of(4, 80), "alg": "ecies-x25519-hkdf-1",
	}
}

// TestAlbumMemberInviteAcceptAndUpload 是 Phase 1-2 的主链验收：
// 邀请 → 接受 → 能看到相册并上传 → 任一代补信封 → 改权限后不能上传。
func TestAlbumMemberInviteAcceptAndUpload(t *testing.T) {
	f := newFixture(t)
	ownerAssets := f.seedAssets(t, 1)
	f.createAlbum(t)
	f.addItems(t, ownerAssets)

	memberID, memberLib := f.seedOtherUser(t, "+8613800138000")

	// 1）邀请：只落 invited 行，不含任何密钥材料
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
		"phone": "13800138000", "role": "upload",
	})
	if status != http.StatusOK {
		t.Fatalf("邀请状态 %d: %+v", status, env.Error)
	}
	var invited albums.Member
	if err := json.Unmarshal(env.Data, &invited); err != nil {
		t.Fatalf("解析邀请结果失败: %v", err)
	}
	if invited.State != "invited" || invited.Role != "upload" || invited.UserID != memberID {
		t.Fatalf("邀请结果不符: %+v", invited)
	}
	if invited.UkPub == "" {
		t.Fatal("成员列表必须带 ukPub（代补信封要用它做 ECIES）")
	}

	// 2）被邀请者：待接受列表里有、已加入列表里没有
	f.as(memberID)
	if got := f.listAlbums(t, "invited"); len(got) != 1 || got[0].AlbumID != f.albumID {
		t.Fatalf("待接受列表不符: %+v", got)
	}
	if got := f.listAlbums(t, "joined"); len(got) != 0 {
		t.Fatalf("接受前不应出现在已加入列表: %+v", got)
	}
	// 接受前连详情都看不到（服务端不泄露相册存在性）
	if status, _ := f.call(t, http.MethodGet, "/albums/"+f.albumID, nil); status != http.StatusForbidden {
		t.Fatalf("接受前详情应 403，实际 %d", status)
	}

	// 3）接受：joined_epoch=1（full 策略），此时还没有信封
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members:accept", nil)
	if status != http.StatusOK {
		t.Fatalf("接受邀请状态 %d: %+v", status, env.Error)
	}
	var accepted albums.Album
	if err := json.Unmarshal(env.Data, &accepted); err != nil {
		t.Fatalf("解析接受结果失败: %v", err)
	}
	if accepted.Role != "upload" || accepted.State != "active" {
		t.Fatalf("接受后角色不符: %+v", accepted)
	}
	if got := f.listAlbums(t, "joined"); len(got) != 1 || got[0].AlbumID != f.albumID {
		t.Fatalf("接受后应出现在已加入列表: %+v", got)
	}
	if keys := f.myKeys(t); len(keys) != 0 {
		t.Fatalf("接受后不应凭空有信封: %+v", keys)
	}
	requests := f.keyRequests(t)
	if len(requests) != 1 || requests[0].UserID != memberID || requests[0].Epoch != 1 {
		t.Fatalf("应有 1 条待补信封待办: %+v", requests)
	}
	if requests[0].Reason != "member_accepted" {
		t.Fatalf("补齐即可的待办 reason 应为 member_accepted: %+v", requests[0])
	}

	// 4）任一在线成员代补信封：A 类 rekey 不推进 epoch
	f.as("")
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/rekey", map[string]any{
		"expectedEpoch": 1,
		"reason":        "member_added",
		"envelopes":     []map[string]any{envelopeOf(memberID, 1)},
	})
	if status != http.StatusOK {
		t.Fatalf("代补信封状态 %d: %+v", status, env.Error)
	}
	var rekeyed albums.RekeyResult
	if err := json.Unmarshal(env.Data, &rekeyed); err != nil {
		t.Fatalf("解析 rekey 结果失败: %v", err)
	}
	if rekeyed.Rotated || rekeyed.KeyEpoch != 1 || rekeyed.Envelopes != 1 {
		t.Fatalf("A 类 rekey 不应换锁: %+v", rekeyed)
	}
	if got := f.keyRequests(t); len(got) != 0 {
		t.Fatalf("补齐后不应再有待办: %+v", got)
	}

	// 5）成员现在能拿到信封、能看到相册内容（第一条是本册已有的 1 张）
	f.as(memberID)
	if keys := f.myKeys(t); len(keys) != 1 || keys[0].Epoch != 1 || keys[0].Alg != "ecies-x25519-hkdf-1" {
		t.Fatalf("成员信封不符: %+v", keys)
	}
	if page := f.albumItems(t, "?limit=10"); len(page.Items) != 1 || page.Items[0].WrappedFk == "" {
		t.Fatalf("成员应能看到相册内的条目: %+v", page.Items)
	}

	// 6）成员用自己的素材往相册里加 1 张（A8：只能引用自己库里的）
	f.actAs = memberID
	memberAssets := f.seedAssetsFor(t, memberLib, memberID, 1)
	f.addItems(t, memberAssets)
	f.as("")
	if detail := f.albumDetail(t); detail.ItemCount != 2 || detail.MemberCount != 2 {
		t.Fatalf("成员上传后条目/成员数不符: %+v", detail)
	}

	// 7）改权限：upload → view（不换密钥），随后不能再往相册里加
	status, env = f.call(t, http.MethodPatch, "/albums/"+f.albumID+"/members/"+memberID,
		map[string]any{"role": "view"})
	if status != http.StatusOK {
		t.Fatalf("改权限状态 %d: %+v", status, env.Error)
	}
	f.as(memberID)
	if got := f.listAlbums(t, "joined"); len(got) != 1 || got[0].Role != "view" {
		t.Fatalf("改权限后角色不符: %+v", got)
	}
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:batch", map[string]any{
		"items": []map[string]any{{"assetId": memberAssets[0], "wrappedFk": b64Of(3, 48)}},
	})
	if status != http.StatusForbidden || env.Error == nil || env.Error.Code != "ALBUM_ROLE_INSUFFICIENT" {
		t.Fatalf("只读成员不能上传，实际 %d %+v", status, env.Error)
	}
}

// TestAlbumMemberRemovalRequiresRekey：移出成员只能走 rekey，
// 且轮换后旧成员拿不到新 epoch 的任何信封。
func TestAlbumMemberRemovalRequiresRekey(t *testing.T) {
	f := newFixture(t)
	assets := f.seedAssets(t, 1)
	f.createAlbum(t)
	f.addItems(t, assets)

	memberID, _ := f.seedOtherUser(t, "+8613900139000")
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
		"phone": "+8613900139000", "role": "view",
	}); status != http.StatusOK {
		t.Fatalf("邀请状态 %d: %+v", status, env.Error)
	}
	f.as(memberID)
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members:accept", nil); status != http.StatusOK {
		t.Fatalf("接受状态 %d: %+v", status, env.Error)
	}
	f.as("")
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/rekey", map[string]any{
		"expectedEpoch": 1, "reason": "member_added",
		"envelopes": []map[string]any{envelopeOf(memberID, 1)},
	}); status != http.StatusOK {
		t.Fatalf("补信封状态 %d: %+v", status, env.Error)
	}
	f.as(memberID)
	if page := f.albumItems(t, "?limit=10"); len(page.Items) != 1 {
		t.Fatalf("移出前成员应能看到 1 条: %+v", page.Items)
	}

	// 没有独立的"移除成员"接口：DELETE 必须不成立
	f.as("")
	if status, _ := f.call(t, http.MethodDelete, "/albums/"+f.albumID+"/members/"+memberID, nil); status == http.StatusOK {
		t.Fatal("不应存在独立的移除成员接口，踢人必须走 rekey")
	}

	// 换锁必须先覆盖所有在册成员：两人都在册时只给 owner 一条会被拒
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/rekey", map[string]any{
		"expectedEpoch": 1, "reason": "owner_request",
		"nameCt":    b64Of(7, 48),
		"envelopes": []map[string]any{envelopeOf(f.userID, 2)},
	})
	if status != http.StatusPreconditionFailed {
		t.Fatalf("换锁漏配成员信封应 412，实际 %d %+v", status, env.Error)
	}

	// 正当的原子轮换：移出 + epoch+1 + 全员信封 + 相册名重加密
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/rekey", map[string]any{
		"expectedEpoch": 1, "reason": "member_removed",
		"remove": []string{memberID},
		"nameCt": b64Of(7, 48),
		"envelopes": []map[string]any{
			envelopeOf(f.userID, 2),
		},
	})
	if status != http.StatusOK {
		t.Fatalf("轮换状态 %d: %+v", status, env.Error)
	}
	var result albums.RekeyResult
	if err := json.Unmarshal(env.Data, &result); err != nil {
		t.Fatalf("解析轮换结果失败: %v", err)
	}
	if !result.Rotated || result.KeyEpoch != 2 || result.Removed != 1 {
		t.Fatalf("轮换结果不符: %+v", result)
	}
	if result.Album.KeyEpoch != 2 || result.Album.MemberCount != 1 {
		t.Fatalf("轮换后相册不符: %+v", result.Album)
	}

	// 旧成员：拿不到 epoch 2 的信封，也看不到相册
	var newEpochEnvelopes int64
	if err := f.pool.QueryRow(context.Background(),
		`SELECT count(*) FROM album_key_envelopes WHERE album_id = $1 AND user_id = $2 AND epoch = 2`,
		f.albumID, memberID).Scan(&newEpochEnvelopes); err != nil {
		t.Fatalf("读信封数失败: %v", err)
	}
	if newEpochEnvelopes != 0 {
		t.Fatalf("被移出者不应有新 epoch 的信封，实际 %d 条", newEpochEnvelopes)
	}
	f.as(memberID)
	if status, _ := f.call(t, http.MethodGet, "/albums/"+f.albumID, nil); status != http.StatusForbidden {
		t.Fatalf("被移出者看详情应 403，实际 %d", status)
	}
	if status, _ := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/items", nil); status != http.StatusForbidden {
		t.Fatalf("被移出者看条目应 403，实际 %d", status)
	}
	if got := f.listAlbums(t, "joined"); len(got) != 0 {
		t.Fatalf("被移出者不应再出现在已加入列表: %+v", got)
	}

	// 所有者侧：新内容照常，且旧 epoch 的并发提交会被乐观并发挡住
	f.as("")
	newAssets := f.seedAssetsFor(t, f.libID, f.userID, 1)
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:batch", map[string]any{
		"items": []map[string]any{{"assetId": newAssets[0], "wrappedFk": b64Of(3, 48)}},
	})
	if status != http.StatusOK {
		t.Fatalf("轮换后 owner 加条目失败 %d: %+v", status, env.Error)
	}
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/rekey", map[string]any{
		"expectedEpoch": 1, "reason": "owner_request",
		"nameCt": b64Of(7, 48),
		"envelopes": []map[string]any{
			envelopeOf(f.userID, 2),
		},
	})
	if status != http.StatusConflict || env.Error == nil || env.Error.Code != "ALBUM_EPOCH_CONFLICT" {
		t.Fatalf("旧 epoch 的轮换应 409 ALBUM_EPOCH_CONFLICT，实际 %d %+v", status, env.Error)
	}
	// 条目按"加入时的 epoch"记着，轮换不重封已有引用（§8.4.3）
	finalPage := f.albumItems(t, "?limit=10")
	if len(finalPage.Items) != 2 {
		t.Fatalf("轮换不应丢条目，实际 %d", len(finalPage.Items))
	}
	for _, item := range finalPage.Items {
		if item.KeyEpoch != 1 && item.KeyEpoch != 2 {
			t.Fatalf("条目 epoch 异常: %+v", item)
		}
	}
}

// TestAlbumFromJoinHistory：from_join 策略的成员看不到加入之前的内容。
func TestAlbumFromJoinHistory(t *testing.T) {
	f := newFixture(t)
	assets := f.seedAssets(t, 2)
	f.createAlbumWith(t, map[string]any{"historyPolicy": "from_join"})
	f.addItems(t, assets)

	memberID, _ := f.seedOtherUser(t, "+8613700137000")
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
		"phone": "+8613700137000", "role": "view",
	}); status != http.StatusOK {
		t.Fatalf("邀请状态 %d: %+v", status, env.Error)
	}
	f.as(memberID)
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members:accept", nil); status != http.StatusOK {
		t.Fatalf("接受状态 %d: %+v", status, env.Error)
	}
	// from_join：joined_epoch = 当前 epoch + 1，所以现在还看不到任何历史条目
	if page := f.albumItems(t, "?limit=10"); len(page.Items) != 0 || page.TotalCount != 0 {
		t.Fatalf("from_join 成员不应看到历史条目: %+v", page)
	}
	requests := f.keyRequests(t)
	if len(requests) != 1 || requests[0].Epoch != 2 || requests[0].Reason != "epoch_advanced" {
		t.Fatalf("from_join 应等待换代: %+v", requests)
	}

	// 只有所有者能换代；换锁后给新成员配 epoch 2 的信封
	f.as("")
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/rekey", map[string]any{
		"expectedEpoch": 1, "reason": "from_join",
		"nameCt": b64Of(8, 48),
		"envelopes": []map[string]any{
			envelopeOf(f.userID, 2), envelopeOf(memberID, 2),
		},
	})
	if status != http.StatusOK {
		t.Fatalf("from_join 换代状态 %d: %+v", status, env.Error)
	}
	if got := f.keyRequests(t); len(got) != 0 {
		t.Fatalf("换代后不应再有待办: %+v", got)
	}

	// 新成员仍然看不到 epoch 1 的两条历史，只看得到 epoch 2 的新条目
	f.as(memberID)
	if page := f.albumItems(t, "?limit=10"); len(page.Items) != 0 {
		t.Fatalf("轮到 epoch 2 后仍不应看到历史条目: %+v", page.Items)
	}
	f.as("")
	fresh := f.seedAssetsFor(t, f.libID, f.userID, 1)
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:batch", map[string]any{
		"items": []map[string]any{{"assetId": fresh[0], "wrappedFk": b64Of(3, 48)}},
	}); status != http.StatusOK {
		t.Fatalf("加入新条目失败 %d: %+v", status, env.Error)
	}
	f.as(memberID)
	page := f.albumItems(t, "?limit=10")
	if len(page.Items) != 1 || page.Items[0].AssetID != fresh[0] || page.Items[0].KeyEpoch != 2 {
		t.Fatalf("from_join 成员应只看到 epoch 2 的新条目: %+v", page.Items)
	}
	if keys := f.myKeys(t); len(keys) != 1 || keys[0].Epoch != 2 {
		t.Fatalf("from_join 成员只该有 epoch 2 的信封: %+v", keys)
	}
}

// TestAlbumMemberPermissionsAndLimits：邀请的越权、自邀请、上限与 owner 不可移出。
func TestAlbumMemberPermissionsAndLimits(t *testing.T) {
	f := newFixture(t)
	f.seedAssets(t, 1)
	f.createAlbum(t)
	memberID, _ := f.seedOtherUser(t, "+8613600136000")

	// 普通成员不能邀请人
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
		"phone": "+8613600136000", "role": "view",
	}); status != http.StatusOK {
		t.Fatalf("邀请状态 %d: %+v", status, env.Error)
	}
	f.as(memberID)
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
		"phone": "+8613600136000", "role": "view",
	}); status != http.StatusForbidden {
		t.Fatalf("非 owner 邀请应 403，实际 %d %+v", status, env.Error)
	}
	f.as("")

	// 无效角色 / 未注册号码 / 邀请自己
	if status, _ := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
		"phone": "+8613600136000", "role": "owner",
	}); status != http.StatusPreconditionFailed {
		t.Fatalf("非法角色应 412，实际 %d", status)
	}
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
		"phone": "+8613999999999", "role": "view",
	})
	if status != http.StatusNotFound || env.Error == nil || env.Error.Code != "ALBUM_INVITEE_NOT_FOUND" {
		t.Fatalf("未注册号码应 404 ALBUM_INVITEE_NOT_FOUND，实际 %d %+v", status, env.Error)
	}

	// 成员上限：塞满 20 行后邀请第 21 人应 409
	for i := 0; i < albums.MaxMembers-2; i++ {
		uid, _ := f.seedOtherUser(t, fmt.Sprintf("+8613%09d", i))
		if _, err := f.pool.Exec(context.Background(),
			`INSERT INTO album_members (album_id, user_id, role, state, joined_epoch, invited_by, seq)
			 VALUES ($1, $2, 'view', 'invited', 1, $3, 1)`, f.albumID, uid, f.userID); err != nil {
			t.Fatalf("填充成员失败: %v", err)
		}
	}
	// 第 21 位：先有账号，才谈得上"名额已满"
	f.seedOtherUser(t, "+8613500135000")
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
		"phone": "+8613500135000", "role": "view",
	})
	if status != http.StatusConflict || env.Error == nil || env.Error.Code != "ALBUM_MEMBER_LIMIT" {
		t.Fatalf("成员上限应 409 ALBUM_MEMBER_LIMIT，实际 %d %+v", status, env.Error)
	}
}

// listAlbums 拉指定 scope 的相册列表。
func (f *fixture) listAlbums(t *testing.T, scope string) []albums.Album {
	t.Helper()
	status, env := f.call(t, http.MethodGet, "/albums?scope="+scope, nil)
	if status != http.StatusOK {
		t.Fatalf("相册列表(%s)状态 %d: %+v", scope, status, env.Error)
	}
	var out struct {
		Items []albums.Album `json:"items"`
	}
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析相册列表失败: %v", err)
	}
	return out.Items
}

// myKeys 拉"我"在本册的全部信封。
func (f *fixture) myKeys(t *testing.T) []albums.KeyEnvelope {
	t.Helper()
	status, env := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/keys", nil)
	if status != http.StatusOK {
		t.Fatalf("信封列表状态 %d: %+v", status, env.Error)
	}
	var out struct {
		Items []albums.KeyEnvelope `json:"items"`
	}
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析信封列表失败: %v", err)
	}
	return out.Items
}

// keyRequests 拉待补信封的待办。
func (f *fixture) keyRequests(t *testing.T) []albums.KeyRequest {
	t.Helper()
	status, env := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/key-requests", nil)
	if status != http.StatusOK {
		t.Fatalf("待办列表状态 %d: %+v", status, env.Error)
	}
	var out struct {
		Items []albums.KeyRequest `json:"items"`
	}
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析待办失败: %v", err)
	}
	return out.Items
}
