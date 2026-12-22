package albums_test

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/go-chi/chi/v5"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/well-time/well-time/server/db/dbtest"
	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/albums"
	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/jobs"
	"github.com/well-time/well-time/server/internal/library"
	"github.com/well-time/well-time/server/internal/platform/objectstore"
)

type fixture struct {
	pool    *pgxpool.Pool
	q       *dbgen.Queries
	svc     *albums.Service
	store   *objectstore.Local
	server  *httptest.Server
	client  *http.Client
	userID  string
	libID   string
	device  string
	runner  *jobs.Runner
	useLib  *library.Service
	albumID string
	// actAs 让同一个 fixture 以不同账号的身份发请求（成员邀请必须两个账号）。
	actAs string
	// phoneKey 是 k_phone：邀请成员时服务端用它把号码解析成账号。
	phoneKey []byte
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	pool, q := dbtest.New(t)
	userID, libID := dbtest.SeedUser(t, context.Background(), q)
	phoneKey := bytes.Repeat([]byte{9}, 32)
	svc, err := albums.NewService(albums.Deps{Pool: pool, Queries: q, PhoneKey: phoneKey})
	if err != nil {
		t.Fatalf("相册服务失败: %v", err)
	}
	libSvc, err := library.NewService(library.Deps{Pool: pool, Queries: q})
	if err != nil {
		t.Fatalf("云图库服务失败: %v", err)
	}
	local, err := objectstore.NewLocal(t.TempDir(), "http://127.0.0.1:0", bytes.Repeat([]byte{5}, 32))
	if err != nil {
		t.Fatalf("本地对象存储失败: %v", err)
	}
	f := &fixture{
		pool: pool, q: q, svc: svc, store: local, useLib: libSvc,
		userID: userID, libID: libID, device: dbtest.MustID(t), phoneKey: phoneKey,
		runner: jobs.New(pool, q, local, "test-worker"),
	}
	guard := func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			uid := f.userID
			if f.actAs != "" {
				uid = f.actAs
			}
			ctx := auth.WithPrincipal(req.Context(), auth.Principal{UserID: uid, DeviceID: f.device})
			next.ServeHTTP(w, req.WithContext(ctx))
		})
	}
	r := chi.NewRouter()
	r.Route("/v1", func(sub chi.Router) {
		albums.NewHTTP(svc, guard).Routes(sub)
		library.NewHTTP(libSvc, guard).Routes(sub)
	})
	f.server = httptest.NewServer(r)
	t.Cleanup(f.server.Close)
	f.client = f.server.Client()
	return f
}

type envelope struct {
	OK    bool            `json:"ok"`
	Data  json.RawMessage `json:"data"`
	Error *struct {
		Code string `json:"code"`
	} `json:"error"`
}

func (f *fixture) call(t *testing.T, method, path string, body any) (int, envelope) {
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
	resp, err := f.client.Do(req)
	if err != nil {
		t.Fatalf("请求 %s 失败: %v", path, err)
	}
	defer resp.Body.Close()
	var env envelope
	_ = json.NewDecoder(resp.Body).Decode(&env)
	return resp.StatusCode, env
}

// seedAssets 直接落 N 张素材（不走上传，相册只关心引用与读字段）。
func (f *fixture) seedAssets(t *testing.T, n int) []string {
	t.Helper()
	ids := make([]string, 0, n)
	for i := 0; i < n; i++ {
		id := dbtest.MustID(t)
		taken := time.Date(2026, 11, 1+i%10, 9, i%24, 0, 0, time.UTC)
		if _, err := f.q.CreateAsset(context.Background(), dbgen.CreateAssetParams{
			ID: id, LibraryID: f.libID, UploaderUserID: f.userID,
			MediaType: "photo", Source: "camera",
			SourceDeviceID: pgtype.Text{String: f.device, Valid: true},
			TakenAt:        pgtype.Timestamptz{Time: taken, Valid: true},
			DedupeTag:      []byte(fmt.Sprintf("%032d", i)), HashAlg: contract.HashAlgBLAKE3256,
			TakenTzOffset: pgtype.Int4{Int32: 480, Valid: true},
			// 每张 1 KB：20 张 = 20480 字节，用于验证"删相册不动配额"
			CiphertextSize: 1024, VerifyState: "verified", Seq: 1,
		}); err != nil {
			t.Fatalf("建素材失败: %v", err)
		}
		ids = append(ids, id)
	}
	if _, err := f.pool.Exec(context.Background(),
		`UPDATE libraries SET asset_count = $2, used_bytes = $3 WHERE id = $1`,
		f.libID, int32(n), int64(n)*1024); err != nil {
		t.Fatalf("对齐库台账失败: %v", err)
	}
	return ids
}

