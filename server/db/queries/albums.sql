-- 相册：叙事容器，只持有引用（§8.0）。Phase 0 只落契约级读写。

-- name: CreateAlbum :one
INSERT INTO albums (
    id, owner_user_id, name_ct, name_alg, key_epoch, history_policy, access_mode, seq
) VALUES (
    $1, $2, $3, $4, $5, $6, $7, $8
) RETURNING *;

-- name: GetAlbum :one
SELECT * FROM albums WHERE id = $1;

-- name: InsertAlbumMember :exec
INSERT INTO album_members (album_id, user_id, role, state, joined_epoch, invited_by, joined_at, seq)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8);

-- name: GetAlbumMember :one
SELECT * FROM album_members WHERE album_id = $1 AND user_id = $2;

-- name: ListAlbumMembers :many
SELECT * FROM album_members WHERE album_id = $1 ORDER BY joined_at NULLS LAST, user_id;

-- name: UpsertAlbumKeyEnvelope :exec
INSERT INTO album_key_envelopes (album_id, user_id, epoch, wrapped_ak, alg, created_by)
VALUES ($1, $2, $3, $4, $5, $6)
ON CONFLICT (album_id, user_id, epoch) DO UPDATE SET
    wrapped_ak = EXCLUDED.wrapped_ak,
    alg = EXCLUDED.alg,
    created_by = EXCLUDED.created_by,
    created_at = now();

-- name: ListAlbumKeyEnvelopesForUser :many
-- 只返回 epoch >= joined_epoch 的信封（P1-7）。
SELECT e.* FROM album_key_envelopes e
JOIN album_members m ON m.album_id = e.album_id AND m.user_id = e.user_id
WHERE e.album_id = $1 AND e.user_id = $2 AND e.epoch >= m.joined_epoch
ORDER BY e.epoch;

-- 相册条目：引用，不是归属；重复加入是幂等更新（§7.4 ③b）。
-- name: UpsertAlbumItem :exec
INSERT INTO album_items (album_id, asset_id, added_by, wrapped_fk, key_epoch, story_id, seq)
VALUES ($1, $2, $3, $4, $5, $6, $7)
ON CONFLICT (album_id, asset_id) DO UPDATE SET
    wrapped_fk = EXCLUDED.wrapped_fk,
    key_epoch = EXCLUDED.key_epoch,
    story_id = EXCLUDED.story_id,
    seq = EXCLUDED.seq,
    state = 'active',
    removed_at = NULL,
    removed_by = NULL,
    removed_reason = NULL;

-- name: ListAlbumItems :many
SELECT * FROM album_items
WHERE album_id = $1 AND state = 'active'
ORDER BY added_at DESC, asset_id DESC
LIMIT $2;

-- name: CountAlbumItems :one
SELECT count(*)::bigint AS count FROM album_items WHERE album_id = $1 AND state = 'active';

-- ---------------------------------------------------------------- 相册（Phase 1-1：owner 单成员）

-- name: GetAlbumForMember :one
-- 只有活跃成员能看到相册本体（后续邀请轮次里同一查询即可支持多成员）。
SELECT a.*, m.role AS member_role, m.joined_epoch AS member_joined_epoch
FROM albums a
JOIN album_members m ON m.album_id = a.id AND m.user_id = sqlc.arg(user_id) AND m.state = 'active'
WHERE a.id = sqlc.arg(id) AND a.state <> 'purged';

-- name: ListAlbumsForUser :many
-- 「我创建的 / 我加入的」两栏：按角色切分，回收站与已删除的不出现。
-- item_count 直接取列（写入时在同一事务里重算），避免列表页每行一次子查询。
SELECT a.*, m.role AS member_role,
  (SELECT count(*) FROM album_items i WHERE i.album_id = a.id AND i.state = 'active')::bigint AS active_item_count
FROM albums a
JOIN album_members m ON m.album_id = a.id
WHERE m.user_id = sqlc.arg(user_id)
  AND m.state = 'active'
  AND a.state = 'active'
  AND (
    (sqlc.arg(scope)::text = 'created' AND m.role = 'owner')
    OR (sqlc.arg(scope)::text = 'joined' AND m.role <> 'owner')
  )
ORDER BY a.updated_at DESC, a.id DESC
LIMIT sqlc.arg(row_limit);

-- name: UpdateAlbumName :execrows
UPDATE albums
SET name_ct = sqlc.arg(name_ct), name_alg = sqlc.arg(name_alg), updated_at = now(), seq = seq + 1
WHERE id = sqlc.arg(id) AND state = 'active';

