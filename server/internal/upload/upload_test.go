package upload_test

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
	"strings"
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
	"github.com/well-time/well-time/server/internal/platform/objectstore"
	"github.com/well-time/well-time/server/internal/platform/ratelimit"
	"github.com/well-time/well-time/server/internal/upload"
)

type fixture struct {
	pool   *pgxpool.Pool
	q      *dbgen.Queries
	svc    *upload.Service
	store  *objectstore.Local
	server *httptest.Server
	client *http.Client
	userID string
	libID  string
	device string
}

// allowAll 是测试用的"不限流"实现；限流本身由 TestPresignRateLimited 单独验证。
type allowAll struct{}

func (allowAll) Allow(context.Context, string, int, time.Duration) (ratelimit.Decision, error) {
	return ratelimit.Decision{Allowed: true}, nil
}

func newFixture(t *testing.T, partSize int64) *fixture {
	t.Helper()
	return newFixtureWithLimiter(t, partSize, allowAll{})
}

func newFixtureWithLimiter(t *testing.T, partSize int64, limiter ratelimit.Limiter) *fixture {
	t.Helper()
	pool, q := dbtest.New(t)
	userID := mustID(t)
	libID := mustID(t)
	_, err := q.CreateUser(context.Background(), dbgen.CreateUserParams{
		ID: userID, MkSalt: bytes.Repeat([]byte{1}, 32), Argon2Params: []byte(`{"alg":"argon2id","m":131072,"t":4,"p":1}`),
		MkEnvelopeRecovery: bytes.Repeat([]byte{2}, 48), UkPub: bytes.Repeat([]byte{3}, 32),
		UkPrivWrapped: bytes.Repeat([]byte{4}, 48), QuotaBytes: 5 << 30, QuotaPlan: "free",
	})
	if err != nil {
		t.Fatalf("造账号失败: %v", err)
	}
	if _, err := q.CreateLibrary(context.Background(), dbgen.CreateLibraryParams{
		ID: libID, UserID: userID, LkWrapped: bytes.Repeat([]byte{5}, 48),
		Alg: "xchacha20p1305-1", KeyVersion: 1, Seq: 1,
	}); err != nil {
		t.Fatalf("造云图库失败: %v", err)
	}

	local, err := objectstore.NewLocal(t.TempDir(), "http://127.0.0.1:0", bytes.Repeat([]byte{9}, 32))
	if err != nil {
		t.Fatalf("本地对象存储失败: %v", err)
	}
	svc, err := upload.NewService(upload.Deps{
		Pool: pool, Queries: q, Store: local, Limiter: limiter,
		PartSize: partSize, PresignTTL: time.Minute, SessionTTL: time.Hour,
	})
	if err != nil {
		t.Fatalf("上传服务失败: %v", err)
	}

	f := &fixture{pool: pool, q: q, svc: svc, store: local, userID: userID, libID: libID,
		device: mustID(t)}
	r := chi.NewRouter()
	// 测试里用一个把身份直接塞进 context 的"中间件"替代真实鉴权
	guard := func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			ctx := auth.WithPrincipal(req.Context(), auth.Principal{UserID: userID, DeviceID: f.device})
			next.ServeHTTP(w, req.WithContext(ctx))
		})
	}
	r.Route("/v1", func(sub chi.Router) {
		upload.NewHTTP(svc, guard).Routes(sub)
		upload.NewDevObjects(local).Routes(sub)
	})
	f.server = httptest.NewServer(r)
	t.Cleanup(f.server.Close)
	local.SetBaseURL(f.server.URL)
	f.client = f.server.Client()
	return f
}

