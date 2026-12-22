package library_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/go-chi/chi/v5"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/well-time/well-time/server/db/dbtest"
	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/jobs"
	"github.com/well-time/well-time/server/internal/library"
	"github.com/well-time/well-time/server/internal/platform/objectstore"
	"github.com/well-time/well-time/server/internal/platform/ratelimit"
	"github.com/well-time/well-time/server/internal/upload"
)

type fixture struct {
	pool   *pgxpool.Pool
	q      *dbgen.Queries
	lib    *library.Service
	up     *upload.Service
	store  *objectstore.Local
	server *httptest.Server
	client *http.Client
	userID string
	libID  string
	device string
}

// allowAll 是测试用的"不限流"实现；限流本身在 upload 包里单独验证。
type allowAll struct{}

func (allowAll) Allow(context.Context, string, int, time.Duration) (ratelimit.Decision, error) {
	return ratelimit.Decision{Allowed: true}, nil
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	pool, q := dbtest.New(t)
	userID, libID := dbtest.SeedUser(t, context.Background(), q)

	local, err := objectstore.NewLocal(t.TempDir(), "http://127.0.0.1:0", bytes.Repeat([]byte{9}, 32))
	if err != nil {
		t.Fatalf("本地对象存储失败: %v", err)
	}
	upSvc, err := upload.NewService(upload.Deps{
		Pool: pool, Queries: q, Store: local, Limiter: allowAll{},
		PresignTTL: time.Minute, SessionTTL: time.Hour,
	})
	if err != nil {
		t.Fatalf("上传服务失败: %v", err)
	}
	libSvc, err := library.NewService(library.Deps{Pool: pool, Queries: q})
	if err != nil {
		t.Fatalf("云图库读侧失败: %v", err)
	}

	f := &fixture{pool: pool, q: q, lib: libSvc, up: upSvc, store: local,
		userID: userID, libID: libID, device: dbtest.MustID(t)}
	r := chi.NewRouter()
	guard := func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			ctx := auth.WithPrincipal(req.Context(), auth.Principal{UserID: userID, DeviceID: f.device})
			next.ServeHTTP(w, req.WithContext(ctx))
		})
	}
	r.Route("/v1", func(sub chi.Router) {
		upload.NewHTTP(upSvc, guard).Routes(sub)
		library.NewHTTP(libSvc, guard).Routes(sub)
		upload.NewDevObjects(local).Routes(sub)
	})
	f.server = httptest.NewServer(r)
	t.Cleanup(f.server.Close)
	local.SetBaseURL(f.server.URL)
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

func (f *fixture) get(t *testing.T, path string) (int, envelope) {
	t.Helper()
	resp, err := f.client.Get(f.server.URL + "/v1" + path)
	if err != nil {
		t.Fatalf("请求 %s 失败: %v", path, err)
	}
	defer resp.Body.Close()
	var env envelope
	_ = json.NewDecoder(resp.Body).Decode(&env)
	return resp.StatusCode, env
}

func (f *fixture) post(t *testing.T, path string, body any) (int, envelope) {
	t.Helper()
	raw, _ := json.Marshal(body)
	resp, err := f.client.Post(f.server.URL+"/v1"+path, "application/json", bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("请求 %s 失败: %v", path, err)
	}
	defer resp.Body.Close()
	var env envelope
	_ = json.NewDecoder(resp.Body).Decode(&env)
	return resp.StatusCode, env
}

// seedAsset 直接落一行素材（含原始资源与两个派生变体），用于确定性的分页/筛选用例。
type seedOpts struct {
	source      string
	mediaType   string
	device      string
	takenAt     string // RFC3339，空表示没有 EXIF 时间
	tzOffsetMin int32
	bytes       int64
	verified    bool
	state       string
	createdAt   string // 仅用于"没有拍摄时间"的素材，写入后覆盖 created_at
}

