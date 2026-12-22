package albums_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"testing"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/albums"
)

// callG 带 `X-Album-Grant` 发请求（口令相册的读接口都要求这个头）。
func (f *fixture) callG(t *testing.T, method, path, grant string, body any) (int, envelope) {
	t.Helper()
	var reader *bytes.Reader
	if body == nil {
		reader = bytes.NewReader(nil)
	} else {
		raw, _ := json.Marshal(body)
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, f.server.URL+"/v1"+path, reader)
	if err != nil {
		t.Fatalf("构造请求失败: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	if grant != "" {
		req.Header.Set("X-Album-Grant", grant)
	}
	resp, err := f.client.Do(req)
	if err != nil {
		t.Fatalf("请求 %s 失败: %v", path, err)
	}
	defer resp.Body.Close()
	var env envelope
	_ = json.NewDecoder(resp.Body).Decode(&env)
	return resp.StatusCode, env
}

// passwordBody 组一份口令设置入参（verifier / wrappedAk 都是纯随机占位，服务端不解读）。
func passwordBody(epoch int32) map[string]any {
	return map[string]any{
		"kdfAlg": "argon2id13-1", "kdfSalt": b64Of(11, 16),
		"kdfMem": 32768, "kdfOps": 3, "kdfPar": 1,
		"verifier": b64Of(12, 32), "wrappedAk": b64Of(13, 48),
		"alg": "xchacha20p1305-1", "epoch": epoch,
	}
}

// TestAlbumPasswordGate 是 Phase 1-4 的服务端主链验收：
// 设口令 → 没 Grant 读不到 → 错口令限流 → 正确口令 30 分钟可读 → 过期/换令牌失效 → 关闭后直接可读。
func TestAlbumPasswordGate(t *testing.T) {
	f := newFixture(t)
	ids := f.seedAssets(t, 3)
	f.createAlbum(t)
	f.addItems(t, ids)

	// 0）未设口令：直接可读
	if page := f.albumItems(t, ""); page.TotalCount != 3 {
		t.Fatalf("无口令相册应直接可读: %+v", page)
	}
	status, env := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/password", nil)
	if status != http.StatusOK {
		t.Fatalf("口令元信息状态 %d", status)
	}
	var info albums.PasswordInfo
	_ = json.Unmarshal(env.Data, &info)
	if info.Enabled {
		t.Fatalf("新相册不应有口令: %+v", info)
	}

	// 1）参数越界直接拒绝（低端机不得 OOM）
	bad := passwordBody(1)
	bad["kdfMem"] = 1024
	if status, _ := f.call(t, http.MethodPut, "/albums/"+f.albumID+"/password", bad); status != http.StatusPreconditionFailed {
		t.Fatalf("kdfMem 越界应 412，实际 %d", status)
	}
	bad = passwordBody(2)
	if status, _ := f.call(t, http.MethodPut, "/albums/"+f.albumID+"/password", bad); status != http.StatusConflict {
		t.Fatalf("epoch 不是当前纪元的信封应 409，实际 %d", status)
	}

	// 2）设置口令成功
	status, env = f.call(t, http.MethodPut, "/albums/"+f.albumID+"/password", passwordBody(1))
	if status != http.StatusOK {
		t.Fatalf("设置口令状态 %d: %+v", status, env.Error)
	}
	_ = json.Unmarshal(env.Data, &info)
	if !info.Enabled || info.KdfAlg != "argon2id13-1" || info.KdfMem != 32768 || len(info.Envelopes) != 1 {
		t.Fatalf("口令元信息不符: %+v", info)
	}
	if info.Envelopes[0].Epoch != 1 || info.Envelopes[0].WrappedAk == "" {
		t.Fatalf("应有一条当前 epoch 的信封: %+v", info.Envelopes)
	}

	// 3）成员（含所有者自己）没 Grant 读不到条目与故事
	status, env = f.callG(t, http.MethodGet, "/albums/"+f.albumID+"/items", "", nil)
	if status != http.StatusUnauthorized || env.Error == nil || env.Error.Code != "ALBUM_PASSWORD_REQUIRED" {
		t.Fatalf("缺 Grant 应 401 ALBUM_PASSWORD_REQUIRED，实际 %d %+v", status, env.Error)
	}
	if status, _ := f.callG(t, http.MethodGet, "/albums/"+f.albumID+"/stories", "", nil); status != http.StatusUnauthorized {
		t.Fatalf("故事列表缺 Grant 应 401，实际 %d", status)
	}

	// 4）正确口令解锁 → 拿到 Grant
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/password:unlock",
		map[string]any{"verifier": b64Of(12, 32)})
	if status != http.StatusOK {
		t.Fatalf("解锁状态 %d: %+v", status, env.Error)
	}
	var grant albums.AlbumGrant
	if err := json.Unmarshal(env.Data, &grant); err != nil {
		t.Fatalf("解析 Grant 失败: %v", err)
	}
	if grant.GrantToken == "" || grant.TTLSeconds != 1800 || grant.ExpiresAt == "" {
		t.Fatalf("Grant 不符（TTL 应为 30 分钟）: %+v", grant)
	}

	// 5）带 Grant 可读；故事时间线也可读
	if page := f.albumItemsGrant(t, grant.GrantToken); page.TotalCount != 3 {
		t.Fatalf("带 Grant 应能读条目: %+v", page)
	}
	if status, _ := f.callG(t, http.MethodGet, "/albums/"+f.albumID+"/stories", grant.GrantToken, nil); status != http.StatusOK {
		t.Fatalf("带 Grant 应能读故事时间线，实际 %d", status)
	}
	// 签名 URL 侧同一道闸门：缺令牌 / 令牌有效，两种结果都要一致。
	if err := f.svc.CheckGrant(context.Background(), f.userID, f.albumID, ""); err == nil {
		t.Fatal("口令相册的签名 URL 缺令牌应被拒")
	}
	if err := f.svc.CheckGrant(context.Background(), f.userID, f.albumID, grant.GrantToken); err != nil {
		t.Fatalf("口令相册的签名 URL 带有效令牌应放行: %v", err)
	}

	// 6）令牌绑定 userId：别人的 Grant 不管用
	otherID, _ := f.seedOtherUser(t, "+8613800139001")
	if _, err := f.pool.Exec(context.Background(),
		`INSERT INTO album_members (album_id, user_id, role, state, joined_epoch, invited_by, joined_at, seq)
		 VALUES ($1, $2, 'view', 'active', 1, $3, now(), 1)`, f.albumID, otherID, f.userID); err != nil {
		t.Fatalf("插入只读成员失败: %v", err)
	}
	f.as(otherID)
	if status, _ := f.callG(t, http.MethodGet, "/albums/"+f.albumID+"/items", grant.GrantToken, nil); status != http.StatusUnauthorized {
		t.Fatalf("别人的 Grant 应 401，实际 %d", status)
	}
	if status, _ := f.callG(t, http.MethodGet, "/albums/"+f.albumID+"/items", "", nil); status != http.StatusUnauthorized {
		t.Fatalf("成员没 Grant 也应 401，实际 %d", status)
	}
	f.as("")

	// 7）重新解锁即吊销旧令牌（一个成员同时只有一个口令会话）
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/password:unlock",
		map[string]any{"verifier": b64Of(12, 32)})
	if status != http.StatusOK {
		t.Fatalf("再次解锁状态 %d: %+v", status, env.Error)
	}
	var second albums.AlbumGrant
	_ = json.Unmarshal(env.Data, &second)
	if second.GrantToken == grant.GrantToken {
		t.Fatal("每次解锁都应签发新令牌")
	}
	if status, _ := f.callG(t, http.MethodGet, "/albums/"+f.albumID+"/items", grant.GrantToken, nil); status != http.StatusUnauthorized {
		t.Fatalf("旧令牌应被吊销，实际 %d", status)
	}
	if page := f.albumItemsGrant(t, second.GrantToken); page.TotalCount != 3 {
		t.Fatalf("新令牌应可读: %+v", page)
	}

	// 8）过期即失效（直接改库把 expiry 拨到过去，验证 TTL 是硬约束）
	if _, err := f.pool.Exec(context.Background(),
		`UPDATE album_grants SET expires_at = now() - interval '1 minute' WHERE album_id = $1`,
		f.albumID); err != nil {
		t.Fatalf("改过期时间失败: %v", err)
	}
	if status, _ := f.callG(t, http.MethodGet, "/albums/"+f.albumID+"/items", second.GrantToken, nil); status != http.StatusUnauthorized {
		t.Fatalf("过期令牌应 401，实际 %d", status)
	}

	// 9）错口令限流：先在窗口内逐次 422，额度用完转 429（带 retryAfterSeconds），
	//    锁定期间即使口令正确也拿不到令牌。
	wrong := 0
	locked := false
	for i := 0; i < 8; i++ {
		status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/password:unlock",
			map[string]any{"verifier": b64Of(14, 32)})
		switch status {
		case http.StatusUnprocessableEntity:
			if env.Error == nil || env.Error.Code != "ALBUM_PASSWORD_WRONG" {
				t.Fatalf("错口令应 ALBUM_PASSWORD_WRONG，实际 %+v", env.Error)
			}
			wrong++
		case http.StatusTooManyRequests:
			if env.Error == nil || env.Error.Code != "ALBUM_PASSWORD_LOCKED" {
				t.Fatalf("超额度应 ALBUM_PASSWORD_LOCKED，实际 %+v", env.Error)
			}
			locked = true
		}
		if locked {
			break
		}
	}
	if !locked || wrong == 0 || wrong > 5 {
		t.Fatalf("应连续错 %d 次后进入冷却（实际错 %d 次，locked=%v）", 5, wrong, locked)
	}
	if status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/password:unlock",
		map[string]any{"verifier": b64Of(12, 32)}); status != http.StatusTooManyRequests {
		t.Fatalf("冷却期内即使口令正确也应 429，实际 %d %+v", status, env.Error)
	}

	// 10）关闭口令：直接可读
	if status, env := f.call(t, http.MethodDelete, "/albums/"+f.albumID+"/password", nil); status != http.StatusOK {
		t.Fatalf("关闭口令状态 %d: %+v", status, env.Error)
	}
	if page := f.albumItems(t, ""); page.TotalCount != 3 {
		t.Fatalf("关闭口令后应直接可读: %+v", page)
	}
	// 签名 URL 侧也不该再要令牌（否则成员取图会莫名 401）。
	if err := f.svc.CheckGrant(context.Background(), f.userID, f.albumID, ""); err != nil {
		t.Fatalf("关闭口令后签名 URL 闸门应放行: %v", err)
	}
	status, env = f.call(t, http.MethodGet, "/albums/"+f.albumID+"/password", nil)
	_ = json.Unmarshal(env.Data, &info)
	if status != http.StatusOK || info.Enabled || len(info.Envelopes) != 0 {
		t.Fatalf("关闭后元信息应为空: %d %+v", status, info)
	}
	// 审计留痕（成功设置 / 失败 / 关闭）
	var auditCount int
	if err := f.pool.QueryRow(context.Background(),
		`SELECT count(*) FROM audit_log WHERE action LIKE 'album.password.%'`).Scan(&auditCount); err != nil {
		t.Fatalf("查审计失败: %v", err)
	}
	if auditCount < 8 {
		t.Fatalf("口令相关审计应有留痕（设置/解锁/失败/关闭），实际 %d 条", auditCount)
	}
}