func mustID(t *testing.T) string {
	t.Helper()
	id, err := contract.GenerateID()
	if err != nil {
		t.Fatalf("生成 ID 失败: %v", err)
	}
	return id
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
	var rdr io.Reader
	if body != nil {
		raw, _ := json.Marshal(body)
		rdr = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, f.server.URL+"/v1"+path, rdr)
	if err != nil {
		t.Fatalf("构造请求失败: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := f.client.Do(req)
	if err != nil {
		t.Fatalf("请求失败: %v", err)
	}
	defer resp.Body.Close()
	var env envelope
	_ = json.NewDecoder(resp.Body).Decode(&env)
	return resp.StatusCode, env
}

func put(t *testing.T, client *http.Client, url string, data []byte) string {
	t.Helper()
	req, err := http.NewRequest(http.MethodPut, url, bytes.NewReader(data))
	if err != nil {
		t.Fatalf("构造 PUT 失败: %v", err)
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("PUT 失败: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		t.Fatalf("PUT 状态 %d: %s", resp.StatusCode, body)
	}
	return resp.Header.Get("ETag")
}

func sha(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// tagHex 生成 32 字节 dedupeTag 的十六进制形式；n 不同即 tag 不同（用于"不命中秒传"）。
func tagHex(n int) string { return fmt.Sprintf("%064x", n+1) }

// requestUpload 申请一个 original 的单 PUT 目标。
func (f *fixture) requestOriginal(t *testing.T, assetID string, data []byte, tag string) upload.UploadTarget {
	t.Helper()
	status, env := f.call(t, http.MethodPost, "/uploads:batch", map[string]any{
		"items": []map[string]any{{
			"assetId": assetID, "variant": "original", "resourceRole": "photo",
			"ciphertextSize": len(data), "ciphertextSha256": sha(data),
			"chunkSize": 65536, "dedupeTag": tag,
		}},
	})
	if status != http.StatusOK {
		t.Fatalf("uploads:batch 状态 %d: %+v", status, env.Error)
	}
	var targets []upload.UploadTarget
	if err := json.Unmarshal(env.Data, &targets); err != nil {
		t.Fatalf("解析 targets 失败: %v", err)
	}
	if len(targets) != 1 {
		t.Fatalf("期望 1 个目标，实际 %d", len(targets))
	}
	return targets[0]
}

func (f *fixture) completeAndCommit(t *testing.T, assetID string, data []byte, tag string, etags []map[string]any) upload.CommitResult {
	t.Helper()
	target := f.requestOriginal(t, assetID, data, tag)
	for _, p := range target.Parts {
		put(t, f.client, p.URL, data)
	}
	status, env := f.call(t, http.MethodPost, "/uploads/"+target.UploadID+"/complete", map[string]any{"parts": etags})
	if status != http.StatusOK {
		t.Fatalf("complete 状态 %d: %+v", status, env.Error)
	}
	return f.commitAsset(t, assetID, data, tag, nil)
}

func (f *fixture) commitAsset(t *testing.T, assetID string, data []byte, tag string, extra map[string]any) upload.CommitResult {
	t.Helper()
	file := map[string]any{
		"resourceRole": "photo", "variant": "original",
		"ciphertextSize": len(data), "ciphertextSha256": sha(data),
		"header":    base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 24)),
		"chunkSize": 65536, "plaintextSize": len(data) - 100, "contentType": "image/heic",
	}
	for k, v := range extra {
		file[k] = v
	}
	status, env := f.call(t, http.MethodPost, "/assets:batch", map[string]any{
		"assets": []map[string]any{{
			"assetId": assetID, "mediaType": "photo", "source": "camera",
			"deviceId": f.device, "takenAt": "2026-11-02T08:31:12Z",
			"width": 4032, "height": 3024, "dedupeTag": tag, "files": []any{file},
		}},
	})
	if status != http.StatusOK {
		t.Fatalf("assets:batch 状态 %d: %+v", status, env.Error)
	}
	var res upload.CommitResult
	if err := json.Unmarshal(env.Data, &res); err != nil {
		t.Fatalf("解析 commit 结果失败: %v", err)
	}
	return res
}

// TestUploadChain 覆盖 §5.1 的 ④⑤⑥⑦ 全链路。
func TestUploadChain(t *testing.T) {
	f := newFixture(t, upload.DefaultPartSize)
	assetID := mustID(t)
	data := bytes.Repeat([]byte("ciphertext"), 100) // 1000 字节，走单 PUT

	res := f.completeAndCommit(t, assetID, data, tagHex(0x11), nil)
	if res.Accepted != 1 || res.UsageBytes != int64(len(data)) {
		t.Fatalf("入账结果异常: %+v", res)
	}
	if res.Assets[0].VerifyState != "pending" || res.Assets[0].Reused {
		t.Fatalf("入账后应为 pending（等 worker 复核）: %+v", res.Assets[0])
	}

	asset, err := f.q.GetAssetInLibrary(context.Background(), dbgen.GetAssetInLibraryParams{ID: assetID, LibraryID: f.libID})
	if err != nil {
		t.Fatalf("读取素材失败: %v", err)
	}
	if asset.CiphertextSize != int64(len(data)) || asset.State != "active" {
		t.Fatalf("素材行不符: %+v", asset)
	}
	// storage_key 必须由服务端按规则算出，而不是客户端提供
	wantKey := upload.StorageKey(f.userID, assetID, "photo", "original")
	resources, _ := f.q.ListAssetResources(context.Background(), assetID)
	if len(resources) != 1 || resources[0].StorageKey != wantKey {
		t.Fatalf("资源 key 不符: %+v, want %s", resources, wantKey)
	}
	lib, _ := f.q.GetLibrary(context.Background(), f.libID)
	if lib.UsedBytes != int64(len(data)) || lib.AssetCount != 1 {
		t.Fatalf("库用量不符: used=%d count=%d", lib.UsedBytes, lib.AssetCount)
	}
	changes, _ := f.q.ListChangesSince(context.Background(), dbgen.ListChangesSinceParams{
		Scope: "library", ScopeID: f.libID, SinceSeq: 0, RowLimit: 10,
	})
	if len(changes) != 1 || changes[0].EntityID != assetID {
		t.Fatalf("变更日志不符: %+v", changes)
	}

	// worker 复核通过：对象真实存在、大小与哈希一致
	runner := jobs.New(f.pool, f.q, f.store, "test")
	if err := runner.VerifyAsset(context.Background(), assetID, f.libID); err != nil {
		t.Fatalf("复核失败: %v", err)
	}
	again, _ := f.q.GetAssetInLibrary(context.Background(), dbgen.GetAssetInLibraryParams{ID: assetID, LibraryID: f.libID})
	if again.VerifyState != "verified" || !again.VerifiedAt.Valid {
		t.Fatalf("复核后状态不符: %+v", again)
	}
}

// TestUploadRejectsClientStorageKey：请求里出现 storageKey 必须整体拒绝（R33）。
func TestUploadRejectsClientStorageKey(t *testing.T) {
	f := newFixture(t, upload.DefaultPartSize)
	assetID := mustID(t)
	data := bytes.Repeat([]byte("x"), 500)
	target := f.requestOriginal(t, assetID, data, tagHex(0x21))
	put(t, f.client, target.Parts[0].URL, data)
	f.call(t, http.MethodPost, "/uploads/"+target.UploadID+"/complete", map[string]any{"parts": []any{}})

	status, env2 := f.call(t, http.MethodPost, "/assets:batch", map[string]any{
		"assets": []map[string]any{{
			"assetId": assetID, "mediaType": "photo", "source": "camera", "dedupeTag": tagHex(0x21),
			"files": []map[string]any{{
				"resourceRole": "photo", "variant": "original", "storageKey": "u/hacked/original.bin",
				"ciphertextSize": len(data), "ciphertextSha256": sha(data),
				"header":    base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 24)),
				"chunkSize": 65536, "plaintextSize": 100, "contentType": "image/heic",
			}},
		}},
	})
	if status != http.StatusForbidden || env2.Error == nil || env2.Error.Code != string(contract.CodeStorageKeyForbidden) {
		t.Fatalf("应返回 STORAGE_KEY_FORBIDDEN，实际 %d/%+v", status, env2.Error)
	}
}