func b64Of(seed byte, length int) string {
	return base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{seed}, length))
}

// createAlbum 建册并返回详情。
func (f *fixture) createAlbum(t *testing.T) albums.Album {
	t.Helper()
	return f.createAlbumWith(t, nil)
}

// createAlbumWith 建册并允许覆盖入参（如 historyPolicy）。
func (f *fixture) createAlbumWith(t *testing.T, extra map[string]any) albums.Album {
	t.Helper()
	f.albumID = dbtest.MustID(t)
	body := map[string]any{
		"albumId":   f.albumID,
		"nameCt":    b64Of(1, 48),
		"nameAlg":   "xchacha20p1305-1",
		"akWrapped": b64Of(2, 80),
		"akAlg":     "x25519-xsalsa20poly1305-seal-1",
	}
	for k, v := range extra {
		body[k] = v
	}
	status, env := f.call(t, http.MethodPost, "/albums", body)
	if status != http.StatusOK {
		t.Fatalf("建册状态 %d: %+v", status, env.Error)
	}
	var out albums.Album
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析相册失败: %v", err)
	}
	return out
}

func (f *fixture) addItems(t *testing.T, ids []string) {
	t.Helper()
	items := make([]map[string]any, 0, len(ids))
	for _, id := range ids {
		items = append(items, map[string]any{"assetId": id, "wrappedFk": b64Of(3, 48)})
	}
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:batch", map[string]any{"items": items})
	if status != http.StatusOK {
		t.Fatalf("加入相册状态 %d: %+v", status, env.Error)
	}
	var res struct {
		Added int `json:"added"`
	}
	_ = json.Unmarshal(env.Data, &res)
	if res.Added != len(ids) {
		t.Fatalf("应加入 %d 张，实际 %d", len(ids), res.Added)
	}
}

func (f *fixture) usedBytes(t *testing.T) int64 {
	t.Helper()
	status, env := f.call(t, http.MethodGet, "/library/usage", nil)
	if status != http.StatusOK {
		t.Fatalf("用量状态 %d", status)
	}
	var out library.Usage
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析用量失败: %v", err)
	}
	return out.UsedBytes
}

func (f *fixture) albumDetail(t *testing.T) albums.Album {
	t.Helper()
	status, env := f.call(t, http.MethodGet, "/albums/"+f.albumID, nil)
	if status != http.StatusOK {
		t.Fatalf("相册详情状态 %d: %+v", status, env.Error)
	}
	var out albums.Album
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析相册失败: %v", err)
	}
	return out
}

func (f *fixture) albumItems(t *testing.T, query string) albums.ItemsPage {
	t.Helper()
	status, env := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/items"+query, nil)
	if status != http.StatusOK {
		t.Fatalf("相册时间线状态 %d: %+v", status, env.Error)
	}
	var out albums.ItemsPage
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析时间线失败: %v", err)
	}
	return out
}

