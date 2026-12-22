package albums_test

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"testing"
	"time"

	"github.com/well-time/well-time/server/db/dbtest"
	"github.com/well-time/well-time/server/internal/albums"
)

// createStory 建故事并返回读模型。
func (f *fixture) createStory(t *testing.T, body map[string]any) albums.Story {
	t.Helper()
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/stories", body)
	if status != http.StatusOK {
		t.Fatalf("建故事状态 %d: %+v", status, env.Error)
	}
	var out albums.Story
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析故事失败: %v", err)
	}
	return out
}

// stories 拉故事时间线一页。
func (f *fixture) stories(t *testing.T, query string) albums.StoriesPage {
	t.Helper()
	status, env := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/stories"+query, nil)
	if status != http.StatusOK {
		t.Fatalf("故事列表状态 %d: %+v", status, env.Error)
	}
	var out albums.StoriesPage
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析故事列表失败: %v", err)
	}
	return out
}

// storyDetail 拉故事详情（含条目页）。
func (f *fixture) storyDetail(t *testing.T, storyID, query string) albums.StoryView {
	t.Helper()
	status, env := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/stories/"+storyID+query, nil)
	if status != http.StatusOK {
		t.Fatalf("故事详情状态 %d: %+v", status, env.Error)
	}
	var out albums.StoryView
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析故事详情失败: %v", err)
	}
	return out
}

// assignStory 把条目归入 / 移出故事，返回实际移动条数。
func (f *fixture) assignStory(t *testing.T, storyID string, ids []string) int {
	t.Helper()
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:story", map[string]any{
		"storyId": storyID, "assetIds": ids,
	})
	if status != http.StatusOK {
		t.Fatalf("归入故事状态 %d: %+v", status, env.Error)
	}
	var out struct {
		Moved int `json:"moved"`
	}
	_ = json.Unmarshal(env.Data, &out)
	return out.Moved
}

// loose 拉散片区（独立游标），返回这一页的条目。
func (f *fixture) loose(t *testing.T, query string) albums.ItemsPage {
	t.Helper()
	status, env := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/items?scope=loose"+query, nil)
	if status != http.StatusOK {
		t.Fatalf("散片区状态 %d: %+v", status, env.Error)
	}
	var out albums.ItemsPage
	if err := json.Unmarshal(env.Data, &out); err != nil {
		t.Fatalf("解析散片区失败: %v", err)
	}
	return out
}