func (f *fixture) seedAsset(t *testing.T, opts seedOpts) string {
	t.Helper()
	if opts.source == "" {
		opts.source = "camera"
	}
	if opts.mediaType == "" {
		opts.mediaType = "photo"
	}
	if opts.bytes == 0 {
		opts.bytes = 1024
	}
	if opts.state == "" {
		opts.state = "active"
	}
	if opts.device == "" {
		opts.device = f.device
	}
	assetID := dbtest.MustID(t)
	var takenAt pgtype.Timestamptz
	if opts.takenAt != "" {
		ts, err := time.Parse(time.RFC3339, opts.takenAt)
		if err != nil {
			t.Fatalf("解析 takenAt 失败: %v", err)
		}
		takenAt = pgtype.Timestamptz{Time: ts, Valid: true}
	}
	verifyState := "pending"
	var verifiedAt pgtype.Timestamptz
	if opts.verified {
		verifyState = "verified"
		verifiedAt = pgtype.Timestamptz{Time: time.Date(2026, 11, 6, 9, 0, 0, 0, time.UTC), Valid: true}
	}
	if _, err := f.q.CreateAsset(context.Background(), dbgen.CreateAssetParams{
		ID: assetID, LibraryID: f.libID, UploaderUserID: f.userID,
		MediaType: opts.mediaType, Source: opts.source,
		SourceDeviceID: pgtype.Text{String: opts.device, Valid: true},
		TakenAt:        takenAt,
		Width:          pgtype.Int4{Int32: 4032, Valid: true},
		Height:         pgtype.Int4{Int32: 3024, Valid: true},
		DedupeTag:      []byte(fmt.Sprintf("%032s", assetID)), HashAlg: contract.HashAlgBLAKE3256,
		TakenTzOffset:  pgtype.Int4{Int32: opts.tzOffsetMin, Valid: true},
		CiphertextSize: opts.bytes, VerifyState: verifyState, Seq: 1,
	}); err != nil {
		t.Fatalf("建素材失败: %v", err)
	}
	if verifiedAt.Valid {
		if _, err := f.pool.Exec(context.Background(),
			`UPDATE assets SET verified_at = $2 WHERE id = $1`, assetID, verifiedAt.Time); err != nil {
			t.Fatalf("写 verified_at 失败: %v", err)
		}
	}
	if opts.state != "active" {
		if _, err := f.pool.Exec(context.Background(),
			`UPDATE assets SET state = $2 WHERE id = $1`, assetID, opts.state); err != nil {
			t.Fatalf("改素材状态失败: %v", err)
		}
	}
	if opts.createdAt != "" {
		ts, err := time.Parse(time.RFC3339, opts.createdAt)
		if err != nil {
			t.Fatalf("解析 createdAt 失败: %v", err)
		}
		if _, err := f.pool.Exec(context.Background(),
			`UPDATE assets SET created_at = $2 WHERE id = $1`, assetID, ts); err != nil {
			t.Fatalf("改 created_at 失败: %v", err)
		}
	}

	header := make([]byte, 24)
	if err := f.q.UpsertAssetResource(context.Background(), dbgen.UpsertAssetResourceParams{
		AssetID: assetID, Role: "photo", StorageKey: upload.StorageKey(f.userID, assetID, "photo", "original"),
		ContentType: "image/heic", PlaintextSize: opts.bytes - 60, CiphertextSize: opts.bytes,
		CiphertextSha256: bytes.Repeat([]byte{1}, 32), Header: header, ChunkSize: 65536, IsRequired: true,
	}); err != nil {
		t.Fatalf("写原始资源失败: %v", err)
	}
	for _, variant := range []string{"thumb", "preview"} {
		if err := f.q.UpsertAssetFile(context.Background(), dbgen.UpsertAssetFileParams{
			AssetID: assetID, ResourceRole: "photo", Variant: variant,
			StorageKey:     upload.StorageKey(f.userID, assetID, "photo", variant),
			CiphertextSize: 512, CiphertextSha256: bytes.Repeat([]byte{2}, 32),
			Header: header, ChunkSize: 65536, Alg: "xchacha20p1305-1",
		}); err != nil {
			t.Fatalf("写派生变体失败: %v", err)
		}
	}
	return assetID
}