// TestAlbumLifecycle 是 Phase 1-1 的核心验收：
// 建册 → 加入 20 张 → 删册（照片与用量不变）→ 30 天内恢复（引用回来）。
func TestAlbumLifecycle(t *testing.T) {
	f := newFixture(t)
	ids := f.seedAssets(t, 20)
	before := f.usedBytes(t)

	created := f.createAlbum(t)
	if created.Role != "owner" || created.KeyEpoch != 1 || created.ItemCount != 0 {
		t.Fatalf("建册返回不符: %+v", created)
	}
	if created.AkWrapped == "" || created.AkAlg == "" {
		t.Fatal("建册应返回 owner 自己的 AK 信封")
	}

	f.addItems(t, ids)
	detail := f.albumDetail(t)
	if detail.ItemCount != 20 || detail.MemberCount != 1 || detail.Role != "owner" {
		t.Fatalf("加入后相册不符: %+v", detail)
	}
	page := f.albumItems(t, "?groupBy=day&limit=10")
	if len(page.Items) != 10 || !page.HasMore || page.TotalCount != 20 {
		t.Fatalf("时间线第一页不符: %d 项 hasMore=%v total=%d", len(page.Items), page.HasMore, page.TotalCount)
	}
	if len(page.Groups) == 0 || page.Groups[0].Count <= 0 {
		t.Fatalf("应有日分桶: %+v", page.Groups)
	}
	if f.usedBytes(t) != before {
		t.Fatalf("加入相册不应改变配额: %d → %d", before, f.usedBytes(t))
	}

	// 删册：相册进回收站，照片与配额一个字节不动
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/trash", nil)
	if status != http.StatusOK {
		t.Fatalf("删册状态 %d: %+v", status, env.Error)
	}
	trashed := f.albumDetail(t)
	if trashed.State != "trashed" || trashed.DaysLeft < albums.RetentionDays-1 {
		t.Fatalf("回收站信息不符: %+v", trashed)
	}
	if f.usedBytes(t) != before {
		t.Fatalf("删相册不应释放配额（相册不计配额）: %d → %d", before, f.usedBytes(t))
	}
	// 云图库仍然能看到这 20 张
	status, env = f.call(t, http.MethodGet, "/library/assets?limit=100", nil)
	if status != http.StatusOK {
		t.Fatalf("云图库状态 %d", status)
	}
	var list library.Page
	if err := json.Unmarshal(env.Data, &list); err != nil {
		t.Fatalf("解析云图库失败: %v", err)
	}
	if list.TotalCount != 20 {
		t.Fatalf("删相册后云图库应仍是 20 张，实际 %d", list.TotalCount)
	}
	// 相册列表不再出现（回收站里的册子不混进"我创建的"）
	status, env = f.call(t, http.MethodGet, "/albums?scope=created", nil)
	if status != http.StatusOK {
		t.Fatalf("相册列表状态 %d", status)
	}
	var albumsList struct {
		Items []albums.Album `json:"items"`
	}
	_ = json.Unmarshal(env.Data, &albumsList)
	if len(albumsList.Items) != 0 {
		t.Fatalf("回收站里的相册不应出现在列表: %+v", albumsList.Items)
	}

	// 30 天内恢复：引用回来（原本就没删，因此恢复即完整可见）
	status, env = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/restore", nil)
	if status != http.StatusOK {
		t.Fatalf("恢复状态 %d: %+v", status, env.Error)
	}
	restored := f.albumDetail(t)
	if restored.State != "active" || restored.ItemCount != 20 {
		t.Fatalf("恢复后相册不符: %+v", restored)
	}
	if got := f.albumItems(t, "?limit=100"); len(got.Items) != 20 {
		t.Fatalf("恢复后应有 20 条引用，实际 %d", len(got.Items))
	}
	if f.usedBytes(t) != before {
		t.Fatalf("恢复不应改变配额: %d → %d", before, f.usedBytes(t))
	}
}