// TestAlbumPasswordOwnerOnly 只有所有者能设/关口令；成员只能看元信息与解锁。
func TestAlbumPasswordOwnerOnly(t *testing.T) {
	f := newFixture(t)
	f.createAlbum(t)
	memberID, _ := f.seedOtherUser(t, "+8613800139002")
	if _, err := f.pool.Exec(context.Background(),
		`INSERT INTO album_members (album_id, user_id, role, state, joined_epoch, invited_by, joined_at, seq)
		 VALUES ($1, $2, 'upload', 'active', 1, $3, now(), 1)`, f.albumID, memberID, f.userID); err != nil {
		t.Fatalf("插入成员失败: %v", err)
	}
	if err := f.q.UpsertAlbumKeyEnvelope(context.Background(), dbgen.UpsertAlbumKeyEnvelopeParams{
		AlbumID: f.albumID, UserID: memberID, Epoch: 1,
		WrappedAk: []byte("member-envelope"), Alg: "ecies-x25519-hkdf-1", CreatedBy: f.userID,
	}); err != nil {
		t.Fatalf("建成员信封失败: %v", err)
	}

	f.as(memberID)
	if status, _ := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/password", nil); status != http.StatusOK {
		t.Fatalf("成员应能看口令元信息，实际 %d", status)
	}
	if status, _ := f.call(t, http.MethodPut, "/albums/"+f.albumID+"/password", passwordBody(1)); status != http.StatusForbidden {
		t.Fatalf("成员设口令应 403，实际 %d", status)
	}
	if status, _ := f.call(t, http.MethodDelete, "/albums/"+f.albumID+"/password", nil); status != http.StatusForbidden {
		t.Fatalf("成员关口令应 403，实际 %d", status)
	}
}

// albumItemsGrant 是带 Grant 读条目页的快捷方式。
func (f *fixture) albumItemsGrant(t *testing.T, grant string) albums.ItemsPage {
	t.Helper()
	status, env := f.callG(t, http.MethodGet, "/albums/"+f.albumID+"/items", grant, nil)
	if status != http.StatusOK {
		t.Fatalf("带 Grant 读条目状态 %d: %+v", status, env.Error)
	}
	var out albums.ItemsPage
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析条目失败: %v", err)
	}
	return out
}
