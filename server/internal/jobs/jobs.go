// Package jobs 是 api 侧写进 jobs 表、worker 侧消费的异步任务（§7.2 用 Outbox 代替 MQ）。
//
// Phase 0-4 两个任务：
//   - verify_asset：复核对象真实存在、大小与哈希与台账一致，通过才置 verify_state='verified'
//     ——这是"本地清理"的唯一准入条件（§8.15.3）；
//   - purge_asset：素材回收站到期后的彻底删除，顺序固定（§8.10 删除顺序 ⑤）：
//     置分享快照 unavailable → 删对象 → 删 asset_files/asset_resources → 删 assets 行 → 删残留引用。
package jobs

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/platform/objectstore"
)

// 任务类型。
const (
	KindVerifyAsset = "verify_asset"
	KindPurgeAsset  = "purge_asset"
	// KindPurgeAlbum 是相册回收站到期（或手动清空）后的彻底删除：只删相册行与引用，
	// 素材、对象与配额一概不动（§8.10：删相册不释放任何字节）。
	KindPurgeAlbum = "purge_album"
)

// MaxAttempts 是任务的最大尝试次数。
const MaxAttempts = 3

// Runner 负责取任务并执行。
type Runner struct {
	pool  *pgxpool.Pool
	q     *dbgen.Queries
	store objectstore.Store
	who   string
}

// New 构造 Runner；who 是 worker 标识（写进 jobs.locked_by）。
func New(pool *pgxpool.Pool, q *dbgen.Queries, store objectstore.Store, who string) *Runner {
	return &Runner{pool: pool, q: q, store: store, who: who}
}