// TestAlbumTrashRevokesShareLinks：删册作废链接，恢复不恢复链接（撤销是单向的）。
func TestAlbumTrashRevokesShareLinks(t *testing.T) {
	f := newFixture(t)
	f.seedAssets(t, 1)
	f.createAlbum(t)

	linkID := dbtest.MustID(t)
	if _, err := f.q.CreateShareLink(context.Background(), dbgen.CreateShareLinkParams{
		ID: linkID, AlbumID: f.albumID, CreatedBy: f.userID,
		SnapshotItemCount: 0, SnapshotBytes: 0,
		ExpiresAt: pgtype.Timestamptz{Time: time.Now().Add(7 * 24 * time.Hour), Valid: true},
		Seq:       1,
	}); err != nil {
		t.Fatalf("建分享链接失败: %v", err)
	}

	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/trash", nil); status != http.StatusOK {
		t.Fatalf("删册失败 %d: %+v", status, env.Error)
	}
	link, err := f.q.GetShareLink(context.Background(), linkID)
	if err != nil {
		t.Fatalf("读分享链接失败: %v", err)
	}
	if link.State != "revoked" {
		t.Fatalf("删册应作废分享链接，实际 %s", link.State)
	}

	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/restore", nil); status != http.StatusOK {
		t.Fatalf("恢复失败 %d: %+v", status, env.Error)
	}
	if link, _ = f.q.GetShareLink(context.Background(), linkID); link.State != "revoked" {
		t.Fatalf("恢复相册不应恢复已作废的链接，实际 %s", link.State)
	}
}

// TestAlbumPurgeKeepsAssets：彻底删册只删相册行与引用，素材与配额不受影响。
func TestAlbumPurgeKeepsAssets(t *testing.T) {
	f := newFixture(t)
	ids := f.seedAssets(t, 3)
	before := f.usedBytes(t)
	f.createAlbum(t)
	f.addItems(t, ids)

	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/trash", nil); status != http.StatusOK {
		t.Fatalf("删册失败 %d: %+v", status, env.Error)
	}
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/purge", nil); status != http.StatusOK {
		t.Fatalf("清空失败 %d: %+v", status, env.Error)
	}
	if _, err := f.runner.RunBatch(context.Background(), 10); err != nil {
		t.Fatalf("worker 执行失败: %v", err)
	}
	if _, err := f.q.GetAlbum(context.Background(), f.albumID); err == nil {
		t.Fatal("彻底删除后相册行仍在")
	}
	count, err := f.q.CountActiveAssets(context.Background(), f.libID)
	if err != nil || count != 3 {
		t.Fatalf("素材不应受影响: %d (%v)", count, err)
	}
	if f.usedBytes(t) != before {
		t.Fatalf("彻底删册不应释放配额: %d → %d", before, f.usedBytes(t))
	}
}

// TestAlbumRetentionPurge：30 天到期后由 worker 定时扫描清掉。
func TestAlbumRetentionPurge(t *testing.T) {
	f := newFixture(t)
	f.seedAssets(t, 1)
	f.createAlbum(t)
	if status, _ := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/trash", nil); status != http.StatusOK {
		t.Fatalf("删册失败: %d", status)
	}
	if _, err := f.pool.Exec(context.Background(),
		`UPDATE albums SET purge_after = now() - interval '1 minute' WHERE id = $1`, f.albumID); err != nil {
		t.Fatalf("拨时间失败: %v", err)
	}
	n, err := f.runner.EnqueueDueAlbumPurges(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("应入队 1 个到期相册，实际 %d err=%v", n, err)
	}
	if _, err := f.runner.RunBatch(context.Background(), 10); err != nil {
		t.Fatalf("worker 执行失败: %v", err)
	}
	if _, err := f.q.GetAlbum(context.Background(), f.albumID); err == nil {
		t.Fatal("到期相册应被彻底删除")
	}
}