// TestUploadWithoutSessionRejected：跳过分片上传直接 commit 必须 403。
func TestUploadWithoutSessionRejected(t *testing.T) {
	f := newFixture(t, upload.DefaultPartSize)
	assetID := mustID(t)
	data := bytes.Repeat([]byte("y"), 400)
	status, env := f.call(t, http.MethodPost, "/assets:batch", map[string]any{
		"assets": []map[string]any{{
			"assetId": assetID, "mediaType": "photo", "source": "camera", "dedupeTag": tagHex(0x22),
			"files": []map[string]any{{
				"resourceRole": "photo", "variant": "original",
				"ciphertextSize": len(data), "ciphertextSha256": sha(data),
				"header":    base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 24)),
				"chunkSize": 65536, "plaintextSize": 100, "contentType": "image/heic",
			}},
		}},
	})
	if status != http.StatusForbidden || env.Error == nil || env.Error.Code != string(contract.CodeStorageKeyForbidden) {
		t.Fatalf("应返回 STORAGE_KEY_FORBIDDEN，实际 %d/%+v", status, env.Error)
	}
}

// TestCompleteChecksumMismatch：上传字节与声明不一致 → CHECKSUM_MISMATCH 且脏对象被删除。
func TestCompleteChecksumMismatch(t *testing.T) {
	f := newFixture(t, upload.DefaultPartSize)
	assetID := mustID(t)
	declared := bytes.Repeat([]byte("a"), 800)
	actual := bytes.Repeat([]byte("b"), 800)
	target := f.requestOriginal(t, assetID, declared, tagHex(0x23))
	put(t, f.client, target.Parts[0].URL, actual)

	status, env := f.call(t, http.MethodPost, "/uploads/"+target.UploadID+"/complete", map[string]any{"parts": []any{}})
	if status != http.StatusConflict || env.Error == nil || env.Error.Code != string(contract.CodeChecksumMismatch) {
		t.Fatalf("应返回 CHECKSUM_MISMATCH，实际 %d/%+v", status, env.Error)
	}
	if _, err := f.store.Stat(context.Background(), upload.StorageKey(f.userID, assetID, "photo", "original")); err == nil {
		t.Fatal("校验失败的对象应被删除")
	}
}

