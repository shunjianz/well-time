package db_test

import (
	"bytes"
	"context"
	"testing"
	"time"

	"github.com/well-time/well-time/server/db/dbtest"
	"github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
)

// TestQueries_AssetWithResources 覆盖"一个素材多原始资源 + 多变体"的落库形状（P0-6）。
func TestQueries_AssetWithResources(t *testing.T) {
	_, q := dbtest.New(t)
	ctx := context.Background()
	userID, libraryID := dbtest.SeedUser(t, ctx, q)

	assetID := dbtest.SeedAsset(t, ctx, q, libraryID, userID, []byte("tag-multi-resource-00000000000"))

	header := bytes.Repeat([]byte{0xAB}, contract.SecretstreamHeaderLen)
	sha := bytes.Repeat([]byte{0xCD}, 32)

	// Live Photo：photo + live_video 两个原始资源。
	for _, role := range []string{contract.RolePhoto, contract.RoleLiveVideo} {
		if err := q.UpsertAssetResource(ctx, dbgen.UpsertAssetResourceParams{
			AssetID:          assetID,
			Role:             role,
			StorageKey:       "u/xx/" + assetID + "/" + role + ".bin",
			ContentType:      "image/heic",
			PlaintextSize:    1024,
			CiphertextSize:   1024 + int64(contract.ContainerPreambleLen),
			CiphertextSha256: sha,
			Header:           header,
			ChunkSize:        contract.ChunkSizeDefault,
			IsRequired:       true,
		}); err != nil {
			t.Fatalf("写原始资源 %s 失败: %v", role, err)
		}
	}

	// 派生变体：thumb / preview，各自独立 header。
	for _, variant := range []string{contract.VariantThumb, contract.VariantPreview} {
		if err := q.UpsertAssetFile(ctx, dbgen.UpsertAssetFileParams{
			AssetID:          assetID,
			ResourceRole:     contract.RolePhoto,
			Variant:          variant,
			StorageKey:       "u/xx/" + assetID + "/" + variant + ".bin",
			CiphertextSize:   2048,
			CiphertextSha256: sha,
			Header:           header,
			ChunkSize:        contract.ChunkSizeLowEndPhone,
			Alg:              contract.AlgXChaCha20Poly1305,
		}); err != nil {
			t.Fatalf("写变体 %s 失败: %v", variant, err)
		}
	}

	resources, err := q.ListAssetResources(ctx, assetID)
	if err != nil {
		t.Fatalf("列原始资源失败: %v", err)
	}
	if len(resources) != 2 {
		t.Fatalf("原始资源数 = %d, want 2", len(resources))
	}
	for _, r := range resources {
		if len(r.Header) != contract.SecretstreamHeaderLen {
			t.Errorf("%s 的 header 长度 = %d, want %d", r.Role, len(r.Header), contract.SecretstreamHeaderLen)
		}
		if !bytes.Equal(r.CiphertextSha256, sha) {
			t.Errorf("%s 的 ciphertext_sha256 未原样保存", r.Role)
		}
	}

	files, err := q.ListAssetFiles(ctx, assetID)
	if err != nil {
		t.Fatalf("列变体失败: %v", err)
	}
	if len(files) != 2 {
		t.Fatalf("变体数 = %d, want 2", len(files))
	}

	// 幂等更新：同一 (asset, role, variant) 重复写不产生第二行。
	if err := q.UpsertAssetFile(ctx, dbgen.UpsertAssetFileParams{
		AssetID:          assetID,
		ResourceRole:     contract.RolePhoto,
		Variant:          contract.VariantThumb,
		StorageKey:       "u/xx/" + assetID + "/thumb2.bin",
		CiphertextSize:   4096,
		CiphertextSha256: sha,
		Header:           header,
		ChunkSize:        contract.ChunkSizeDefault,
		Alg:              contract.AlgXChaCha20Poly1305,
	}); err != nil {
		t.Fatalf("重复写变体失败: %v", err)
	}
	files, err = q.ListAssetFiles(ctx, assetID)
	if err != nil {
		t.Fatalf("列变体失败: %v", err)
	}
	if len(files) != 2 {
		t.Fatalf("幂等写入后变体数 = %d, want 2", len(files))
	}
}

