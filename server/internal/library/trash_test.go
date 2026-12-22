package library_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"testing"

	"github.com/well-time/well-time/server/db/dbtest"
	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/jobs"
	"github.com/well-time/well-time/server/internal/library"
)

func decodeMutate(t *testing.T, env envelope) library.MutateResult {
	t.Helper()
	var out library.MutateResult
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析批量结果失败: %v: %s", err, env.Data)
	}
	return out
}

func decodeTrash(t *testing.T, env envelope) library.TrashPage {
	t.Helper()
	var page library.TrashPage
	if err := json.Unmarshal(env.Data, &page); err != nil {
		t.Fatalf("解析回收站失败: %v: %s", err, env.Data)
	}
	return page
}

func contains(ids []string, want string) bool {
	for _, id := range ids {
		if id == want {
			return true
		}
	}
	return false
}

func decodeChanges(t *testing.T, env envelope) library.ChangesPage {
	t.Helper()
	var page library.ChangesPage
	if err := json.Unmarshal(env.Data, &page); err != nil {
		t.Fatalf("解析变更失败: %v: %s", err, env.Data)
	}
	return page
}

// usage 拉一次用量（用于校验删除与恢复都不影响配额口径）。
func (f *fixture) usage(t *testing.T) library.Usage {
	t.Helper()
	status, env := f.get(t, "/library/usage")
	if status != http.StatusOK {
		t.Fatalf("用量状态 %d: %+v", status, env.Error)
	}
	var out library.Usage
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析用量失败: %v", err)
	}
	return out
}

// seedForeignAsset 在**另一个用户**的库里落一张素材，用于验证越权整批拒绝。
func (f *fixture) seedForeignAsset(t *testing.T) string {
	t.Helper()
	otherUser, otherLib := dbtest.SeedUser(t, context.Background(), f.q)
	assetID := dbtest.MustID(t)
	if _, err := f.q.CreateAsset(context.Background(), dbgen.CreateAssetParams{
		ID: assetID, LibraryID: otherLib, UploaderUserID: otherUser,
		MediaType: "photo", Source: "camera",
		DedupeTag: []byte(fmt.Sprintf("%032s", assetID)), HashAlg: contract.HashAlgBLAKE3256,
		CiphertextSize: 128, VerifyState: "verified", Seq: 1,
	}); err != nil {
		t.Fatalf("建他人素材失败: %v", err)
	}
	return assetID
}

// fakeID 造一个格式合法（16 字符 Crockford Base32）但库里不存在的 ID。
func fakeID(i int) string {
	const alphabet = contract.IDAlphabet
	out := make([]byte, contract.IDLength)
	for pos := contract.IDLength - 1; pos >= 0; pos-- {
		out[pos] = alphabet[i%len(alphabet)]
		i /= len(alphabet)
	}
	return string(out)
}