// TestUploadResume：重复申请返回同一 uploadId，并报出已完成分片。
func TestUploadResume(t *testing.T) {
	const partSize = 1 << 20
	f := newFixture(t, partSize)
	assetID := mustID(t)
	data := bytes.Repeat([]byte("z"), 3*partSize+10) // 4 片

	first := f.requestOriginal(t, assetID, data, tagHex(0x31))
	if first.Mode != "multipart" || len(first.Parts) != 4 {
		t.Fatalf("应切成 4 片，实际 mode=%s parts=%d", first.Mode, len(first.Parts))
	}
	// 只传第 1 片，模拟"进程被杀"
	put(t, f.client, first.Parts[0].URL, data[:partSize])

	second := f.requestOriginal(t, assetID, data, tagHex(0x31))
	if second.UploadID != first.UploadID {
		t.Fatalf("续传应复用会话：%s != %s", second.UploadID, first.UploadID)
	}
	if len(second.CompletedParts) != 1 || second.CompletedParts[0] != 1 {
		t.Fatalf("应报出已完成第 1 片，实际 %+v", second.CompletedParts)
	}
	// 剩余分片续传后 complete
	etags := []map[string]any{}
	for _, p := range first.Parts {
		start := (p.N - 1) * partSize
		end := start + partSize
		if end > len(data) {
			end = len(data)
		}
		if p.N == 1 {
			etags = append(etags, map[string]any{"n": 1, "etag": "resumed"})
			continue
		}
		put(t, f.client, p.URL, data[start:end])
		etags = append(etags, map[string]any{"n": p.N, "etag": "x"})
	}
	status, env := f.call(t, http.MethodPost, "/uploads/"+first.UploadID+"/complete", map[string]any{"parts": etags})
	if status != http.StatusOK {
		t.Fatalf("complete 状态 %d: %+v", status, env.Error)
	}
}