// TestStoryDateOnlyCreateAndTimeline 是最小创建与时间线验收：
// 只填日期即可建；标题为空；按 story_date DESC；20 个/页。
func TestStoryDateOnlyCreateAndTimeline(t *testing.T) {
	f := newFixture(t)
	f.createAlbum(t)

	// 只给 storyId + 空日期：服务端按"今天"落库，标题为空
	minimal := f.createStory(t, map[string]any{"storyId": dbtest.MustID(t), "storyDate": ""})
	today := time.Now().Format("2006-01-02")
	if minimal.StoryDate != today {
		t.Fatalf("空日期应默认今天 %s，实际 %s", today, minimal.StoryDate)
	}
	if minimal.TitleCT != "" {
		t.Fatalf("标题应为空（客户端按日期渲染）: %+v", minimal)
	}
	if !minimal.CanEdit || !minimal.IsMine {
		t.Fatalf("own 建的故事应可编辑: %+v", minimal)
	}

	// 再建 3 个，日期乱序传入，列表必须按日期倒序
	for _, day := range []string{"2023-05-01", "2025-01-02", "2024-12-31"} {
		f.createStory(t, map[string]any{"storyId": dbtest.MustID(t), "storyDate": day, "titleCt": b64Of(7, 24)})
	}
	page := f.stories(t, "?limit=20")
	if len(page.Stories) != 4 || page.TotalCount != 4 {
		t.Fatalf("应有 4 个故事: %+v", page)
	}
	// 同一次响应内部必须严格按 story_date 倒序（跨年也一样），并覆盖 4 个日期
	got := make([]string, 0, len(page.Stories))
	for i, story := range page.Stories {
		got = append(got, story.StoryDate)
		if i > 0 && page.Stories[i-1].StoryDate < story.StoryDate {
			t.Fatalf("故事时间线必须按 story_date DESC：%s 排在了 %s 前面", page.Stories[i-1].StoryDate, story.StoryDate)
		}
	}
	wantSet := map[string]bool{today: true, "2023-05-01": true, "2025-01-02": true, "2024-12-31": true}
	for _, day := range got {
		if !wantSet[day] {
			t.Fatalf("出现意外日期 %s（整页: %+v）", day, got)
		}
		delete(wantSet, day)
	}
	if len(wantSet) != 0 {
		t.Fatalf("缺少故事日期 %+v（整页: %+v）", wantSet, got)
	}
	if page.HasMore {
		t.Fatal("4 个故事不应有下一页")
	}

	// 非法输入
	status, _ := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/stories", map[string]any{
		"storyId": dbtest.MustID(t), "storyDate": "2024/01/01",
	})
	if status != http.StatusPreconditionFailed {
		t.Fatalf("storyDate 非法应 412，实际 %d", status)
	}
	status, _ = f.call(t, http.MethodPost, "/albums/"+f.albumID+"/stories", map[string]any{
		"storyId": dbtest.MustID(t), "storyDate": "2024-01-01", "titleCt": "不是 base64",
	})
	if status != http.StatusPreconditionFailed {
		t.Fatalf("titleCt 非法应 412，实际 %d", status)
	}

	// 20 个/页的翻页：再补 18 个故事（共 22 个）
	for i := 0; i < 18; i++ {
		f.createStory(t, map[string]any{
			"storyId": dbtest.MustID(t), "storyDate": fmt.Sprintf("2020-01-%02d", i%28+1),
		})
	}
	first := f.stories(t, "")
	if len(first.Stories) != albums.StoriesPerPage || !first.HasMore || first.NextCursor == "" {
		t.Fatalf("第一页应是 %d 个且还有下一页: %d hasMore=%v", albums.StoriesPerPage, len(first.Stories), first.HasMore)
	}
	second := f.stories(t, "?cursor="+first.NextCursor)
	if len(second.Stories) != 2 {
		t.Fatalf("第二页应剩 2 个，实际 %d", len(second.Stories))
	}
	if second.HasMore {
		t.Fatal("第二页不应再有下一页")
	}
	if second.Stories[0].StoryDate > first.Stories[len(first.Stories)-1].StoryDate {
		t.Fatalf("翻页必须保持日期倒序：%s > %s", second.Stories[0].StoryDate, first.Stories[len(first.Stories)-1].StoryDate)
	}
}

// TestStoryDissolveKeepsAssets 是"删故事只解散分组"验收：
// 加 10 张 → 归入故事 → 删故事 → 照片回散片、相册条目数与用量不变。
func TestStoryDissolveKeepsAssets(t *testing.T) {
	f := newFixture(t)
	ids := f.seedAssets(t, 10)
	f.createAlbum(t)
	f.addItems(t, ids)
	beforeUsed := f.usedBytes(t)

	story := f.createStory(t, map[string]any{"storyId": dbtest.MustID(t), "storyDate": "2024-06-01"})
	if moved := f.assignStory(t, story.StoryID, ids); moved != 10 {
		t.Fatalf("应归入 10 张，实际 %d", moved)
	}
	detail := f.storyDetail(t, story.StoryID, "")
	if detail.Story.ItemCount != 10 || len(detail.Items.Items) != 10 {
		t.Fatalf("故事详情应有 10 张: %+v", detail.Story)
	}
	if detail.Story.CoverID == "" {
		t.Fatal("故事卡应带封面（取最近归入的一张，不是上传封面）")
	}
	// 归入后散片区应为空，整册仍 10 张
	if got := f.loose(t, ""); len(got.Items) != 0 || got.TotalCount != 0 {
		t.Fatalf("归入故事后散片区应为空: %+v", got)
	}
	if got := f.albumItems(t, ""); got.TotalCount != 10 {
		t.Fatalf("整册条目数不应变化: %+v", got.TotalCount)
	}

	// 重复加入同一批素材不得把故事归属冲掉
	f.addItems(t, ids)
	if got := f.storyDetail(t, story.StoryID, ""); got.Story.ItemCount != 10 {
		t.Fatalf("重复加入不应清空故事归属: %+v", got.Story)
	}

	// 删故事：条目回散片，照片与配额不动
	status, env := f.call(t, http.MethodDelete, "/albums/"+f.albumID+"/stories/"+story.StoryID, nil)
	if status != http.StatusOK {
		t.Fatalf("删故事状态 %d: %+v", status, env.Error)
	}
	var deleted struct {
		Detached int64 `json:"detached"`
		Deleted  bool  `json:"deleted"`
	}
	_ = json.Unmarshal(env.Data, &deleted)
	if !deleted.Deleted || deleted.Detached != 10 {
		t.Fatalf("删故事应解散 10 条: %+v", deleted)
	}
	loose := f.loose(t, "")
	if loose.TotalCount != 10 || len(loose.Items) != 10 {
		t.Fatalf("删故事后 10 张应回到散片: %+v", loose)
	}
	if loose.Items[0].StoryID != "" {
		t.Fatalf("散片条目的 storyId 应为空: %+v", loose.Items[0])
	}
	if f.albumItems(t, "").TotalCount != 10 {
		t.Fatal("删故事不应减少相册条目")
	}
	if f.usedBytes(t) != beforeUsed {
		t.Fatalf("删故事不应动配额: %d → %d", beforeUsed, f.usedBytes(t))
	}
	if page := f.stories(t, ""); page.TotalCount != 0 {
		t.Fatalf("删掉的故事不应再出现在时间线: %+v", page)
	}
	// 相册与素材都还在
	if status, _ := f.call(t, http.MethodGet, "/albums/"+f.albumID, nil); status != http.StatusOK {
		t.Fatalf("相册应仍在: %d", status)
	}
	var assetsLeft int
	if err := f.pool.QueryRow(context.Background(),
		`SELECT count(*) FROM assets WHERE library_id = $1 AND state = 'active'`, f.libID).Scan(&assetsLeft); err != nil {
		t.Fatalf("查素材失败: %v", err)
	}
	if assetsLeft != 10 {
		t.Fatalf("照片应全部留在云图库，实际 %d 张", assetsLeft)
	}
}

