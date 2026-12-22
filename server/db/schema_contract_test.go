package db_test

import (
	"context"
	"testing"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/well-time/well-time/server/db/dbtest"
)

// requiredTables 是 ARCHITECTURE §7.2 必须落地的表（附录 E.2-2 点名的 + 配套表）。
var requiredTables = []string{
	"users", "account_identities", "sms_codes", "devices",
	"libraries",
	"albums", "album_members", "album_key_envelopes", "album_password_envelopes", "album_key_requests",
	"assets", "asset_resources", "asset_files",
	"stories", "album_items",
	"share_links", "share_link_items", "share_link_hits",
	"upload_sessions", "storage_objects",
	"tombstones", "changes", "audit_log", "jobs",
}

func TestSchema_RequiredTablesExist(t *testing.T) {
	pool, _ := dbtest.New(t)
	for _, table := range requiredTables {
		var exists bool
		err := pool.QueryRow(context.Background(),
			`SELECT EXISTS (
				SELECT 1 FROM information_schema.tables
				WHERE table_schema = 'public' AND table_name = $1)`, table).Scan(&exists)
		if err != nil {
			t.Fatalf("查询表 %s 失败: %v", table, err)
		}
		if !exists {
			t.Errorf("缺少表 %s", table)
		}
	}
}

type columnMeta struct {
	DataType string
	NotNull  bool
}

func columns(t *testing.T, pool *pgxpool.Pool, table string) map[string]columnMeta {
	t.Helper()
	rows, err := pool.Query(context.Background(),
		`SELECT column_name, data_type, is_nullable
		 FROM information_schema.columns
		 WHERE table_schema = 'public' AND table_name = $1`, table)
	if err != nil {
		t.Fatalf("查询 %s 列信息失败: %v", table, err)
	}
	defer rows.Close()
	out := map[string]columnMeta{}
	for rows.Next() {
		var name, dataType, nullable string
		if err := rows.Scan(&name, &dataType, &nullable); err != nil {
			t.Fatalf("扫描列信息失败: %v", err)
		}
		out[name] = columnMeta{DataType: dataType, NotNull: nullable == "NO"}
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("遍历列信息失败: %v", err)
	}
	return out
}

// TestSchema_ChangesWaterline 施工口径：提交水位列必须是 xid8（P0-8），列名避开系统列 xmin。
func TestSchema_ChangesWaterline(t *testing.T) {
	pool, _ := dbtest.New(t)
	cols := columns(t, pool, "changes")
	waterline, ok := cols["commit_xid"]
	if !ok {
		t.Fatalf("changes 缺少提交水位列 commit_xid，实际列: %v", keys(cols))
	}
	if waterline.DataType != "xid8" {
		t.Errorf("changes.commit_xid 类型 = %s, want xid8", waterline.DataType)
	}
	if !waterline.NotNull {
		t.Error("changes.commit_xid 必须 NOT NULL")
	}
	if _, exists := cols["xmin"]; exists {
		t.Error("不允许名为 xmin 的列（与系统列冲突，PG 会拒绝建表）")
	}
}

// TestSchema_AssetDedupeUnique 秒传依赖 UNIQUE(library_id, dedupe_tag)（P0-7）。
func TestSchema_AssetDedupeUnique(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	userID, libraryID := dbtest.SeedUser(t, ctx, q)
	otherUserID, otherLibraryID := dbtest.SeedUser(t, ctx, q)

	tag := []byte("dedupe-tag-32-bytes-aaaaaaaaaaaa")
	dbtest.SeedAsset(t, ctx, q, libraryID, userID, tag)

	if _, err := pool.Exec(ctx,
		`INSERT INTO assets (id, library_id, uploader_user_id, media_type, dedupe_tag, ciphertext_size, seq)
		 VALUES ($1,$2,$3,'photo',$4,1,1)`,
		dbtest.MustID(t), libraryID, userID, tag); err == nil {
		t.Error("同一库内相同 dedupe_tag 必须被唯一约束拒绝")
	}

	if _, err := pool.Exec(ctx,
		`INSERT INTO assets (id, library_id, uploader_user_id, media_type, dedupe_tag, ciphertext_size, seq)
		 VALUES ($1,$2,$3,'photo',$4,1,1)`,
		dbtest.MustID(t), otherLibraryID, otherUserID, tag); err != nil {
		t.Errorf("跨库相同 dedupe_tag 应允许（去重域只在库内）: %v", err)
	}
}