// TestDedupeReuse：同库重复素材命中秒传，不新建素材、不重复计费；重放同样幂等。
func TestDedupeReuse(t *testing.T) {
	f := newFixture(t, upload.DefaultPartSize)
	assetID := mustID(t)
	data := bytes.Repeat([]byte("d"), 600)
	f.completeAndCommit(t, assetID, data, tagHex(0x41), nil)

	// 第二张图（不同 assetId）但同样 dedupeTag → 秒传复用已有素材
	other := mustID(t)
	target := f.requestOriginal(t, other, data, tagHex(0x41))
	if !target.Reused || target.AssetID != assetID ||
		target.StorageKey != upload.StorageKey(f.userID, assetID, "photo", "original") {
		t.Fatalf("应命中秒传并指向已有素材的对象: %+v", target)
	}
	res := f.commitAsset(t, other, data, tagHex(0x41), nil)
	if !res.Assets[0].Reused || res.Assets[0].AssetID != assetID {
		t.Fatalf("应返回已有素材 ID: %+v", res.Assets[0])
	}
	lib, _ := f.q.GetLibrary(context.Background(), f.libID)
	if lib.AssetCount != 1 || lib.UsedBytes != int64(len(data)) {
		t.Fatalf("秒传不应重复计费: count=%d used=%d", lib.AssetCount, lib.UsedBytes)
	}
	// 重放同一条 assets:batch：仍然幂等
	again := f.commitAsset(t, assetID, data, tagHex(0x41), nil)
	if !again.Assets[0].Reused || again.Assets[0].AssetID != assetID {
		t.Fatalf("重放应幂等: %+v", again.Assets[0])
	}
}

// TestPurgeAsset：彻底删除顺序（快照置不可用 → 删对象 → 删行 → 清引用）。
func TestPurgeAsset(t *testing.T) {
	f := newFixture(t, upload.DefaultPartSize)
	ctx := context.Background()
	assetID := mustID(t)
	data := bytes.Repeat([]byte("p"), 700)
	f.completeAndCommit(t, assetID, data, tagHex(0x51), nil)

	albumID := mustID(t)
	if _, err := f.q.CreateAlbum(ctx, dbgen.CreateAlbumParams{
		ID: albumID, OwnerUserID: f.userID, NameCt: []byte("ct"), NameAlg: "xchacha20p1305-1",
		KeyEpoch: 1, HistoryPolicy: "full", AccessMode: "members", Seq: 1,
	}); err != nil {
		t.Fatalf("造相册失败: %v", err)
	}
	if err := f.q.InsertAlbumMember(ctx, dbgen.InsertAlbumMemberParams{
		AlbumID: albumID, UserID: f.userID, Role: "owner", State: "active", JoinedEpoch: 1, Seq: 1,
	}); err != nil {
		t.Fatalf("造成员失败: %v", err)
	}
	if err := f.q.UpsertAlbumItem(ctx, dbgen.UpsertAlbumItemParams{
		AlbumID: albumID, AssetID: assetID, AddedBy: f.userID, WrappedFk: []byte("fk"),
		KeyEpoch: 1, Seq: 1,
	}); err != nil {
		t.Fatalf("造条目失败: %v", err)
	}
	linkID := mustID(t)
	if _, err := f.q.CreateShareLink(ctx, dbgen.CreateShareLinkParams{
		ID: linkID, AlbumID: albumID, CreatedBy: f.userID, SnapshotItemCount: 1,
		SnapshotBytes: int64(len(data)), ExpiresAt: pgtype.Timestamptz{Time: time.Now().Add(24 * time.Hour), Valid: true}, Seq: 1,
	}); err != nil {
		t.Fatalf("造分享链接失败: %v", err)
	}
	if err := f.q.InsertShareLinkItem(ctx, dbgen.InsertShareLinkItemParams{
		LinkID: linkID, AssetID: assetID, Variant: "thumb", WrappedFk: []byte("wrapped"),
		Alg: "xchacha20p1305-1",
	}); err != nil {
		t.Fatalf("造快照条目失败: %v", err)
	}

	runner := jobs.New(f.pool, f.q, f.store, "test")
	if err := runner.PurgeAsset(ctx, assetID, f.libID); err != nil {
		t.Fatalf("purge 失败: %v", err)
	}

	if _, err := f.q.GetAssetInLibrary(ctx, dbgen.GetAssetInLibraryParams{ID: assetID, LibraryID: f.libID}); err == nil {
		t.Fatal("素材行应已删除")
	}
	files, _ := f.q.ListAssetFiles(ctx, assetID)
	resources, _ := f.q.ListAssetResources(ctx, assetID)
	if len(files) != 0 || len(resources) != 0 {
		t.Fatalf("子行应已清空: files=%d resources=%d", len(files), len(resources))
	}
	if _, err := f.store.Stat(ctx, upload.StorageKey(f.userID, assetID, "photo", "original")); err == nil {
		t.Fatal("对象应已删除")
	}
	items, err := f.q.ListShareLinkItems(ctx, linkID)
	if err != nil || len(items) != 1 {
		t.Fatalf("快照行必须保留: %v %+v", err, items)
	}
	if items[0].State != "unavailable" || items[0].WrappedFk != nil || !items[0].UnavailableAt.Valid {
		t.Fatalf("快照行应为不可用且密钥已销毁: %+v", items[0])
	}
	album, _ := f.q.GetAlbum(ctx, albumID)
	if album.ItemCount != 0 {
		t.Fatalf("相册条目应清理: itemCount=%d", album.ItemCount)
	}
	lib, _ := f.q.GetLibrary(ctx, f.libID)
	if lib.UsedBytes != 0 || lib.AssetCount != 0 {
		t.Fatalf("配额应回退: used=%d count=%d", lib.UsedBytes, lib.AssetCount)
	}
}