-- name: TrashAlbum :execrows
UPDATE albums
SET state = 'trashed',
    trashed_at = now(),
    purge_after = now() + make_interval(days => sqlc.arg(retention_days)::int),
    updated_at = now(),
    seq = seq + 1
WHERE id = sqlc.arg(id) AND state = 'active';

-- name: RestoreAlbum :execrows
UPDATE albums
SET state = 'active', trashed_at = NULL, purge_after = NULL, updated_at = now(), seq = seq + 1
WHERE id = sqlc.arg(id) AND state = 'trashed';

-- name: DeleteAlbumRow :execrows
DELETE FROM albums WHERE id = $1;

-- name: ListDuePurgeAlbums :many
SELECT * FROM albums
WHERE state = 'trashed' AND purge_after <= now()
ORDER BY purge_after
LIMIT sqlc.arg(row_limit);

-- 删册即作废该册所有分享链接（§8.12）：恢复相册不恢复链接，撤销是单向的。
-- name: RevokeAlbumShareLinks :execrows
UPDATE share_links SET state = 'revoked', revoked_at = now()
WHERE album_id = $1 AND state = 'active';

-- 条目增删后在同一事务里重算引用数（相册不计配额，§8.10）。
-- name: SyncAlbumItemCount :execrows
UPDATE albums
SET item_count = (
      SELECT count(*) FROM album_items i WHERE i.album_id = sqlc.arg(id) AND i.state = 'active'
    ),
    updated_at = now(),
    seq = seq + 1
WHERE id = sqlc.arg(id);

-- name: CountActiveAlbumItems :one
SELECT count(*)::bigint AS count FROM album_items WHERE album_id = $1 AND state = 'active';

-- name: RemoveAlbumItem :execrows
UPDATE album_items
SET state = 'removed', removed_at = now(), removed_by = sqlc.arg(removed_by),
    removed_reason = sqlc.arg(removed_reason), seq = sqlc.arg(seq)
WHERE album_id = sqlc.arg(album_id) AND asset_id = ANY(sqlc.arg(asset_ids)::char(16)[]) AND state = 'active';

-- name: ListLinkedAssetIDs :many
-- 加入相册前的一次性归属校验：只返回"本库 + active + 未入册"的素材。
SELECT a.id FROM assets a
WHERE a.library_id = sqlc.arg(library_id)
  AND a.state = 'active'
  AND a.id = ANY(sqlc.arg(ids)::char(16)[]);

-- name: ListAlbumItemsWithAssets :many
-- 相册内时间线（宫格同样用它）：排序键与云图库一致，素材被删后行由 worker 清掉。
SELECT
  i.asset_id,
  i.added_at,
  i.key_epoch,
  i.story_id,
  i.wrapped_fk,
  a.media_type,
  a.source,
  a.source_device_id,
  a.taken_at,
  a.width,
  a.height,
  a.duration_ms,
  a.verify_state,
  a.ciphertext_size,
  encode(a.dedupe_tag, 'hex') AS dedupe_tag,
  a.hash_alg,
  COALESCE(a.taken_at, a.created_at) AS sort_at,
  (
    ((COALESCE(a.taken_at, a.created_at) AT TIME ZONE 'UTC')
      + make_interval(mins => COALESCE(a.taken_tz_offset, 0)))::date
  ) AS taken_day,
  count(*) OVER (
    PARTITION BY (
      ((COALESCE(a.taken_at, a.created_at) AT TIME ZONE 'UTC')
        + make_interval(mins => COALESCE(a.taken_tz_offset, 0)))::date
    )
  )::bigint AS day_count,
  ARRAY(SELECT DISTINCT r.role FROM asset_resources r WHERE r.asset_id = i.asset_id)::text[] AS resource_roles,
  ARRAY(SELECT DISTINCT af.variant FROM asset_files af WHERE af.asset_id = i.asset_id)::text[] AS variants
FROM album_items i
JOIN assets a ON a.id = i.asset_id AND a.state = 'active'
WHERE i.album_id = sqlc.arg(album_id)
  AND i.state = 'active'
  AND (
    sqlc.narg(before_at)::timestamptz IS NULL
    OR (COALESCE(a.taken_at, a.created_at), a.id) < (sqlc.narg(before_at)::timestamptz, sqlc.narg(before_id)::char(16))
  )
ORDER BY sort_at DESC, i.asset_id DESC
LIMIT sqlc.arg(row_limit);

-- name: ListAlbumKeyEnvelopesForUserByAlbums :many
-- 列表页一次取回多册的信封（避免每册一次往返）；调用方取每册最大 epoch。
SELECT * FROM album_key_envelopes
WHERE user_id = sqlc.arg(user_id) AND album_id = ANY(sqlc.arg(album_ids)::char(16)[])
ORDER BY album_id, epoch;
