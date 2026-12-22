package db_test

import (
	"context"
	"testing"

	"github.com/well-time/well-time/server/db/dbtest"
	"github.com/well-time/well-time/server/db/gen"
)

// TestSchema_ShareLinkItemsSoftUnavailable P1-8：快照行不随素材级联删除，改为标 unavailable。
func TestSchema_ShareLinkItemsSoftUnavailable(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	userID, libraryID := dbtest.SeedUser(t, ctx, q)
	albumID := dbtest.CreateAlbum(t, ctx, q, userID)
	assetID := dbtest.SeedAsset(t, ctx, q, libraryID, userID, []byte("tag-share-item-00000000000000"))

	link := dbtest.CreateShareLink(t, ctx, q, albumID, userID)
	if err := q.InsertShareLinkItem(ctx, dbgen.InsertShareLinkItemParams{
		LinkID:    link,
		AssetID:   assetID,
		Variant:   "preview",
		WrappedFk: []byte("wrapped-fk-48-bytes-aaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
		Alg:       "xchacha20p1305-1",
	}); err != nil {
		t.Fatalf("写快照条目失败: %v", err)
	}

	// 素材被彻底删除：快照行必须仍在（不再有 ON DELETE CASCADE）。
	if _, err := pool.Exec(ctx, `DELETE FROM assets WHERE id = $1`, assetID); err != nil {
		t.Fatalf("删除素材失败: %v", err)
	}
	items, err := q.ListShareLinkItems(ctx, link)
	if err != nil {
		t.Fatalf("读快照条目失败: %v", err)
	}
	if len(items) != 1 {
		t.Fatalf("快照条目数 = %d, want 1（行必须保留）", len(items))
	}
	if items[0].State != "active" {
		t.Errorf("初始状态 = %q, want active", items[0].State)
	}

	// worker 的标记动作：置 unavailable 并记时间。
	rows, err := q.MarkShareLinkItemsUnavailableByAsset(ctx, assetID)
	if err != nil {
		t.Fatalf("标记不可用失败: %v", err)
	}
	if rows != 1 {
		t.Fatalf("标记行数 = %d, want 1", rows)
	}
	items, err = q.ListShareLinkItems(ctx, link)
	if err != nil {
		t.Fatalf("读快照条目失败: %v", err)
	}
	if items[0].State != "unavailable" || !items[0].UnavailableAt.Valid {
		t.Errorf("应标记 unavailable 且记录时间，实际 %q/%v", items[0].State, items[0].UnavailableAt.Valid)
	}
	count, err := q.CountShareLinkItemsByState(ctx, dbgen.CountShareLinkItemsByStateParams{LinkID: link, State: "active"})
	if err != nil {
		t.Fatalf("统计失败: %v", err)
	}
	if count != 0 {
		t.Errorf("active 条目数 = %d, want 0", count)
	}
}

// TestSchema_ShareLinkItemStateCheck state 与 unavailable_at 必须成对出现。
func TestSchema_ShareLinkItemStateCheck(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	userID, libraryID := dbtest.SeedUser(t, ctx, q)
	albumID := dbtest.CreateAlbum(t, ctx, q, userID)
	assetID := dbtest.SeedAsset(t, ctx, q, libraryID, userID, []byte("tag-share-state-0000000000000"))
	link := dbtest.CreateShareLink(t, ctx, q, albumID, userID)

	// 标 unavailable 却没有时间：被 CHECK 拒绝
	_, err := pool.Exec(ctx,
		`INSERT INTO share_link_items (link_id, asset_id, variant, wrapped_fk, state)
		 VALUES ($1,$2,'thumb','\x01','unavailable')`, link, assetID)
	if err == nil {
		t.Error("unavailable 但缺 unavailable_at 必须被拒绝")
	}

	// 非法 state 取值
	_, err = pool.Exec(ctx,
		`INSERT INTO share_link_items (link_id, asset_id, variant, wrapped_fk, state)
		 VALUES ($1,$2,'thumb','\x01','gone')`, link, assetID)
	if err == nil {
		t.Error("非法 state 必须被拒绝")
	}
}