// TestFirstBackup3000 是"首次备份 3000 张不崩"的服务端侧验收：
// 60 批 × 50 个素材，全部走真实 HTTP（申请 → 直传 → 完成 → 入账）。
func TestFirstBackup3000(t *testing.T) {
	if testing.Short() {
		t.Skip("跳过大体量用例（-short）")
	}
	f := newFixture(t, upload.DefaultPartSize)
	const total = 3000
	const perBatch = upload.MaxBatchAssets

	var accepted int
	for start := 0; start < total; start += perBatch {
		end := start + perBatch
		if end > total {
			end = total
		}
		assets := make([]map[string]any, 0, end-start)
		for i := start; i < end; i++ {
			assetID := mustID(t)
			data := []byte(fmt.Sprintf("photo-%05d-%s", i, strings.Repeat("q", 200)))
			target := f.requestOriginal(t, assetID, data, tagHex(i))
			put(t, f.client, target.Parts[0].URL, data)
			res := f.callComplete(t, target.UploadID)
			if !res {
				t.Fatalf("第 %d 张 complete 失败", i)
			}
			assets = append(assets, map[string]any{
				"assetId": assetID, "mediaType": "photo", "source": "camera", "dedupeTag": tagHex(i),
				"files": []map[string]any{{
					"resourceRole": "photo", "variant": "original",
					"ciphertextSize": len(data), "ciphertextSha256": sha(data),
					"header":    base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 24)),
					"chunkSize": 65536, "plaintextSize": len(data) - 20, "contentType": "image/jpeg",
				}},
			})
		}
		status, env := f.call(t, http.MethodPost, "/assets:batch", map[string]any{"assets": assets})
		if status != http.StatusOK {
			t.Fatalf("第 %d 批入账失败 %d: %+v", start/perBatch, status, env.Error)
		}
		var res upload.CommitResult
		_ = json.Unmarshal(env.Data, &res)
		accepted += res.Accepted + res.Reused
	}
	if accepted != total {
		t.Fatalf("应有 %d 张入账，实际 %d", total, accepted)
	}
	count, err := f.q.CountActiveAssets(context.Background(), f.libID)
	if err != nil || count != total {
		t.Fatalf("库内素材数不符: %d (%v)", count, err)
	}
}