func decodePage(t *testing.T, env envelope) library.Page {
	t.Helper()
	var page library.Page
	if err := json.Unmarshal(env.Data, &page); err != nil {
		t.Fatalf("解析分页结果失败: %v: %s", err, env.Data)
	}
	return page
}

// TestLibraryPageGroupingAndFilters 覆盖 §7.3 #42 的验收口径：
// 宫格游标分页、按天分组（含 taken_tz_offset 快照）、按来源/设备筛选、总数。
func TestLibraryPageGroupingAndFilters(t *testing.T) {
	f := newFixture(t)
	dev1, dev2 := dbtest.MustID(t), dbtest.MustID(t)
	f.seedAsset(t, seedOpts{source: "camera", device: dev1, takenAt: "2026-11-02T08:31:12Z", tzOffsetMin: 480, verified: true})
	// 23:30 UTC + 8h = 次日 07:30（"拍摄地当天"落在 11-04），验证跨时区不重排
	f.seedAsset(t, seedOpts{source: "camera", device: dev1, takenAt: "2026-11-03T23:30:00Z", tzOffsetMin: 480})
	f.seedAsset(t, seedOpts{source: "screenshot", device: dev2, takenAt: "2026-11-04T01:00:00Z"})
	// 没有 EXIF 时间：按上传时间归位，分区取 created_at 的本地日
	f.seedAsset(t, seedOpts{source: "imported", device: dev2, createdAt: "2026-11-05T10:00:00Z"})
	f.seedAsset(t, seedOpts{source: "camera", device: dev1, takenAt: "2026-11-01T12:00:00Z", tzOffsetMin: 480})

	status, env := f.get(t, "/library/assets?groupBy=day&limit=3")
	if status != http.StatusOK {
		t.Fatalf("列表状态 %d: %+v", status, env.Error)
	}
	page := decodePage(t, env)
	if len(page.Items) != 3 || !page.HasMore || page.NextCursor == "" {
		t.Fatalf("第一页不符: %d 项 hasMore=%v cursor=%q", len(page.Items), page.HasMore, page.NextCursor)
	}
	if page.TotalCount != 5 {
		t.Fatalf("总数应为 5，实际 %d", page.TotalCount)
	}
	// 排序：没有 EXIF 的那张按 created_at(11-05) 排最前，之后是 11-04 01:00、11-03 23:30
	wantDays := []string{"2026-11-05", "2026-11-04", "2026-11-04"}
	for i, want := range wantDays {
		if page.Items[i].TakenDay != want {
			t.Fatalf("第 %d 项日期应为 %s，实际 %s", i, want, page.Items[i].TakenDay)
		}
	}
	// 日分桶：11-05 1 张、11-04 2 张（整天口径，与是否加载完无关）
	if len(page.Groups) != 2 {
		t.Fatalf("日分桶应有 2 组，实际 %+v", page.Groups)
	}
	if page.Groups[0].Day != "2026-11-05" || page.Groups[0].Count != 1 {
		t.Fatalf("首桶不符: %+v", page.Groups[0])
	}
	if page.Groups[1].Day != "2026-11-04" || page.Groups[1].Count != 2 || page.Groups[1].BackedUp != 0 {
		t.Fatalf("次桶不符: %+v", page.Groups[1])
	}
	// 变体与资源角色要带上，客户端据此决定批量取哪些 URL
	first := page.Items[1]
	if len(first.Variants) != 2 || len(first.ResourceRoles) != 1 || first.ResourceRoles[0] != "photo" {
		t.Fatalf("槽位信息不符: variants=%v roles=%v", first.Variants, first.ResourceRoles)
	}
	if len(first.DedupeTag) != 64 || first.HashAlg != contract.HashAlgBLAKE3256 {
		t.Fatalf("缺少 dedupeTag/hashAlg，客户端无法重算 FK: %+v", first)
	}
	if first.BackedUp || first.VerifyState != "pending" {
		t.Fatalf("pending 素材不应标为已备份: %+v", first)
	}

	// 第二页：不重不漏
	status, env = f.get(t, "/library/assets?groupBy=day&limit=3&cursor="+page.NextCursor)
	if status != http.StatusOK {
		t.Fatalf("第二页状态 %d: %+v", status, env.Error)
	}
	second := decodePage(t, env)
	if len(second.Items) != 2 || second.HasMore {
		t.Fatalf("第二页不符: %d 项 hasMore=%v", len(second.Items), second.HasMore)
	}
	if second.Items[0].TakenDay != "2026-11-02" || second.Items[1].TakenDay != "2026-11-01" {
		t.Fatalf("第二页顺序不符: %s, %s", second.Items[0].TakenDay, second.Items[1].TakenDay)
	}
	for _, a := range second.Items {
		for _, b := range page.Items {
			if a.AssetID == b.AssetID {
				t.Fatalf("两页出现重复素材 %s", a.AssetID)
			}
		}
	}

	// 按来源筛选
	status, env = f.get(t, "/library/assets?source=camera&limit=50")
	if status != http.StatusOK {
		t.Fatalf("来源筛选状态 %d: %+v", status, env.Error)
	}
	camera := decodePage(t, env)
	if len(camera.Items) != 3 || camera.TotalCount != 3 {
		t.Fatalf("camera 筛选应 3 项，实际 %d（total=%d）", len(camera.Items), camera.TotalCount)
	}
	for _, item := range camera.Items {
		if item.Source != "camera" {
			t.Fatalf("筛选结果混入 %s", item.Source)
		}
	}

	// 按设备筛选
	status, env = f.get(t, "/library/assets?deviceId="+dev2+"&limit=50")
	if status != http.StatusOK {
		t.Fatalf("设备筛选状态 %d: %+v", status, env.Error)
	}
	devicePage := decodePage(t, env)
	if len(devicePage.Items) != 2 {
		t.Fatalf("设备筛选应 2 项，实际 %d", len(devicePage.Items))
	}

	// 组合筛选到空集：返回空数组而不是 null
	status, env = f.get(t, "/library/assets?source=camera&deviceId="+dev2+"&limit=50")
	if status != http.StatusOK {
		t.Fatalf("组合筛选状态 %d: %+v", status, env.Error)
	}
	combo := decodePage(t, env)
	if len(combo.Items) != 0 || combo.TotalCount != 0 {
		t.Fatalf("组合筛选应为空，实际 %d 项（total=%d）", len(combo.Items), combo.TotalCount)
	}
	if combo.Items == nil {
		t.Fatal("空结果应是 []，不能是 null")
	}

	// 参数校验
	if status, env = f.get(t, "/library/assets?groupBy=month"); status != http.StatusPreconditionFailed ||
		env.Error == nil || env.Error.Code != string(contract.CodePreconditionFailed) {
		t.Fatalf("非法 groupBy 应 412，实际 %d %+v", status, env.Error)
	}
	if status, env = f.get(t, "/library/assets?cursor=not-a-cursor"); status != http.StatusPreconditionFailed {
		t.Fatalf("非法游标应 412，实际 %d %+v", status, env.Error)
	}
	if status, env = f.get(t, "/library/assets?source=cloud"); status != http.StatusPreconditionFailed {
		t.Fatalf("非法来源应 412，实际 %d %+v", status, env.Error)
	}
}