// TestTrashRestoreSync 覆盖回收站的用户入口：
// 删除后立刻从宫格消失（并下发墓碑）、回收站能看到且带剩余天数、恢复后回到宫格。
func TestTrashRestoreSync(t *testing.T) {
	f := newFixture(t)
	a := f.seedAsset(t, seedOpts{takenAt: "2026-11-02T08:00:00Z", verified: true})
	b := f.seedAsset(t, seedOpts{takenAt: "2026-11-02T09:00:00Z", verified: true})
	c := f.seedAsset(t, seedOpts{takenAt: "2026-11-03T09:00:00Z"})

	status, env := f.post(t, "/library/assets:trash", map[string]any{"assetIds": []string{a, b}})
	if status != http.StatusOK {
		t.Fatalf("删除状态 %d: %+v", status, env.Error)
	}
	res := decodeMutate(t, env)
	if len(res.Updated) != 2 || len(res.Skipped) != 0 || res.PurgeAfter == "" {
		t.Fatalf("删除结果不符: %+v", res)
	}

	// 宫格里只剩第三天那张，且总数同步减一
	_, env = f.get(t, "/library/assets?groupBy=day&limit=10")
	page := decodePage(t, env)
	if len(page.Items) != 1 || page.Items[0].AssetID != c || page.TotalCount != 1 {
		t.Fatalf("删除后宫格不符: %d 项 total=%d", len(page.Items), page.TotalCount)
	}

	// 回收站：两条，剩余天数约 60 天（向上取整，不会提前显示 0）
	_, env = f.get(t, "/library/trash?limit=10")
	trash := decodeTrash(t, env)
	if len(trash.Items) != 2 || trash.TotalCount != 2 {
		t.Fatalf("回收站条数不符: %d total=%d", len(trash.Items), trash.TotalCount)
	}
	first := trash.Items[0]
	if first.DaysLeft < library.AssetRetentionDays-1 || first.DaysLeft > library.AssetRetentionDays {
		t.Fatalf("剩余天数不符: %d", first.DaysLeft)
	}
	if first.DedupeTag == "" || first.TakenDay == "" {
		t.Fatalf("回收站条目缺少解密所需元数据: %+v", first)
	}

	// 变更日志：两条 delete（state=trashed），客户端据此就地摘除
	_, env = f.get(t, "/sync/changes?since=0&limit=100")
	changes := decodeChanges(t, env)
	deletes := 0
	for _, ch := range changes.Changes {
		if ch.EntityID == a || ch.EntityID == b {
			if ch.Op != "delete" {
				t.Fatalf("删除应下发 delete，实际 %s", ch.Op)
			}
			if ch.State != "trashed" {
				t.Fatalf("墓碑里的 state 应为 trashed，实际 %q", ch.State)
			}
			deletes++
		}
	}
	if deletes != 2 {
		t.Fatalf("应下发 2 条删除变更，实际 %d", deletes)
	}

	// 重复删除是幂等成功：不报错、全进 skipped
	status, env = f.post(t, "/library/assets:trash", map[string]any{"assetIds": []string{a}})
	if status != http.StatusOK {
		t.Fatalf("重复删除应 200，实际 %d", status)
	}
	if again := decodeMutate(t, env); len(again.Updated) != 0 || !contains(again.Skipped, a) {
		t.Fatalf("重复删除应全部跳过: %+v", again)
	}

	// 恢复：回到宫格，拍摄时间与分组不变
	status, env = f.post(t, "/library/assets:restore", map[string]any{"assetIds": []string{a}})
	if status != http.StatusOK {
		t.Fatalf("恢复状态 %d: %+v", status, env.Error)
	}
	if restored := decodeMutate(t, env); len(restored.Updated) != 1 {
		t.Fatalf("恢复结果不符: %+v", restored)
	}
	_, env = f.get(t, "/library/assets?groupBy=day&limit=10")
	page = decodePage(t, env)
	if page.TotalCount != 2 {
		t.Fatalf("恢复后总数应为 2，实际 %d", page.TotalCount)
	}
	var back bool
	for _, item := range page.Items {
		if item.AssetID == a {
			back = true
			if item.TakenDay != "2026-11-02" {
				t.Fatalf("恢复后分组应保持 2026-11-02，实际 %s", item.TakenDay)
			}
		}
	}
	if !back {
		t.Fatal("恢复的素材没有回到宫格")
	}
	_, env = f.get(t, "/library/trash?limit=10")
	if trash = decodeTrash(t, env); len(trash.Items) != 1 || trash.Items[0].AssetID != b {
		t.Fatalf("恢复后回收站应只剩 1 条: %+v", trash.Items)
	}
}

// TestTrashRejectsBadInput 覆盖入参与越权：空数组、超量、非法 ID、别人的素材。
func TestTrashRejectsBadInput(t *testing.T) {
	f := newFixture(t)
	mine := f.seedAsset(t, seedOpts{takenAt: "2026-11-02T08:00:00Z"})

	if status, env := f.post(t, "/library/assets:trash", map[string]any{"assetIds": []string{}}); status != http.StatusPreconditionFailed {
		t.Fatalf("空数组应 412，实际 %d %+v", status, env.Error)
	}
	if status, _ := f.post(t, "/library/assets:trash", map[string]any{"assetIds": []string{"bad id"}}); status != http.StatusPreconditionFailed {
		t.Fatalf("非法 ID 应 412，实际 %d", status)
	}
	tooMany := make([]string, 0, library.MaxMutateIDs+1)
	for i := 0; i <= library.MaxMutateIDs; i++ {
		tooMany = append(tooMany, fakeID(i))
	}
	if status, _ := f.post(t, "/library/assets:trash", map[string]any{"assetIds": tooMany}); status != http.StatusPreconditionFailed {
		t.Fatalf("超量应 412，实际 %d", status)
	}

	// 别人的素材：整批拒绝，绝不"部分成功"
	other := f.seedForeignAsset(t)
	status, env := f.post(t, "/library/assets:trash", map[string]any{"assetIds": []string{mine, other}})
	if status != http.StatusForbidden || env.Error == nil || env.Error.Code != "ASSET_NOT_IN_LIBRARY" {
		t.Fatalf("越权应 403 ASSET_NOT_IN_LIBRARY，实际 %d %+v", status, env.Error)
	}
	_, env = f.get(t, "/library/assets?limit=10")
	if page := decodePage(t, env); page.TotalCount != 1 {
		t.Fatalf("越权请求不得产生副作用，总数应仍为 1，实际 %d", page.TotalCount)
	}

	// 宫格里的素材不允许一步彻底删除
	status, env = f.post(t, "/library/assets:purge", map[string]any{"assetIds": []string{mine}})
	if status != http.StatusOK {
		t.Fatalf("清空应 200（幂等跳过），实际 %d", status)
	}
	if res := decodeMutate(t, env); len(res.Updated) != 0 || !contains(res.Skipped, mine) {
		t.Fatalf("未入回收站的素材应被跳过: %+v", res)
	}
}