// TestPresignRateLimited：同一用户超过 20 req/s 的预签名请求要被限流（§5.5）。
func TestPresignRateLimited(t *testing.T) {
	f := newFixtureWithLimiter(t, upload.DefaultPartSize, ratelimit.NewMemory())
	assetID := mustID(t)
	data := bytes.Repeat([]byte("r"), 300)
	var last int
	var lastCode string
	for i := 0; i < 25; i++ {
		status, env := f.call(t, http.MethodPost, "/uploads:batch", map[string]any{
			"items": []map[string]any{{
				"assetId": assetID, "variant": "original", "resourceRole": "photo",
				"ciphertextSize": len(data), "ciphertextSha256": sha(data),
				"chunkSize": 65536, "dedupeTag": tagHex(0x61),
			}},
		})
		last = status
		if env.Error != nil {
			lastCode = env.Error.Code
		}
		if status == http.StatusTooManyRequests {
			break
		}
	}
	if last != http.StatusTooManyRequests || lastCode != string(contract.CodeRateLimited) {
		t.Fatalf("应触发限流，实际 %d/%s", last, lastCode)
	}
}

func (f *fixture) callComplete(t *testing.T, uploadID string) bool {
	t.Helper()
	status, _ := f.call(t, http.MethodPost, "/uploads/"+uploadID+"/complete", map[string]any{"parts": []any{}})
	return status == http.StatusOK
}

// TestAssetReadLivePhotoRawByteExact 是 §8.15「一字节不差」的服务端侧验收：
// Live Photo(photo+live_video) 与 RAW+JPEG 各自独立成资源，读回字节逐字节一致；
// 派生变体走 asset_files，同样能读回。
func TestAssetReadLivePhotoRawByteExact(t *testing.T) {
	f := newFixture(t, upload.DefaultPartSize)
	assetID := mustID(t)
	tag := tagHex(0x71)

	photo := bytes.Repeat([]byte("P"), 900)
	live := bytes.Repeat([]byte("V"), 1200)
	raw := bytes.Repeat([]byte("R"), 1500)
	thumb := bytes.Repeat([]byte("T"), 120)

	// 四个槽位：三个原始资源 + 一个派生变体
	slots := []struct {
		role, variant string
		data          []byte
	}{
		{"photo", "original", photo},
		{"live_video", "original", live},
		{"raw", "original", raw},
		{"photo", "thumb", thumb},
	}
	for _, s := range slots {
		status, env := f.call(t, http.MethodPost, "/uploads:batch", map[string]any{
			"items": []map[string]any{{
				"assetId": assetID, "variant": s.variant, "resourceRole": s.role,
				"ciphertextSize": len(s.data), "ciphertextSha256": sha(s.data),
				"chunkSize": 65536, "dedupeTag": tag,
			}},
		})
		if status != http.StatusOK {
			t.Fatalf("%s/%s 申请失败 %d: %+v", s.role, s.variant, status, env.Error)
		}
		var targets []upload.UploadTarget
		_ = json.Unmarshal(env.Data, &targets)
		put(t, f.client, targets[0].Parts[0].URL, s.data)
		if !f.callComplete(t, targets[0].UploadID) {
			t.Fatalf("%s/%s complete 失败", s.role, s.variant)
		}
	}

	header := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{8}, 24))
	files := []map[string]any{}
	for _, s := range slots {
		files = append(files, map[string]any{
			"resourceRole": s.role, "variant": s.variant,
			"ciphertextSize": len(s.data), "ciphertextSha256": sha(s.data),
			"header": header, "chunkSize": 65536,
			"plaintextSize": len(s.data) - 40,
			"contentType":   map[string]string{"photo": "image/heic", "live_video": "video/quicktime", "raw": "image/x-canon-cr3"}[s.role],
		})
	}
	status, env := f.call(t, http.MethodPost, "/assets:batch", map[string]any{
		"assets": []map[string]any{{
			"assetId": assetID, "mediaType": "photo", "source": "camera",
			"dedupeTag": tag, "takenAt": "2026-11-02T08:31:12Z", "files": files,
		}},
	})
	if status != http.StatusOK {
		t.Fatalf("入账失败 %d: %+v", status, env.Error)
	}

	status, env = f.call(t, http.MethodGet, "/assets/"+assetID, nil)
	if status != http.StatusOK {
		t.Fatalf("读取素材失败 %d: %+v", status, env.Error)
	}
	var detail upload.AssetDetail
	if err := json.Unmarshal(env.Data, &detail); err != nil {
		t.Fatalf("解析详情失败: %v", err)
	}
	if len(detail.Slots) != 4 {
		t.Fatalf("应有 4 个槽位，实际 %d: %+v", len(detail.Slots), detail.Slots)
	}
	if detail.VerifyState != "pending" {
		t.Fatalf("未跑 worker 前应为 pending，实际 %s", detail.VerifyState)
	}

	// 每个槽位都下载回来逐字节比对
	expect := map[string][]byte{}
	for _, s := range slots {
		expect[s.role+"/"+s.variant] = s.data
	}
	for _, slot := range detail.Slots {
		want := expect[slot.Role+"/"+slot.Variant]
		if want == nil {
			t.Fatalf("未知槽位: %s", slot.Role+"/"+slot.Variant)
		}
		resp, err := f.client.Get(slot.URL)
		if err != nil {
			t.Fatalf("下载失败: %v", err)
		}
		got, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("下载状态 %d, err=%v", resp.StatusCode, err)
		}
		if !bytes.Equal(got, want) {
			t.Fatalf("%s 字节不一致：期望 %d 字节，实际 %d", slot.Role+"/"+slot.Variant, len(want), len(got))
		}
	}
}

