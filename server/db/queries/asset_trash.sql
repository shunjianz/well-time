-- 素材回收站（§8.10）：素材 60 天、相册 30 天。
--
-- 入回收站只改 state，**不释放字节**：used_bytes 由 purge 时扣减，容量页的「回收站占用」
-- 与库里真实占用一致（用户看到的是"还能清出多少"，不是"已经省了多少"）。

-- name: TrashAssets :execrows
UPDATE assets
SET state = 'trashed',
    trashed_at = now(),
    purge_after = now() + make_interval(days => sqlc.arg(retention_days)::int),
    updated_at = now()
WHERE library_id = sqlc.arg(library_id)
  AND state = 'active'
  AND id = ANY(sqlc.arg(ids)::char(16)[]);

-- name: RestoreAssets :execrows
UPDATE assets
SET state = 'active',
    trashed_at = NULL,
    purge_after = NULL,
    updated_at = now()
WHERE library_id = sqlc.arg(library_id)
  AND state = 'trashed'
  AND id = ANY(sqlc.arg(ids)::char(16)[]);

-- 批量操作前的一次性归属校验：少一个 id 就说明调用者越权，整批拒绝，
-- 不做"部分成功"（与 assets:batch-urls 同一口径）。
-- name: ListAssetStatesInLibrary :many
SELECT id, state, verify_state, purge_after
FROM assets
WHERE library_id = sqlc.arg(library_id) AND id = ANY(sqlc.arg(ids)::char(16)[]);

-- 回收站列表：按 trashed_at 倒序键集分页（排序键是"什么时候删的"，不是拍摄时间）。
-- name: ListTrashedAssetsPage :many
SELECT
  a.id,
  a.media_type,
  a.source,
  a.source_device_id,
  a.taken_at,
  a.verify_state,
  a.ciphertext_size,
  a.trashed_at,
  a.purge_after,
  encode(a.dedupe_tag, 'hex') AS dedupe_tag,
  a.hash_alg,
  (
    ((COALESCE(a.taken_at, a.created_at) AT TIME ZONE 'UTC')
      + make_interval(mins => COALESCE(a.taken_tz_offset, 0)))::date
  ) AS taken_day,
  ARRAY(SELECT DISTINCT r.role FROM asset_resources r WHERE r.asset_id = a.id)::text[] AS resource_roles,
  ARRAY(SELECT DISTINCT af.variant FROM asset_files af WHERE af.asset_id = a.id)::text[] AS variants
FROM assets a
WHERE a.library_id = sqlc.arg(library_id)
  AND a.state = 'trashed'
  AND (
    sqlc.narg(before_trashed_at)::timestamptz IS NULL
    OR (a.trashed_at, a.id) < (sqlc.narg(before_trashed_at)::timestamptz, sqlc.narg(before_id)::char(16))
  )
ORDER BY a.trashed_at DESC, a.id DESC
LIMIT sqlc.arg(row_limit);