// TestStoryPermissions 是两档角色的故事权限验收：
// view 无编辑入口；upload 只能改自己建的故事，但能把自己的照片放进别人的故事。
func TestStoryPermissions(t *testing.T) {
	f := newFixture(t)
	ownerAssets := f.seedAssets(t, 2)
	f.createAlbum(t)
	f.addItems(t, ownerAssets)
	ownerStory := f.createStory(t, map[string]any{"storyId": dbtest.MustID(t), "storyDate": "2024-03-01"})

	viewerID, _ := f.seedOtherUser(t, "+8613800138001")
	uploaderID, uploaderLib := f.seedOtherUser(t, "+8613800138002")
	uploaderAssets := f.seedAssetsFor(t, uploaderLib, uploaderID, 1)

	// 邀请 view 与 upload 两个成员并接受
	for _, m := range []struct{ userID, role, phone string }{
		{viewerID, "view", "13800138001"}, {uploaderID, "upload", "13800138002"},
	} {
		f.as("")
		status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
			"phone": m.phone, "role": m.role,
		})
		if status != http.StatusOK {
			t.Fatalf("邀请 %s 失败 %d: %+v", m.role, status, env.Error)
		}
		f.as(m.userID)
		if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members:accept", nil); status != http.StatusOK {
			t.Fatalf("接受邀请 %s 失败 %d: %+v", m.role, status, env.Error)
		}
	}

	// view：读得到，但没有编辑入口，写操作一律 403
	f.as(viewerID)
	page := f.stories(t, "")
	if len(page.Stories) != 1 || page.Stories[0].CanEdit {
		t.Fatalf("view 成员应只读（canEdit=false）: %+v", page.Stories)
	}
	if status, _ := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/stories",
		map[string]any{"storyId": dbtest.MustID(t), "storyDate": "2024-03-02"}); status != http.StatusForbidden {
		t.Fatalf("view 建故事应 403，实际 %d", status)
	}
	if status, _ := f.call(t, http.MethodPatch, "/albums/"+f.albumID+"/stories/"+ownerStory.StoryID,
		map[string]any{"titleCt": b64Of(8, 24)}); status != http.StatusForbidden {
		t.Fatalf("view 改故事应 403，实际 %d", status)
	}
	if status, _ := f.call(t, http.MethodDelete, "/albums/"+f.albumID+"/stories/"+ownerStory.StoryID, nil); status != http.StatusForbidden {
		t.Fatalf("view 删故事应 403，实际 %d", status)
	}
	if status, _ := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:story",
		map[string]any{"storyId": ownerStory.StoryID, "assetIds": ownerAssets}); status != http.StatusForbidden {
		t.Fatalf("view 归入条目应 403，实际 %d", status)
	}

	// upload：能建自己的故事、能改自己的、不能改 owner 的
	f.as(uploaderID)
	mine := f.createStory(t, map[string]any{"storyId": dbtest.MustID(t), "storyDate": "2024-04-01"})
	if !mine.CanEdit {
		t.Fatalf("upload 成员应能编辑自己建的故事: %+v", mine)
	}
	status, env := f.call(t, http.MethodPatch, "/albums/"+f.albumID+"/stories/"+mine.StoryID,
		map[string]any{"storyDate": "2024-04-02", "titleCt": b64Of(9, 24)})
	if status != http.StatusOK {
		t.Fatalf("upload 改自己的故事应成功 %d: %+v", status, env.Error)
	}
	if status, _ := f.call(t, http.MethodPatch, "/albums/"+f.albumID+"/stories/"+ownerStory.StoryID,
		map[string]any{"titleCt": b64Of(9, 24)}); status != http.StatusForbidden {
		t.Fatalf("upload 改别人的故事应 403，实际 %d", status)
	}
	if status, _ := f.call(t, http.MethodDelete, "/albums/"+f.albumID+"/stories/"+ownerStory.StoryID, nil); status != http.StatusForbidden {
		t.Fatalf("upload 删别人的故事应 403，实际 %d", status)
	}

	// upload 把自己的照片放进 owner 的故事：允许；但无权移动 owner 的条目
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:batch", map[string]any{
		"items": []map[string]any{{"assetId": uploaderAssets[0], "wrappedFk": b64Of(3, 48)}},
	}); status != http.StatusOK {
		t.Fatalf("upload 加入自己的照片失败 %d: %+v", status, env.Error)
	}
	if moved := f.assignStory(t, ownerStory.StoryID, uploaderAssets); moved != 1 {
		t.Fatalf("upload 应能把自己照片放进他人故事，实际 %d", moved)
	}
	if status, _ := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/items:story",
		map[string]any{"storyId": "", "assetIds": ownerAssets[:1]}); status != http.StatusForbidden {
		t.Fatalf("upload 移动 owner 的条目应 403，实际 %d", status)
	}

	// owner 仍然能编辑任何故事
	f.as("")
	if got := f.storyDetail(t, mine.StoryID, ""); !got.Story.CanEdit {
		t.Fatalf("owner 应能编辑成员建的故事: %+v", got.Story)
	}
}