// RunBatch 取至多 limit 个到点任务并执行，返回处理数量。
func (r *Runner) RunBatch(ctx context.Context, limit int) (int, error) {
	var jobs []dbgen.Jobs
	err := pgx.BeginFunc(ctx, r.pool, func(tx pgx.Tx) error {
		q := r.q.WithTx(tx)
		rows, err := q.PickJobs(ctx, int32(limit))
		if err != nil {
			return err
		}
		for _, j := range rows {
			if _, err := q.LockJob(ctx, dbgen.LockJobParams{ID: j.ID, LockedBy: pgtype.Text{String: r.who, Valid: true}}); err != nil {
				return err
			}
			jobs = append(jobs, j)
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	for _, j := range jobs {
		if err := r.handle(ctx, j); err != nil {
			slog.Error("任务执行失败", slog.Int64("job", j.ID), slog.String("kind", j.Kind), slog.String("err", err.Error()))
			if _, ferr := r.q.RetryJob(ctx, dbgen.RetryJobParams{
				ID: j.ID, Attempts: MaxAttempts,
				Secs: backoffSeconds(j.Attempts + 1),
			}); ferr != nil {
				return len(jobs), ferr
			}
			continue
		}
		if _, err := r.q.FinishJob(ctx, j.ID); err != nil {
			return len(jobs), err
		}
	}
	return len(jobs), nil
}

func backoffSeconds(attempts int32) float64 {
	// 1s → 2s → 4s …上限 5 分钟（§5.3 退避口径），带轻微抖动由数据库端无需精确
	sec := 1 << uint(attempts-1)
	if sec > 300 {
		sec = 300
	}
	return float64(sec)
}

func (r *Runner) handle(ctx context.Context, j dbgen.Jobs) error {
	switch j.Kind {
	case KindVerifyAsset:
		var p struct {
			AssetID   string `json:"assetId"`
			LibraryID string `json:"libraryId"`
		}
		if err := json.Unmarshal(j.Payload, &p); err != nil {
			return fmt.Errorf("payload 解析失败: %w", err)
		}
		return r.VerifyAsset(ctx, p.AssetID, p.LibraryID)
	case KindPurgeAsset:
		var p struct {
			AssetID   string `json:"assetId"`
			LibraryID string `json:"libraryId"`
		}
		if err := json.Unmarshal(j.Payload, &p); err != nil {
			return fmt.Errorf("payload 解析失败: %w", err)
		}
		return r.PurgeAsset(ctx, p.AssetID, p.LibraryID)
	case KindPurgeAlbum:
		var p struct {
			AlbumID string `json:"albumId"`
		}
		if err := json.Unmarshal(j.Payload, &p); err != nil {
			return fmt.Errorf("payload 解析失败: %w", err)
		}
		return r.PurgeAlbum(ctx, p.AlbumID)
	default:
		// 未知任务不重试，直接当成功丢弃：避免不认识的 kind 把队列堵死
		slog.Warn("未知任务类型，已跳过", slog.String("kind", j.Kind))
		return nil
	}
}

// VerifyAsset 复核一个素材的全部对象与必需资源（§8.15.3）。
func (r *Runner) VerifyAsset(ctx context.Context, assetID, libraryID string) error {
	asset, err := r.q.GetAssetInLibrary(ctx, dbgen.GetAssetInLibraryParams{ID: assetID, LibraryID: libraryID})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil // 素材已被删除，任务自然收敛
	}
	if err != nil {
		return err
	}
	if asset.State != "active" {
		return nil
	}
	// 幂等：已完成校验的素材不重复跑
	if asset.VerifyState == "verified" && asset.VerifiedAt.Valid {
		return nil
	}

	resources, err := r.q.ListAssetResources(ctx, assetID)
	if err != nil {
		return err
	}
	files, err := r.q.ListAssetFiles(ctx, assetID)
	if err != nil {
		return err
	}
	if len(resources) == 0 {
		return r.setVerifyState(ctx, assetID, libraryID, "mismatch")
	}
	for _, res := range resources {
		if err := r.checkObject(ctx, res.StorageKey, res.CiphertextSize, res.CiphertextSha256); err != nil {
			slog.Warn("资源校验失败", slog.String("asset", assetID), slog.String("role", res.Role), slog.String("err", err.Error()))
			return r.setVerifyState(ctx, assetID, libraryID, "mismatch")
		}
	}
	for _, f := range files {
		if err := r.checkObject(ctx, f.StorageKey, f.CiphertextSize, f.CiphertextSha256); err != nil {
			slog.Warn("变体校验失败", slog.String("asset", assetID), slog.String("variant", f.Variant), slog.String("err", err.Error()))
			return r.setVerifyState(ctx, assetID, libraryID, "mismatch")
		}
	}
	return r.setVerifyState(ctx, assetID, libraryID, "verified")
}

func (r *Runner) checkObject(ctx context.Context, key string, wantSize int64, wantSHA []byte) error {
	info, err := r.store.Stat(ctx, key)
	if err != nil {
		return fmt.Errorf("对象 %s 不可读: %w", key, err)
	}
	if info.Size != wantSize {
		return fmt.Errorf("对象 %s 大小不符：台账 %d，实际 %d", key, wantSize, info.Size)
	}
	if len(info.SHA256) > 0 && len(wantSHA) > 0 {
		if len(info.SHA256) != len(wantSHA) {
			return fmt.Errorf("对象 %s 哈希长度不符", key)
		}
		for i := range wantSHA {
			if info.SHA256[i] != wantSHA[i] {
				return fmt.Errorf("对象 %s 哈希不符", key)
			}
		}
	}
	return nil
}

// setVerifyState 写复核结论并**同步下发一条 upsert 变更**（§7.3 #14）。
//
// 不复核事件的话，客户端只能靠轮询整页列表才知道"这张变已备份了"，
// 而"已备份"正是清理本机文件的准入条件（§8.15.3），不能靠猜。
func (r *Runner) setVerifyState(ctx context.Context, assetID, libraryID, state string) error {
	return pgx.BeginFunc(ctx, r.pool, func(tx pgx.Tx) error {
		q := r.q.WithTx(tx)
		rows, err := q.SetAssetVerifyState(ctx, dbgen.SetAssetVerifyStateParams{
			ID: assetID, VerifyState: state, LibraryID: libraryID,
		})
		if err != nil {
			return err
		}
		if rows == 0 {
			return nil
		}
		payload, err := json.Marshal(map[string]string{"state": "active", "verifyState": state})
		if err != nil {
			return err
		}
		_, err = q.InsertChange(ctx, dbgen.InsertChangeParams{
			Scope: "library", ScopeID: libraryID, Entity: "asset", EntityID: assetID,
			Op: "upsert", Payload: payload,
		})
		return err
	})
}

// PurgeAsset 彻底删除一个素材（顺序固定，见包注释）。
func (r *Runner) PurgeAsset(ctx context.Context, assetID, libraryID string) error {
	asset, err := r.q.GetAssetInLibrary(ctx, dbgen.GetAssetInLibraryParams{ID: assetID, LibraryID: libraryID})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}

	objects, err := r.q.ListStorageObjectsForAsset(ctx, assetID)
	if err != nil {
		return err
	}

	// ① 分享快照先置不可用（行保留，页面显示"该内容已不可用"）
	if _, err := r.q.MarkShareLinkItemsUnavailableByAsset(ctx, assetID); err != nil {
		return err
	}
	// ② 删对象：失败就整体重试；此时业务状态未回滚，用户看到的一致（§8.10 补偿规则）
	for _, obj := range objects {
		if err := r.store.Delete(ctx, obj.StorageKey); err != nil {
			return fmt.Errorf("删除对象 %s 失败: %w", obj.StorageKey, err)
		}
	}

	// ③ 删行 + 记账 + 事件
	return pgx.BeginFunc(ctx, r.pool, func(tx pgx.Tx) error {
		q := r.q.WithTx(tx)
		seqRow, err := q.BumpLibrarySeq(ctx, libraryID)
		if err != nil {
			return err
		}
		if _, err := q.DeleteAssetFiles(ctx, assetID); err != nil {
			return err
		}
		if _, err := q.DeleteAssetResources(ctx, assetID); err != nil {
			return err
		}
		if _, err := q.DeleteAlbumItemsByAsset(ctx, assetID); err != nil {
			return err
		}
		for _, obj := range objects {
			if _, err := q.DeleteStorageObject(ctx, obj.StorageKey); err != nil {
				return err
			}
		}
		if _, err := q.DeleteUploadSessionsByAsset(ctx, assetID); err != nil {
			return err
		}
		if _, err := q.DeleteAssetRow(ctx, dbgen.DeleteAssetRowParams{ID: assetID, LibraryID: libraryID}); err != nil {
			return err
		}
		if _, err := q.AddLibraryUsage(ctx, dbgen.AddLibraryUsageParams{
			DeltaBytes: -asset.CiphertextSize, DeltaAssets: -1, ID: libraryID,
		}); err != nil {
			return err
		}
		if err := q.InsertTombstone(ctx, dbgen.InsertTombstoneParams{
			Scope: "library", ScopeID: libraryID, Entity: "asset", EntityID: assetID, Seq: seqRow,
		}); err != nil {
			return err
		}
		if _, err := q.InsertChange(ctx, dbgen.InsertChangeParams{
			Scope: "library", ScopeID: libraryID, Entity: "asset", EntityID: assetID,
			Op: "delete", Payload: []byte(`{"state":"purged"}`),
		}); err != nil {
			return err
		}
		return nil
	})
}

// EnqueuePurge 把素材彻底删除任务入队（立即到期）。
//
// 抽成包级函数是因为删除接口只有 `*dbgen.Queries`、没有对象存储：
// 顺序（分享快照 → 对象 → 行）仍然只由 worker 的 PurgeAsset 保证，接口只负责入队。
func EnqueuePurge(ctx context.Context, q *dbgen.Queries, assetID, libraryID string) error {
	payload, err := json.Marshal(map[string]string{"assetId": assetID, "libraryId": libraryID})
	if err != nil {
		return err
	}
	_, err = q.EnqueueJob(ctx, dbgen.EnqueueJobParams{
		Kind: KindPurgeAsset, Payload: payload, RunAfter: pgtype.Timestamptz{Time: time.Now(), Valid: true},
	})
	return err
}

// EnqueuePurge 由删除接口或定时扫描调用：到期的回收站素材入队。
func (r *Runner) EnqueuePurge(ctx context.Context, assetID, libraryID string) error {
	return EnqueuePurge(ctx, r.q, assetID, libraryID)
}

// PurgeAlbum 彻底删除一个相册（回收站到期或手动清空）。
//
// 素材不动：`album_items` 与成员/信封随 `albums` 行级联删除，云图库里的照片、
// 对象与 `used_bytes` 完全不受影响（§8.10 的口径）。
func (r *Runner) PurgeAlbum(ctx context.Context, albumID string) error {
	rows, err := r.q.DeleteAlbumRow(ctx, albumID)
	if err != nil {
		return err
	}
	if rows == 0 {
		return nil // 已经不在了，任务收敛
	}
	return nil
}

// EnqueueDuePurges 扫描回收站到期素材并入队（供 worker 的定时任务调用）。
func (r *Runner) EnqueueDuePurges(ctx context.Context, limit int32) (int, error) {
	due, err := r.q.ListDuePurgeAssets(ctx, limit)
	if err != nil {
		return 0, err
	}
	for _, a := range due {
		if err := r.EnqueuePurge(ctx, a.ID, a.LibraryID); err != nil {
			return 0, err
		}
	}
	return len(due), nil
}

// EnqueueDueAlbumPurges 扫描回收站到期相册并入队（相册 30 天）。
func (r *Runner) EnqueueDueAlbumPurges(ctx context.Context, limit int32) (int, error) {
	due, err := r.q.ListDuePurgeAlbums(ctx, limit)
	if err != nil {
		return 0, err
	}
	for _, a := range due {
		payload, err := json.Marshal(map[string]string{"albumId": a.ID})
		if err != nil {
			return 0, err
		}
		if _, err := r.q.EnqueueJob(ctx, dbgen.EnqueueJobParams{
			Kind: KindPurgeAlbum, Payload: payload,
			RunAfter: pgtype.Timestamptz{Time: time.Now(), Valid: true},
		}); err != nil {
			return 0, err
		}
	}
	return len(due), nil
}