// TestVerifyDetectsTamperedObject：对象被删/被改后，worker 必须把 verify_state 置 mismatch，
// 从而挡住"本地清理"（§8.15.3）。
func TestVerifyDetectsTamperedObject(t *testing.T) {
	f := newFixture(t, upload.DefaultPartSize)
	ctx := context.Background()
	assetID := mustID(t)
	data := bytes.Repeat([]byte("m"), 800)
	res := f.completeAndCommit(t, assetID, data, tagHex(0x81), nil)
	if res.Accepted != 1 {
		t.Fatalf("入账失败: %+v", res)
	}

	runner := jobs.New(f.pool, f.q, f.store, "test")
	if err := runner.VerifyAsset(ctx, assetID, f.libID); err != nil {
		t.Fatalf("复核失败: %v", err)
	}
	ok, _ := f.q.GetAssetInLibrary(ctx, dbgen.GetAssetInLibraryParams{ID: assetID, LibraryID: f.libID})
	if ok.VerifyState != "verified" {
		t.Fatalf("对象完好时应置 verified，实际 %s", ok.VerifyState)
	}

	// 直接篡改对象字节（模拟存储侧损坏），并把状态改回 pending 再复核
	key := upload.StorageKey(f.userID, assetID, "photo", "original")
	if _, err := f.q.SetAssetVerifyState(ctx, dbgen.SetAssetVerifyStateParams{
		ID: assetID, VerifyState: "pending", LibraryID: f.libID,
	}); err != nil {
		t.Fatalf("重置状态失败: %v", err)
	}
	if _, _, err := f.store.HandlePut(key, 0, bytes.NewReader(bytes.Repeat([]byte("x"), 10))); err != nil {
		t.Fatalf("篡改对象失败: %v", err)
	}

	if err := runner.VerifyAsset(ctx, assetID, f.libID); err != nil {
		t.Fatalf("复核失败: %v", err)
	}
	bad, _ := f.q.GetAssetInLibrary(ctx, dbgen.GetAssetInLibraryParams{ID: assetID, LibraryID: f.libID})
	if bad.VerifyState != "mismatch" {
		t.Fatalf("篡改后应置 mismatch，实际 %s", bad.VerifyState)
	}
}
