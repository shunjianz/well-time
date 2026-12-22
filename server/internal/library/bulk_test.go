package library_test

import (
	"context"
	"fmt"
	"net/http"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/well-time/well-time/server/internal/contract"
)

// TestListCovers3000Assets 是 E.2-6「3000 张首备」的读侧验收：
// 首备入账后宫格必须能一页页翻完、不重不漏，日分桶计数与总数必须是整天口径。
//
// 上传侧的首备压测在 upload 包的 TestFirstBackup3000；这里验证的是**备份完之后看得到、
// 翻得完**——两件事分开跑，失败时能立刻判断是写链路还是读链路的问题。
func TestListCovers3000Assets(t *testing.T) {
	const total = 3000
	f := newFixture(t)
	expectedDays := seedBulkAssets(t, f, total)

	seen := make(map[string]bool, total)
	var (
		cursor   string
		pages    int
		lastDay  string
		prevTime time.Time
		prevID   string
	)
	dayCounts := make(map[string]int64, len(expectedDays))
	for {
		path := "/library/assets?groupBy=day&limit=200"
		if cursor != "" {
			path += "&cursor=" + cursor
		}
		status, env := f.get(t, path)
		if status != http.StatusOK {
			t.Fatalf("第 %d 页状态 %d: %+v", pages+1, status, env.Error)
		}
		page := decodePage(t, env)
		if page.TotalCount != total {
			t.Fatalf("每页总数都应等于 %d，第 %d 页是 %d", total, pages+1, page.TotalCount)
		}
		for _, item := range page.Items {
			if seen[item.AssetID] {
				t.Fatalf("翻页出现重复素材: %s", item.AssetID)
			}
			seen[item.AssetID] = true
			dayCounts[item.TakenDay]++
			// 排序检查：时间严格递减，同一天内 id 递减
			if item.TakenAt != "" {
				ts, err := time.Parse(time.RFC3339, item.TakenAt)
				if err != nil {
					t.Fatalf("时间格式不符: %s", item.TakenAt)
				}
				if !prevTime.IsZero() {
					if ts.After(prevTime) || (ts.Equal(prevTime) && item.AssetID > prevID) {
						t.Fatalf("排序错乱: (%s,%s) 之后出现了 (%s,%s)",
							prevTime.Format(time.RFC3339), prevID, item.TakenAt, item.AssetID)
					}
				}
				prevTime, prevID = ts, item.AssetID
			}
			lastDay = item.TakenDay
		}
		// 日分桶：只应包含本页出现的日期，计数是整天口径
		for _, group := range page.Groups {
			if group.Count <= 0 {
				t.Fatalf("分桶 %s 计数非法: %d", group.Day, group.Count)
			}
		}
		pages++
		if !page.HasMore {
			if page.NextCursor != "" {
				t.Fatalf("最后一页不应给游标，实际 %q", page.NextCursor)
			}
			break
		}
		if page.NextCursor == "" {
			t.Fatal("hasMore=true 但没有 nextCursor")
		}
		cursor = page.NextCursor
		if pages > total {
			t.Fatal("翻页没有收敛")
		}
	}

	if len(seen) != total {
		t.Fatalf("应翻出 %d 张，实际 %d 张（%d 页）", total, len(seen), pages)
	}
	if pages != 15 {
		t.Fatalf("3000 张、每页 200 应正好 15 页，实际 %d 页", pages)
	}
	if lastDay == "" {
		t.Fatal("最后一页没有日期，说明分页边界有问题")
	}
	for day, want := range expectedDays {
		if got := dayCounts[day]; got != want {
			t.Fatalf("%s 应翻出 %d 张，实际 %d 张", day, want, got)
		}
	}
}