// TestAlbumAccessAndValidation：越权与入参口径。
func TestAlbumAccessAndValidation(t *testing.T) {
	f := newFixture(t)
	ids := f.seedAssets(t, 2)
	f.createAlbum(t)

	// 空 items / 非法 assetId / 别人的素材
	if status, _ := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:batch", map[string]any{"items": []any{}}); status != http.StatusPreconditionFailed {
		t.Fatalf("空 items 应 412，实际 %d", status)
	}
	if status, _ := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:batch", map[string]any{
		"items": []map[string]any{{"assetId": "bad id", "wrappedFk": b64Of(3, 48)}},
	}); status != http.StatusPreconditionFailed {
		t.Fatalf("非法 ID 应 412，实际 %d", status)
	}
	// 缺 wrappedFk：客户端没解锁就不该能加册
	if status, _ := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:batch", map[string]any{
		"items": []map[string]any{{"assetId": ids[0]}},
	}); status != http.StatusPreconditionFailed {
		t.Fatalf("缺 wrappedFk 应 412，实际 %d", status)
	}
	// 别人的素材（不存在于我的库）
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:batch", map[string]any{
		"items": []map[string]any{{"assetId": dbtest.MustID(t), "wrappedFk": b64Of(3, 48)}},
	})
	if status != http.StatusForbidden || env.Error == nil || env.Error.Code != "ASSET_NOT_IN_LIBRARY" {
		t.Fatalf("越权素材应 403 ASSET_NOT_IN_LIBRARY，实际 %d %+v", status, env.Error)
	}

	// 不是成员：相册存在性不泄露（403 ALBUM_FORBIDDEN）
	if _, err := f.pool.Exec(context.Background(),
		`DELETE FROM album_members WHERE album_id = $1`, f.albumID); err != nil {
		t.Fatalf("移除成员失败: %v", err)
	}
	status, env = f.call(t, http.MethodGet, "/albums/"+f.albumID, nil)
	if status != http.StatusForbidden || env.Error == nil || env.Error.Code != "ALBUM_FORBIDDEN" {
		t.Fatalf("非成员应 403 ALBUM_FORBIDDEN，实际 %d %+v", status, env.Error)
	}

	// 非法 scope
	if status, _ := f.call(t, http.MethodGet, "/albums?scope=all", nil); status != http.StatusPreconditionFailed {
		t.Fatalf("非法 scope 应 412，实际 %d", status)
	}
}

// TestAlbumItemsPagination：相册内时间线游标分页不重不漏。
func TestAlbumItemsPagination(t *testing.T) {
	f := newFixture(t)
	ids := f.seedAssets(t, 25)
	f.createAlbum(t)
	f.addItems(t, ids)

	seen := map[string]bool{}
	var cursor string
	pages := 0
	for {
		query := "?limit=10"
		if cursor != "" {
			query += "&cursor=" + cursor
		}
		page := f.albumItems(t, query)
		for _, item := range page.Items {
			if seen[item.AssetID] {
				t.Fatalf("翻页出现重复条目: %s", item.AssetID)
			}
			seen[item.AssetID] = true
			if item.WrappedFk == "" || item.KeyEpoch != 1 || item.DedupeTag == "" {
				t.Fatalf("条目缺少解密所需字段: %+v", item)
			}
		}
		pages++
		if !page.HasMore {
			break
		}
		cursor = page.NextCursor
		if pages > 10 {
			t.Fatal("翻页没有收敛")
		}
	}
	if len(seen) != 25 || pages != 3 {
		t.Fatalf("应翻出 25 条、3 页，实际 %d 条 %d 页", len(seen), pages)
	}

	// 移出 5 张：引用数减少，素材仍在库
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:remove",
		map[string]any{"assetIds": ids[:5]})
	if status != http.StatusOK {
		t.Fatalf("移出失败 %d: %+v", status, env.Error)
	}
	if got := f.albumDetail(t); got.ItemCount != 20 {
		t.Fatalf("移出后应剩 20 条引用，实际 %d", got.ItemCount)
	}
	if count, err := f.q.CountActiveAssets(context.Background(), f.libID); err != nil || count != 25 {
		t.Fatalf("移出相册不应删素材: %d (%v)", count, err)
	}
}