// TestLibraryUsage 覆盖 §7.3 #16：用量、配额、回收站占用、按来源/设备分布。
func TestLibraryUsage(t *testing.T) {
	f := newFixture(t)
	devA, devB := dbtest.MustID(t), dbtest.MustID(t)
	f.seedAsset(t, seedOpts{source: "camera", device: devA, takenAt: "2026-11-02T08:31:12Z", bytes: 100, verified: true})
	f.seedAsset(t, seedOpts{source: "screenshot", device: devB, mediaType: "photo", takenAt: "2026-11-02T09:31:12Z", bytes: 50})
	f.seedAsset(t, seedOpts{source: "camera", device: devA, mediaType: "video", takenAt: "2026-11-03T09:31:12Z", bytes: 300, state: "trashed"})
	// usedBytes 由入账路径维护（含回收站占用，§8.10）
	if _, err := f.q.AddLibraryUsage(context.Background(), dbgen.AddLibraryUsageParams{
		DeltaBytes: 450, DeltaAssets: 3, ID: f.libID,
	}); err != nil {
		t.Fatalf("写用量失败: %v", err)
	}

	status, env := f.get(t, "/library/usage")
	if status != http.StatusOK {
		t.Fatalf("用量状态 %d: %+v", status, env.Error)
	}
	var usage library.Usage
	if err := json.Unmarshal(env.Data, &usage); err != nil {
		t.Fatalf("解析用量失败: %v", err)
	}
	if usage.UsedBytes != 450 || usage.QuotaBytes != 5<<30 || usage.QuotaPlan != "free" {
		t.Fatalf("用量口径不符: %+v", usage)
	}
	if usage.FreeBytes != 5<<30-450 || usage.OverQuota {
		t.Fatalf("余量与超限标记不符: %+v", usage)
	}
	if usage.ActiveAssetCount != 2 || usage.BackedUpCount != 1 {
		t.Fatalf("活跃/已备份计数不符: active=%d backedUp=%d", usage.ActiveAssetCount, usage.BackedUpCount)
	}
	if usage.TrashedBytes != 300 || usage.TrashedCount != 1 {
		t.Fatalf("回收站占用不符: %+v", usage)
	}
	if len(usage.BySource) != 2 {
		t.Fatalf("来源分布应 2 段（回收站不计入活跃分布）: %+v", usage.BySource)
	}
	for _, s := range usage.BySource {
		if s.Key == "camera" && (s.AssetCount != 1 || s.Bytes != 100) {
			t.Fatalf("camera 段不符: %+v", s)
		}
	}
	if len(usage.ByMediaType) != 1 || usage.ByMediaType[0].Key != "photo" || usage.ByMediaType[0].AssetCount != 2 {
		t.Fatalf("媒体类型分布不符: %+v", usage.ByMediaType)
	}
	if len(usage.Devices) != 2 {
		t.Fatalf("设备列表应 2 台: %+v", usage.Devices)
	}
	if usage.Devices[0].DeviceID != devB {
		t.Fatalf("设备按最近拍摄倒序，首项应是 %s: %+v", devB, usage.Devices)
	}
}