// TestPurgeRemovesAssetAndObjects 覆盖"清空回收站"：
// 入队 → worker 删对象与行 → 宫格与回收站都看不到、用量释放、变更日志留墓碑。
func TestPurgeRemovesAssetAndObjects(t *testing.T) {
	f := newFixture(t)
	assetID := f.uploadAsset(t, bytes.Repeat([]byte("WTCT-purge-"), 32), "original")
	keys, err := f.q.ListStorageObjectsForAsset(context.Background(), assetID)
	if err != nil || len(keys) == 0 {
		t.Fatalf("上传后应有对象台账: %v / %d", err, len(keys))
	}

	if status, env := f.post(t, "/library/assets:trash", map[string]any{"assetIds": []string{assetID}}); status != http.StatusOK {
		t.Fatalf("删除失败: %d %+v", status, env.Error)
	}

	before := f.usage(t).UsedBytes

	status, env := f.post(t, "/library/assets:purge", map[string]any{"assetIds": []string{assetID}})
	if status != http.StatusOK {
		t.Fatalf("清空失败: %d %+v", status, env.Error)
	}
	if res := decodeMutate(t, env); len(res.Updated) != 1 {
		t.Fatalf("清空结果不符: %+v", res)
	}

	runner := jobs.New(f.pool, f.q, f.store, "test-worker")
	if _, err := runner.RunBatch(context.Background(), 10); err != nil {
		t.Fatalf("worker 执行失败: %v", err)
	}

	// 行与对象都没了
	if _, err := f.q.GetAsset(context.Background(), assetID); err == nil {
		t.Fatal("彻底删除后 assets 行仍在")
	}
	for _, obj := range keys {
		if _, err := f.store.Stat(context.Background(), obj.StorageKey); err == nil {
			t.Fatalf("彻底删除后对象仍在: %s", obj.StorageKey)
		}
	}
	_, env = f.get(t, "/library/trash?limit=10")
	if page := decodeTrash(t, env); len(page.Items) != 0 || page.TotalCount != 0 {
		t.Fatalf("彻底删除后回收站应为空: %+v", page.Items)
	}
	if status, env := f.get(t, "/library/assets/"+assetID); status == http.StatusOK {
		t.Fatalf("彻底删除后详情应 404，实际 200 %+v", env.Data)
	}
	if after := f.usage(t).UsedBytes; after >= before {
		t.Fatalf("彻底删除应释放配额：之前 %d，之后 %d", before, after)
	}

	// 变更日志：purged 墓碑
	_, env = f.get(t, "/sync/changes?since=0&limit=200")
	var purged bool
	for _, ch := range decodeChanges(t, env).Changes {
		if ch.EntityID == assetID && ch.Op == "delete" && ch.State == "purged" {
			purged = true
		}
	}
	if !purged {
		t.Fatal("彻底删除应下发 state=purged 的 delete 变更，客户端才能把回收站里的条目摘掉")
	}
}

// TestTrashAutoPurgeAfterRetention 覆盖 60 天到期后的自动清理入口（worker 定时扫描）。
func TestTrashAutoPurgeAfterRetention(t *testing.T) {
	f := newFixture(t)
	assetID := f.seedAsset(t, seedOpts{takenAt: "2026-11-02T08:00:00Z", bytes: 2048})
	if status, env := f.post(t, "/library/assets:trash", map[string]any{"assetIds": []string{assetID}}); status != http.StatusOK {
		t.Fatalf("删除失败: %d %+v", status, env.Error)
	}
	// 把到期时间拨到过去，模拟 60 天已过
	if _, err := f.pool.Exec(context.Background(),
		`UPDATE assets SET purge_after = now() - interval '1 minute' WHERE id = $1`, assetID); err != nil {
		t.Fatalf("拨时间失败: %v", err)
	}

	runner := jobs.New(f.pool, f.q, f.store, "test-worker")
	n, err := runner.EnqueueDuePurges(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("应入队 1 个到期素材，实际 %d err=%v", n, err)
	}
	if _, err := runner.RunBatch(context.Background(), 10); err != nil {
		t.Fatalf("worker 执行失败: %v", err)
	}
	if _, err := f.q.GetAsset(context.Background(), assetID); err == nil {
		t.Fatal("到期素材应被彻底删除")
	}
}