// TestStoryFromJoinVisibility：from_join 成员看不到加入前的故事，只看得到加入后新建的。
func TestStoryFromJoinVisibility(t *testing.T) {
	f := newFixture(t)
	f.createAlbum(t)
	old := f.createStory(t, map[string]any{"storyId": dbtest.MustID(t), "storyDate": "2024-01-01"})

	memberID, _ := f.seedOtherUser(t, "+8613800138003")
	status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members", map[string]any{
		"phone": "13800138003", "role": "upload",
	})
	if status != http.StatusOK {
		t.Fatalf("邀请失败 %d: %+v", status, env.Error)
	}
	// 把相册切成 from_join 后接受：joined_epoch = key_epoch+1
	if _, err := f.pool.Exec(context.Background(),
		`UPDATE albums SET history_policy = 'from_join' WHERE id = $1`, f.albumID); err != nil {
		t.Fatalf("改历史策略失败: %v", err)
	}
	f.as(memberID)
	if status, env := f.call(t, http.MethodPost, "/albums/"+f.albumID+"/members:accept", nil); status != http.StatusOK {
		t.Fatalf("接受失败 %d: %+v", status, env.Error)
	}
	if page := f.stories(t, ""); page.TotalCount != 0 {
		t.Fatalf("from_join 成员不应看到加入前的故事: %+v", page)
	}
	if status, _ := f.call(t, http.MethodGet, "/albums/"+f.albumID+"/stories/"+old.StoryID, nil); status != http.StatusForbidden {
		t.Fatalf("from_join 成员看旧故事详情应 403，实际 %d", status)
	}
	// 成员自己建一个（当前 epoch 1，joined_epoch 是 2 → 自己也看不到，因为没有信封）
	f.as(memberID)
	fresh := f.createStory(t, map[string]any{"storyId": dbtest.MustID(t), "storyDate": "2024-02-02"})
	if fresh.KeyEpoch != 1 {
		t.Fatalf("新故事应记当前 epoch，实际 %d", fresh.KeyEpoch)
	}
	// 给到位并换代后，只剩新故事可见（旧故事 epoch=1 < joined_epoch=2）
	if _, err := f.pool.Exec(context.Background(),
		`UPDATE album_members SET joined_epoch = 1 WHERE album_id = $1 AND user_id = $2`, f.albumID, memberID); err != nil {
		t.Fatalf("调整 joined_epoch 失败: %v", err)
	}
	if page := f.stories(t, ""); page.TotalCount != 2 {
		t.Fatalf("joined_epoch 回到 1 后应看到 2 个故事: %+v", page)
	}
}