// TestSyncChangesAndTombstone 覆盖 §7.3 #14：增量游标、墓碑、删除后列表消失、
// 以及"未提交的小 seq 不能被读到"（P0-8 的提交水位）。
func TestSyncChangesAndTombstone(t *testing.T) {
	f := newFixture(t)
	assetID := f.seedAsset(t, seedOpts{takenAt: "2026-11-02T08:31:12Z", verified: true})
	payload, _ := json.Marshal(map[string]any{"state": "active", "verifyState": "verified"})
	if _, err := f.q.InsertChange(context.Background(), dbgen.InsertChangeParams{
		Scope: "library", ScopeID: f.libID, Entity: "asset", EntityID: assetID,
		Op: "upsert", Payload: payload,
	}); err != nil {
		t.Fatalf("写变更失败: %v", err)
	}

	// 不传 since：只取水位（首屏对齐游标用），不重放历史
	status, env := f.get(t, "/sync/changes")
	if status != http.StatusOK {
		t.Fatalf("水位状态 %d: %+v", status, env.Error)
	}
	var watermark library.ChangesPage
	if err := json.Unmarshal(env.Data, &watermark); err != nil {
		t.Fatalf("解析水位失败: %v", err)
	}
	if len(watermark.Changes) != 0 {
		t.Fatalf("水位模式不应返回变更: %+v", watermark.Changes)
	}
	if watermark.NextSeq <= 0 {
		t.Fatalf("有变更时水位应大于 0: %d", watermark.NextSeq)
	}

	status, env = f.get(t, "/sync/changes?since=0")
	if status != http.StatusOK {
		t.Fatalf("同步状态 %d: %+v", status, env.Error)
	}
	var page library.ChangesPage
	if err := json.Unmarshal(env.Data, &page); err != nil {
		t.Fatalf("解析变更失败: %v", err)
	}
	if len(page.Changes) != 1 || page.Changes[0].Op != "upsert" || page.Changes[0].State != "active" {
		t.Fatalf("首轮变更不符: %+v", page.Changes)
	}
	if page.Changes[0].EntityID != assetID || page.Changes[0].Scope != "library" {
		t.Fatalf("变更主体不符: %+v", page.Changes[0])
	}
	since := page.NextSeq

	// 未提交事务里的变更不能被读到：否则客户端推游标后会永久漏掉这条
	tx, err := f.pool.Begin(context.Background())
	if err != nil {
		t.Fatalf("开事务失败: %v", err)
	}
	if _, err := tx.Exec(context.Background(),
		`INSERT INTO changes (scope, scope_id, entity, entity_id, op, payload) VALUES ($1,$2,$3,$4,$5,$6)`,
		"library", f.libID, "asset", dbtest.MustID(t), "upsert", []byte(`{"state":"active"}`)); err != nil {
		t.Fatalf("事务内写变更失败: %v", err)
	}
	status, env = f.get(t, fmt.Sprintf("/sync/changes?since=%d", since))
	if status != http.StatusOK {
		t.Fatalf("同步状态 %d: %+v", status, env.Error)
	}
	var inTx library.ChangesPage
	_ = json.Unmarshal(env.Data, &inTx)
	if len(inTx.Changes) != 0 {
		t.Fatalf("未提交的变更不应被读到: %+v", inTx.Changes)
	}
	if inTx.NextSeq != since {
		t.Fatalf("无新变更时游标不应前移：%d → %d", since, inTx.NextSeq)
	}
	_ = tx.Rollback(context.Background())

	// 墓碑：删除就是同一条日志里的 op='delete'，列表里同时消失
	if _, err := f.pool.Exec(context.Background(),
		`UPDATE assets SET state = 'purged' WHERE id = $1`, assetID); err != nil {
		t.Fatalf("置 purged 失败: %v", err)
	}
	if _, err := f.q.InsertChange(context.Background(), dbgen.InsertChangeParams{
		Scope: "library", ScopeID: f.libID, Entity: "asset", EntityID: assetID,
		Op: "delete", Payload: []byte(`{"state":"purged"}`),
	}); err != nil {
		t.Fatalf("写墓碑失败: %v", err)
	}

	status, env = f.get(t, fmt.Sprintf("/sync/changes?since=%d", since))
	if status != http.StatusOK {
		t.Fatalf("同步状态 %d: %+v", status, env.Error)
	}
	var after library.ChangesPage
	_ = json.Unmarshal(env.Data, &after)
	if len(after.Changes) != 1 || after.Changes[0].Op != "delete" || after.Changes[0].State != "purged" {
		t.Fatalf("墓碑不符: %+v", after.Changes)
	}
	if after.NextSeq <= since {
		t.Fatalf("游标应前移：%d → %d", since, after.NextSeq)
	}

	status, env = f.get(t, "/library/assets")
	if status != http.StatusOK {
		t.Fatalf("列表状态 %d: %+v", status, env.Error)
	}
	list := decodePage(t, env)
	if len(list.Items) != 0 || list.TotalCount != 0 {
		t.Fatalf("删除后列表应消失，实际 %d 项", len(list.Items))
	}
}