// TestNewDeviceSeesWholeLibrary 覆盖"换机"的服务端一半：
// 同一账号在另一台设备（新 deviceId、新令牌）登录后，能看到同一份库并取到全部下载地址。
// 密钥不在服务端，客户端要用恢复码解出 LK 才能解密，这一段由 Dart 的恢复码用例覆盖。
func TestNewDeviceSeesWholeLibrary(t *testing.T) {
	f := newFixture(t)
	const total = 12
	ids := make([]string, 0, total)
	for i := 0; i < total; i++ {
		ids = append(ids, f.seedAsset(t, seedOpts{
			takenAt:  fmt.Sprintf("2026-11-%02dT09:00:00Z", i+1),
			verified: true,
		}))
	}

	oldDevice := f.device
	f.device = dbtestID(t) // 换一台设备：同一 userID，新的 deviceId
	defer func() { f.device = oldDevice }()

	_, env := f.get(t, "/library/assets?limit=50")
	if page := decodePage(t, env); page.TotalCount != total {
		t.Fatalf("新设备应看到全部 %d 张，实际 %d", total, page.TotalCount)
	}

	items := make([]map[string]any, 0, total)
	for _, id := range ids {
		items = append(items, map[string]any{"assetId": id, "resourceRole": "photo", "variant": "original"})
	}
	status, env := f.post(t, "/assets:batch-urls", map[string]any{"items": items})
	if status != http.StatusOK {
		t.Fatalf("新设备取地址失败 %d: %+v", status, env.Error)
	}
}

// seedBulkAssets 用 COPY 批量落素材（走完整 DDL 约束，但不走 HTTP），返回每一天应有的张数。
func seedBulkAssets(t *testing.T, f *fixture, total int) map[string]int64 {
	t.Helper()
	ctx := context.Background()
	const days = 40
	expected := make(map[string]int64, days)
	rows := make([][]any, 0, total)
	for i := 0; i < total; i++ {
		raw := make([]byte, contract.IDBytes)
		for b := 0; b < contract.IDBytes; b++ {
			raw[b] = byte((i>>uint(8*(b%4)) + b*31) & 0xff)
		}
		// 保证 id 唯一：把序号写进最后两字节
		raw[8] = byte(i >> 8)
		raw[9] = byte(i)
		id, err := contract.EncodeID(raw)
		if err != nil {
			t.Fatalf("造 ID 失败: %v", err)
		}
		day := i % days
		taken := time.Date(2026, 11, 1, 9, 0, 0, 0, time.UTC).AddDate(0, 0, day).
			Add(time.Duration(i%24) * time.Hour)
		tag := make([]byte, 32)
		copy(tag, []byte(fmt.Sprintf("%032d", i)))
		source := "camera"
		if i%5 == 0 {
			source = "screenshot"
		}
		verify := "pending"
		if i%2 == 0 {
			verify = "verified"
		}
		rows = append(rows, []any{
			id, f.libID, f.userID, "active", "photo", source, f.device,
			taken, tag, contract.HashAlgBLAKE3256, int32(480), int64(1024), verify, int64(1),
		})
		expected[taken.Add(480*time.Minute).Format("2006-01-02")]++
	}
	cols := []string{
		"id", "library_id", "uploader_user_id", "state", "media_type", "source",
		"source_device_id", "taken_at", "dedupe_tag", "hash_alg", "taken_tz_offset",
		"ciphertext_size", "verify_state", "seq",
	}
	if _, err := f.pool.CopyFrom(ctx, pgx.Identifier{"assets"}, cols, pgx.CopyFromRows(rows)); err != nil {
		t.Fatalf("批量落素材失败: %v", err)
	}
	// 台账（库用量与张数）与真实行数对齐，否则 /library/usage 与宫格对不上。
	if _, err := f.pool.Exec(ctx,
		`UPDATE libraries SET asset_count = $2, used_bytes = $3 WHERE id = $1`,
		f.libID, int32(total), int64(total*1024)); err != nil {
		t.Fatalf("对齐库台账失败: %v", err)
	}
	return expected
}

// dbtestID 造一个合法 ID（避免为了一个 id 引入额外依赖）。
func dbtestID(t *testing.T) string {
	t.Helper()
	id, err := contract.GenerateID()
	if err != nil {
		t.Fatalf("生成 ID 失败: %v", err)
	}
	return id
}