// TestSchema_StoryShape 故事极简形状（ADR-39）与 key_epoch 必填（P1-6）。
func TestSchema_StoryShape(t *testing.T) {
	pool, _ := dbtest.New(t)
	cols := columns(t, pool, "stories")

	for _, gone := range []string{"place_ct", "ended_at", "cover_asset_id"} {
		if _, exists := cols[gone]; exists {
			t.Errorf("stories 不应有字段 %s（v1.9 已删）", gone)
		}
	}
	if meta, ok := cols["story_date"]; !ok || meta.NotNull == false {
		t.Error("stories.story_date 必须存在且 NOT NULL")
	}
	if meta, ok := cols["key_epoch"]; !ok || !meta.NotNull {
		t.Error("stories.key_epoch 必须存在且 NOT NULL（P1-6，不可回退项）")
	}
	if meta, ok := cols["album_id"]; !ok || !meta.NotNull {
		t.Error("stories.album_id 必须 NOT NULL（故事不能脱离相册）")
	}
}

// TestSchema_RemovedDimensions v2.0/v2.1 明确删除的维度不得复活。
func TestSchema_RemovedDimensions(t *testing.T) {
	pool, _ := dbtest.New(t)

	if _, exists := columns(t, pool, "albums")["privacy_level"]; exists {
		t.Error("albums.privacy_level 在 v2.0 已整体删除")
	}
	if _, exists := columns(t, pool, "share_links")["allow_original"]; exists {
		t.Error("share_links.allow_original 在 v2.0 已删除（分享页永不下发原图）")
	}
	if _, exists := columns(t, pool, "storage_objects")["refcount"]; exists {
		t.Error("storage_objects.refcount 在 v2.1 已删除（秒传复用同一 assetId）")
	}
	if _, exists := columns(t, pool, "assets")["album_id"]; exists {
		t.Error("assets.album_id 会复活'相册即归属域'（R20）")
	}
}

// TestSchema_CiphertextHeader 密文容器头部字段（P0-2）：两个表都必须存 header，且不可为空。
func TestSchema_CiphertextHeader(t *testing.T) {
	pool, _ := dbtest.New(t)
	for _, table := range []string{"asset_resources", "asset_files"} {
		cols := columns(t, pool, table)
		header, ok := cols["header"]
		if !ok {
			t.Errorf("%s 缺少 header 列", table)
			continue
		}
		if header.DataType != "bytea" {
			t.Errorf("%s.header 类型 = %s, want bytea", table, header.DataType)
		}
		if !header.NotNull {
			t.Errorf("%s.header 必须 NOT NULL", table)
		}
		if key, ok := cols["storage_key"]; !ok || !key.NotNull {
			t.Errorf("%s.storage_key 必须存在且 NOT NULL（服务端生成，R33）", table)
		}
		if _, ok := cols["chunk_size"]; !ok {
			t.Errorf("%s 缺少 chunk_size", table)
		}
	}
}

// TestSchema_AlbumItemFK 引用模型：删相册只删引用，删素材才级联；故事被删只置空归属。
func TestSchema_AlbumItemFK(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	userID, libraryID := dbtest.SeedUser(t, ctx, q)
	assetID := dbtest.SeedAsset(t, ctx, q, libraryID, userID, []byte("tag-fk-test-0000000000000000000"))
	albumID := dbtest.CreateAlbum(t, ctx, q, userID)

	storyID := dbtest.CreateStory(t, ctx, q, albumID, userID)
	dbtest.AddAlbumItem(t, ctx, q, albumID, assetID, userID, storyID)

	if _, err := pool.Exec(ctx, `DELETE FROM albums WHERE id = $1`, albumID); err != nil {
		t.Fatalf("删相册失败: %v", err)
	}

	var assetExists bool
	if err := pool.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM assets WHERE id = $1)`, assetID).Scan(&assetExists); err != nil {
		t.Fatalf("查询素材失败: %v", err)
	}
	if !assetExists {
		t.Error("删相册不得删除素材（R21）")
	}

	var itemCount int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM album_items WHERE album_id = $1`, albumID).Scan(&itemCount); err != nil {
		t.Fatalf("查询条目失败: %v", err)
	}
	if itemCount != 0 {
		t.Errorf("删相册应级联删除条目，剩余 %d 条", itemCount)
	}
}