// uploadAsset 走真实上传主链（uploads:batch → PUT → complete → assets:batch）落一张照片，
// 用来验证"备份完能在云图库里看到"与"下载回来的字节与上传一致"。
func (f *fixture) uploadAsset(t *testing.T, data []byte, variant string) string {
	t.Helper()
	assetID := dbtest.MustID(t)
	sum := sha256.Sum256(data)
	summary := hex.EncodeToString(sum[:])
	status, env := f.post(t, "/uploads:batch", map[string]any{
		"items": []map[string]any{{
			"assetId": assetID, "variant": "original", "resourceRole": "photo",
			"ciphertextSize": len(data), "ciphertextSha256": summary,
			"chunkSize": 65536, "dedupeTag": fmt.Sprintf("%064x", 0xAB),
		}},
	})
	if status != http.StatusOK {
		t.Fatalf("uploads:batch 状态 %d: %+v", status, env.Error)
	}
	var targets []upload.UploadTarget
	if err := json.Unmarshal(env.Data, &targets); err != nil || len(targets) != 1 {
		t.Fatalf("解析上传目标失败: %v / %d", err, len(targets))
	}
	target := targets[0]
	for _, part := range target.Parts {
		req, _ := http.NewRequest(http.MethodPut, part.URL, bytes.NewReader(data))
		resp, err := f.client.Do(req)
		if err != nil {
			t.Fatalf("PUT 失败: %v", err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("PUT 状态 %d", resp.StatusCode)
		}
	}
	status, env = f.post(t, "/uploads/"+target.UploadID+"/complete", map[string]any{"parts": []any{}})
	if status != http.StatusOK {
		t.Fatalf("complete 状态 %d: %+v", status, env.Error)
	}
	status, env = f.post(t, "/assets:batch", map[string]any{
		"assets": []map[string]any{{
			"assetId": assetID, "mediaType": "photo", "source": "camera",
			"deviceId": f.device, "takenAt": "2026-11-02T08:31:12Z",
			"dedupeTag": fmt.Sprintf("%064x", 0xAB),
			"files": []map[string]any{{
				"resourceRole": "photo", "variant": variant,
				"ciphertextSize": len(data), "ciphertextSha256": summary,
				"header":    base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 24)),
				"chunkSize": 65536, "plaintextSize": len(data) - 100, "contentType": "image/heic",
			}},
		}},
	})
	if status != http.StatusOK {
		t.Fatalf("assets:batch 状态 %d: %+v", status, env.Error)
	}
	return assetID
}

