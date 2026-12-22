package dbtest

import (
	"bytes"
	"context"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgtype"

	"github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
)

// MustID 生成一个合法的 16 字符资源 ID。
func MustID(t *testing.T) string {
	t.Helper()
	id, err := contract.GenerateID()
	if err != nil {
		t.Fatalf("生成 ID 失败: %v", err)
	}
	return id
}

// SeedUser 建一个账号 + 云图库（注册时的最小形状），返回两个 ID。
func SeedUser(t *testing.T, ctx context.Context, q *dbgen.Queries) (userID, libraryID string) {
	t.Helper()
	userID = MustID(t)
	if _, err := q.CreateUser(ctx, dbgen.CreateUserParams{
		ID:                 userID,
		MkSalt:             bytes.Repeat([]byte{0x01}, 32),
		Argon2Params:       []byte(`{"alg":"argon2id","m":131072,"t":4,"p":1}`),
		MkEnvelopeRecovery: bytes.Repeat([]byte{0x02}, 48),
		UkPub:              bytes.Repeat([]byte{0x03}, 32),
		UkPrivWrapped:      bytes.Repeat([]byte{0x04}, 48),
		QuotaBytes:         5368709120,
		QuotaPlan:          "free",
	}); err != nil {
		t.Fatalf("建账号失败: %v", err)
	}

	libraryID = MustID(t)
	if _, err := q.CreateLibrary(ctx, dbgen.CreateLibraryParams{
		ID:         libraryID,
		UserID:     userID,
		LkWrapped:  bytes.Repeat([]byte{0x05}, 48),
		Alg:        contract.AlgXChaCha20Poly1305,
		KeyVersion: 1,
		Seq:        1,
	}); err != nil {
		t.Fatalf("建云图库失败: %v", err)
	}
	return userID, libraryID
}

// SeedAsset 在指定云图库里建一个素材，返回素材 ID。
func SeedAsset(t *testing.T, ctx context.Context, q *dbgen.Queries, libraryID, uploaderID string, dedupeTag []byte) string {
	t.Helper()
	assetID := MustID(t)
	if _, err := q.CreateAsset(ctx, dbgen.CreateAssetParams{
		ID:             assetID,
		LibraryID:      libraryID,
		UploaderUserID: uploaderID,
		MediaType:      "photo",
		Source:         "camera",
		SourceDeviceID: pgtype.Text{String: MustID(t), Valid: true},
		TakenAt:        pgtype.Timestamptz{Time: mustTime(t), Valid: true},
		Width:          pgtype.Int4{Int32: 4032, Valid: true},
		Height:         pgtype.Int4{Int32: 3024, Valid: true},
		DedupeTag:      dedupeTag,
		HashAlg:        contract.HashAlgBLAKE3256,
		TakenTzOffset:  pgtype.Int4{Int32: 480, Valid: true},
		CiphertextSize: 4194304,
		VerifyState:    "pending",
		Seq:            1,
	}); err != nil {
		t.Fatalf("建素材失败: %v", err)
	}
	return assetID
}

// mustTime 返回固定的拍摄时间，避免测试依赖当前时钟。
func mustTime(t *testing.T) time.Time {
	t.Helper()
	ts, err := time.Parse(time.RFC3339, "2026-11-02T08:31:12Z")
	if err != nil {
		t.Fatalf("解析固定时间失败: %v", err)
	}
	return ts
}

// CreateAlbum 建相册并写入 owner 成员行，返回相册 ID。
func CreateAlbum(t *testing.T, ctx context.Context, q *dbgen.Queries, ownerID string) string {
	t.Helper()
	albumID := MustID(t)
	if _, err := q.CreateAlbum(ctx, dbgen.CreateAlbumParams{
		ID:            albumID,
		OwnerUserID:   ownerID,
		NameCt:        bytes.Repeat([]byte{0x11}, 48),
		NameAlg:       contract.AlgXChaCha20Poly1305,
		KeyEpoch:      1,
		HistoryPolicy: "full",
		AccessMode:    "members",
		Seq:           1,
	}); err != nil {
		t.Fatalf("建相册失败: %v", err)
	}
	if err := q.InsertAlbumMember(ctx, dbgen.InsertAlbumMemberParams{
		AlbumID:     albumID,
		UserID:      ownerID,
		Role:        "owner",
		State:       "active",
		JoinedEpoch: 1,
		JoinedAt:    pgtype.Timestamptz{Time: mustTime(t), Valid: true},
		Seq:         1,
	}); err != nil {
		t.Fatalf("写 owner 成员失败: %v", err)
	}
	return albumID
}

// CreateShareLink 建一条无密码的分享链接（冻结快照），返回 linkId。
func CreateShareLink(t *testing.T, ctx context.Context, q *dbgen.Queries, albumID, creatorID string) string {
	t.Helper()
	linkID := MustID(t)
	if _, err := q.CreateShareLink(ctx, dbgen.CreateShareLinkParams{
		ID:                linkID,
		AlbumID:           albumID,
		CreatedBy:         creatorID,
		SnapshotItemCount: 1,
		SnapshotBytes:     1024,
		ExpiresAt:         pgtype.Timestamptz{Time: time.Now().AddDate(0, 0, 7), Valid: true},
		Seq:               1,
	}); err != nil {
		t.Fatalf("建分享链接失败: %v", err)
	}
	return linkID
}

// CreateStory 建一个故事，返回故事 ID。
func CreateStory(t *testing.T, ctx context.Context, q *dbgen.Queries, albumID, creatorID string) string {
	t.Helper()
	storyID := MustID(t)
	if _, err := q.CreateStory(ctx, dbgen.CreateStoryParams{
		ID:        storyID,
		AlbumID:   albumID,
		StoryDate: pgtype.Date{Time: mustTime(t), Valid: true},
		KeyEpoch:  1,
		CreatedBy: creatorID,
		Seq:       1,
	}); err != nil {
		t.Fatalf("建故事失败: %v", err)
	}
	return storyID
}

// AddAlbumItem 把素材加入相册（可指定归属故事，空串表示不归属）。
func AddAlbumItem(t *testing.T, ctx context.Context, q *dbgen.Queries, albumID, assetID, addedBy, storyID string) {
	t.Helper()
	if err := q.UpsertAlbumItem(ctx, dbgen.UpsertAlbumItemParams{
		AlbumID:   albumID,
		AssetID:   assetID,
		AddedBy:   addedBy,
		WrappedFk: bytes.Repeat([]byte{0x22}, 48),
		KeyEpoch:  1,
		StoryID:   pgtype.Text{String: storyID, Valid: storyID != ""},
		Seq:       1,
	}); err != nil {
		t.Fatalf("加相册条目失败: %v", err)
	}
}