func TestSchema_StoryDeleteSetsItemNull(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	userID, libraryID := dbtest.SeedUser(t, ctx, q)
	assetID := dbtest.SeedAsset(t, ctx, q, libraryID, userID, []byte("tag-story-null-0000000000000000"))
	albumID := dbtest.CreateAlbum(t, ctx, q, userID)
	storyID := dbtest.CreateStory(t, ctx, q, albumID, userID)
	dbtest.AddAlbumItem(t, ctx, q, albumID, assetID, userID, storyID)

	if _, err := pool.Exec(ctx, `DELETE FROM stories WHERE id = $1`, storyID); err != nil {
		t.Fatalf("删故事失败: %v", err)
	}

	var storyRef *string
	var itemAsset string
	if err := pool.QueryRow(ctx,
		`SELECT story_id, asset_id FROM album_items WHERE album_id = $1`, albumID).Scan(&storyRef, &itemAsset); err != nil {
		t.Fatalf("查询条目失败: %v", err)
	}
	if storyRef != nil {
		t.Error("故事被删后 album_items.story_id 应为 NULL（ON DELETE SET NULL）")
	}
	if itemAsset != assetID {
		t.Error("删故事不得删条目")
	}
}

// TestSchema_ShareLinkConstraints 冻结快照 + 30 天上限 + 密码包裹成对出现（§7.2）。
func TestSchema_ShareLinkConstraints(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	userID, _ := dbtest.SeedUser(t, ctx, q)
	albumID := dbtest.CreateAlbum(t, ctx, q, userID)

	// 超过 30 天必须被 CHECK 拒绝。
	_, err := pool.Exec(ctx,
		`INSERT INTO share_links (id, album_id, created_by, snapshot_item_count, snapshot_bytes, expires_at, seq)
		 VALUES ($1,$2,$3,0,0, now() + interval '31 days', 1)`,
		dbtest.MustID(t), albumID, userID)
	if err == nil {
		t.Error("expires_at 超过 30 天必须被拒绝")
	}

	// pwd_salt 与 ck_wrapped_by_pwd 必须成对出现。
	_, err = pool.Exec(ctx,
		`INSERT INTO share_links (id, album_id, created_by, pwd_salt, snapshot_item_count, snapshot_bytes, expires_at, seq)
		 VALUES ($1,$2,$3,'\x01',0,0, now() + interval '7 days', 1)`,
		dbtest.MustID(t), albumID, userID)
	if err == nil {
		t.Error("只有 pwd_salt 没有 ck_wrapped_by_pwd 必须被拒绝")
	}

	// 合法组合。
	if _, err := pool.Exec(ctx,
		`INSERT INTO share_links (id, album_id, created_by, snapshot_item_count, snapshot_bytes, expires_at, seq)
		 VALUES ($1,$2,$3,3,1024, now() + interval '7 days', 1)`,
		dbtest.MustID(t), albumID, userID); err != nil {
		t.Errorf("合法分享链接应可写入: %v", err)
	}
}

// TestSchema_SingleOwner 每个相册恰有一个 active owner（P1-11）。
func TestSchema_SingleOwner(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	userID, _ := dbtest.SeedUser(t, ctx, q)
	otherID, _ := dbtest.SeedUser(t, ctx, q)
	albumID := dbtest.CreateAlbum(t, ctx, q, userID)

	if _, err := pool.Exec(ctx,
		`INSERT INTO album_members (album_id, user_id, role, state, joined_epoch, seq)
		 VALUES ($1,$2,'owner','active',1,1)`, albumID, otherID); err == nil {
		t.Error("同一相册不允许出现第二个 active owner")
	}
}

// TestSchema_AccessModeCheck access_mode 只有两个取值（v2.0 无隐私维度）。
func TestSchema_AccessModeCheck(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	userID, _ := dbtest.SeedUser(t, ctx, q)

	_, err := pool.Exec(ctx,
		`INSERT INTO albums (id, owner_user_id, name_ct, access_mode, seq)
		 VALUES ($1,$2,'\x01','private',1)`, dbtest.MustID(t), userID)
	if err == nil {
		t.Error("access_mode='private' 必须被 CHECK 拒绝")
	}
}

func keys(m map[string]columnMeta) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	return out
}