// TestBatchURLsDownloadAndVerify 覆盖 §7.3 #13 的验收：
// 备份完能在列表里看到、下载地址可取回**逐字节一致**的密文、越权素材一律 403。
func TestBatchURLsDownloadAndVerify(t *testing.T) {
	f := newFixture(t)
	payload := bytes.Repeat([]byte("WTCT-fake-container-"), 16)
	assetID := f.uploadAsset(t, payload, "original")

	// 入账后列表里立刻能看到（verify_state=pending，worker 复核前不算"已备份"）
	status, env := f.get(t, "/library/assets")
	if status != http.StatusOK {
		t.Fatalf("列表状态 %d: %+v", status, env.Error)
	}
	page := decodePage(t, env)
	if len(page.Items) != 1 || page.Items[0].AssetID != assetID || page.Items[0].BackedUp {
		t.Fatalf("入账后列表不符: %+v", page.Items)
	}

	// worker 复核通过 → 已备份
	if err := f.q.MarkAssetVerified(context.Background(), dbgen.MarkAssetVerifiedParams{
		ID: assetID, LibraryID: f.libID,
	}); err != nil {
		t.Fatalf("标记已校验失败: %v", err)
	}
	_, env = f.get(t, "/library/assets")
	page = decodePage(t, env)
	if !page.Items[0].BackedUp || page.Items[0].VerifyState != "verified" {
		t.Fatalf("复核后应标为已备份: %+v", page.Items[0])
	}

	// 批量下载地址
	status, env = f.post(t, "/assets:batch-urls", map[string]any{
		"items": []map[string]any{{"assetId": assetID, "resourceRole": "photo", "variant": "original"}},
	})
	if status != http.StatusOK {
		t.Fatalf("batch-urls 状态 %d: %+v", status, env.Error)
	}
	var out struct {
		Items []upload.SignedSlot `json:"items"`
	}
	if err := json.Unmarshal(env.Data, &out); err != nil || len(out.Items) != 1 {
		t.Fatalf("解析签名地址失败: %v / %d", err, len(out.Items))
	}
	slot := out.Items[0]
	if slot.CiphertextSize != int64(len(payload)) || slot.ChunkSize != 65536 ||
		slot.ResourceRole != "photo" || slot.Variant != "original" {
		t.Fatalf("槽位参数不符: %+v", slot)
	}
	if len(slot.Header) == 0 {
		t.Fatal("缺少 secretstream header，客户端无法解密")
	}

	resp, err := f.client.Get(slot.URL)
	if err != nil {
		t.Fatalf("下载失败: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("下载状态 %d", resp.StatusCode)
	}
	if !bytes.Equal(body, payload) {
		t.Fatalf("下载内容与上传不一致：%d vs %d 字节", len(body), len(payload))
	}
	sum := sha256.Sum256(body)
	if hex.EncodeToString(sum[:]) != slot.CiphertextSHA256 {
		t.Fatalf("下载内容 SHA-256 与契约声明不一致: %s vs %s",
			hex.EncodeToString(sum[:]), slot.CiphertextSHA256)
	}

	// 越权：别人的素材 / 不存在的素材一律 403 ASSET_NOT_IN_LIBRARY
	status, env = f.post(t, "/assets:batch-urls", map[string]any{
		"items": []map[string]any{{"assetId": dbtest.MustID(t), "resourceRole": "photo", "variant": "thumb"}},
	})
	if status != http.StatusForbidden || env.Error == nil || env.Error.Code != string(contract.CodeAssetNotInLibrary) {
		t.Fatalf("越权应 403 ASSET_NOT_IN_LIBRARY，实际 %d %+v", status, env.Error)
	}

	// thumb 未上传时退一档：这里没有 preview，所以仍然是"槽位不存在"
	status, env = f.post(t, "/assets:batch-urls", map[string]any{
		"items": []map[string]any{{"assetId": assetID, "resourceRole": "photo", "variant": "thumb"}},
	})
	if status != http.StatusForbidden {
		t.Fatalf("缺失槽位应 403，实际 %d %+v", status, env.Error)
	}
}

// TestVerifyEmitsChange 覆盖"备份完成后角标翻成已备份"的同步链路：
// worker 复核写 verify_state 的同时必须下发一条 upsert，否则客户端只能靠轮询整页。
func TestVerifyEmitsChange(t *testing.T) {
	f := newFixture(t)
	assetID := f.uploadAsset(t, bytes.Repeat([]byte("WTCT-fake-container-"), 16), "original")

	runner := jobs.New(f.pool, f.q, f.store, "test-worker")
	if err := runner.VerifyAsset(context.Background(), assetID, f.libID); err != nil {
		t.Fatalf("复核失败: %v", err)
	}

	// 不传 since：只取水位（首屏对齐游标用），不重放历史
	status, env := f.get(t, "/sync/changes")
	if status != http.StatusOK {
		t.Fatalf("水位状态 %d: %+v", status, env.Error)
	}
	var watermark library.ChangesPage
	if err := json.Unmarshal(env.Data, &watermark); err != nil {
		t.Fatalf("解析水位失败: %v", err)
	}
	if len(watermark.Changes) != 0 {
		t.Fatalf("水位模式不应返回变更: %+v", watermark.Changes)
	}
	if watermark.NextSeq <= 0 {
		t.Fatalf("有变更时水位应大于 0: %d", watermark.NextSeq)
	}

	status, env = f.get(t, "/sync/changes?since=0")
	if status != http.StatusOK {
		t.Fatalf("同步状态 %d: %+v", status, env.Error)
	}
	var page library.ChangesPage
	if err := json.Unmarshal(env.Data, &page); err != nil {
		t.Fatalf("解析变更失败: %v", err)
	}
	var found bool
	for _, entry := range page.Changes {
		if entry.EntityID == assetID && entry.VerifyState == "verified" {
			found = true
		}
	}
	if !found {
		t.Fatalf("复核通过后应下发 verifyState=verified 的变更: %+v", page.Changes)
	}

	_, env = f.get(t, "/library/assets")
	list := decodePage(t, env)
	if len(list.Items) != 1 || !list.Items[0].BackedUp {
		t.Fatalf("复核后列表应显示已备份: %+v", list.Items)
	}
}