// TestQueries_VerifyAndFavorite 本地清理的准入门槛与收藏标记（§8.15.3、§7.3 #46）。
func TestQueries_VerifyAndFavorite(t *testing.T) {
	_, q := dbtest.New(t)
	ctx := context.Background()
	userID, libraryID := dbtest.SeedUser(t, ctx, q)
	assetID := dbtest.SeedAsset(t, ctx, q, libraryID, userID, []byte("tag-verify-000000000000000000"))

	asset, err := q.GetAsset(ctx, assetID)
	if err != nil {
		t.Fatalf("取素材失败: %v", err)
	}
	if asset.VerifyState != "pending" || asset.VerifiedAt.Valid {
		t.Errorf("初始状态应为 pending 且 verified_at 为空，实际 %s/%v", asset.VerifyState, asset.VerifiedAt.Valid)
	}
	if asset.HashAlg != contract.HashAlgBLAKE3256 {
		t.Errorf("hash_alg = %s, want %s", asset.HashAlg, contract.HashAlgBLAKE3256)
	}

	if err := q.MarkAssetVerified(ctx, dbgen.MarkAssetVerifiedParams{ID: assetID, LibraryID: libraryID}); err != nil {
		t.Fatalf("置为已校验失败: %v", err)
	}
	asset, err = q.GetAsset(ctx, assetID)
	if err != nil {
		t.Fatalf("取素材失败: %v", err)
	}
	if asset.VerifyState != "verified" || !asset.VerifiedAt.Valid {
		t.Error("校验通过后 verify_state 应为 verified 且 verified_at 有值")
	}

	rows, err := q.SetAssetFavorite(ctx, dbgen.SetAssetFavoriteParams{ID: assetID, LibraryID: libraryID, IsFavorite: true})
	if err != nil {
		t.Fatalf("设收藏失败: %v", err)
	}
	if rows != 1 {
		t.Fatalf("受影响行数 = %d, want 1", rows)
	}

	// 跨库操作必须影响 0 行（服务端不得按客户端给的 library_id 改别人数据，R33）。
	_, otherLibraryID := dbtest.SeedUser(t, ctx, q)
	rows, err = q.SetAssetFavorite(ctx, dbgen.SetAssetFavoriteParams{ID: assetID, LibraryID: otherLibraryID, IsFavorite: false})
	if err != nil {
		t.Fatalf("跨库设收藏失败: %v", err)
	}
	if rows != 0 {
		t.Errorf("跨库更新应影响 0 行，实际 %d", rows)
	}
}

// TestQueries_ChangesVisibility 变更日志只下发已提交的写入（P0-8 的提交水位语义）。
func TestQueries_ChangesVisibility(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	_, libraryID := dbtest.SeedUser(t, ctx, q)

	// 已提交的一条变更立刻可见。
	first, err := q.InsertChange(ctx, dbgen.InsertChangeParams{
		Scope: "library", ScopeID: libraryID, Entity: "asset",
		EntityID: dbtest.MustID(t), Op: "upsert", Payload: []byte(`{"state":"active"}`),
	})
	if err != nil {
		t.Fatalf("写变更失败: %v", err)
	}
	got, err := q.ListChangesSince(ctx, dbgen.ListChangesSinceParams{
		Scope: "library", ScopeID: libraryID, SinceSeq: 0, RowLimit: 100,
	})
	if err != nil {
		t.Fatalf("读变更失败: %v", err)
	}
	if len(got) != 1 || got[0].Seq != first.Seq {
		t.Fatalf("已提交变更应可见，got %d 条", len(got))
	}

	// 另一个事务里未提交的变更不可见；提交后可见。
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatalf("开启事务失败: %v", err)
	}
	qtx := q.WithTx(tx)
	pending, err := qtx.InsertChange(ctx, dbgen.InsertChangeParams{
		Scope: "library", ScopeID: libraryID, Entity: "asset",
		EntityID: dbtest.MustID(t), Op: "delete", Payload: nil,
	})
	if err != nil {
		t.Fatalf("事务内写变更失败: %v", err)
	}
	if pending.Seq <= first.Seq {
		t.Fatalf("变更 seq 必须单调递增: %d <= %d", pending.Seq, first.Seq)
	}

	got, err = q.ListChangesSince(ctx, dbgen.ListChangesSinceParams{
		Scope: "library", ScopeID: libraryID, SinceSeq: 0, RowLimit: 100,
	})
	if err != nil {
		t.Fatalf("读变更失败: %v", err)
	}
	if len(got) != 1 {
		t.Fatalf("未提交的变更不应下发，实际返回 %d 条", len(got))
	}

	if err := tx.Commit(ctx); err != nil {
		t.Fatalf("提交事务失败: %v", err)
	}
	got, err = q.ListChangesSince(ctx, dbgen.ListChangesSinceParams{
		Scope: "library", ScopeID: libraryID, SinceSeq: 0, RowLimit: 100,
	})
	if err != nil {
		t.Fatalf("读变更失败: %v", err)
	}
	if len(got) != 2 {
		t.Fatalf("提交后应看到 2 条变更，实际 %d 条", len(got))
	}
	if got[1].Op != "delete" || got[1].EntityID == "" {
		t.Errorf("删除也走同一日志（op=delete），实际 %+v", got[1])
	}

	// 游标推进后不再重复下发。
	got, err = q.ListChangesSince(ctx, dbgen.ListChangesSinceParams{
		Scope: "library", ScopeID: libraryID, SinceSeq: got[len(got)-1].Seq, RowLimit: 100,
	})
	if err != nil {
		t.Fatalf("读变更失败: %v", err)
	}
	if len(got) != 0 {
		t.Errorf("游标之后不应再有变更，实际 %d 条", len(got))
	}
}

// TestQueries_AlbumItemsIdempotent 重复加入同一素材是幂等更新，不产生第二行（§7.4 ③b）。
func TestQueries_AlbumItemsIdempotent(t *testing.T) {
	_, q := dbtest.New(t)
	ctx := context.Background()
	userID, libraryID := dbtest.SeedUser(t, ctx, q)
	assetID := dbtest.SeedAsset(t, ctx, q, libraryID, userID, []byte("tag-album-item-0000000000000"))
	albumID := dbtest.CreateAlbum(t, ctx, q, userID)

	dbtest.AddAlbumItem(t, ctx, q, albumID, assetID, userID, "")
	dbtest.AddAlbumItem(t, ctx, q, albumID, assetID, userID, "")

	count, err := q.CountAlbumItems(ctx, albumID)
	if err != nil {
		t.Fatalf("数条目失败: %v", err)
	}
	if count != 1 {
		t.Fatalf("条目数 = %d, want 1", count)
	}
}

// TestQueries_ListLibraryAssets 宫格主查询排序：按拍摄时间倒序、同时间按 id 倒序。
func TestQueries_ListLibraryAssets(t *testing.T) {
	pool, q := dbtest.New(t)
	ctx := context.Background()
	userID, libraryID := dbtest.SeedUser(t, ctx, q)

	older := dbtest.SeedAsset(t, ctx, q, libraryID, userID, []byte("tag-order-old-0000000000000000"))
	newer := dbtest.SeedAsset(t, ctx, q, libraryID, userID, []byte("tag-order-new-0000000000000000"))

	if _, err := pool.Exec(ctx, `UPDATE assets SET taken_at = $2::timestamptz WHERE id = $1`,
		older, time.Now().AddDate(-1, 0, 0)); err != nil {
		t.Fatalf("改拍摄时间失败: %v", err)
	}

	rows, err := q.ListLibraryAssets(ctx, dbgen.ListLibraryAssetsParams{LibraryID: libraryID, Limit: 10})
	if err != nil {
		t.Fatalf("列素材失败: %v", err)
	}
	if len(rows) != 2 {
		t.Fatalf("素材数 = %d, want 2", len(rows))
	}
	if rows[0].ID != newer {
		t.Errorf("第一条应为最新素材，实际 %s", rows[0].ID)
	}
}
