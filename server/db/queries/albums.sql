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
-- 成员列表：带 `uk_pub`（成员的公开身份密钥，代补信封时用它做 ECIES 包裹）。
-- 排序：owner 在最前，已加入的按加入时间，待接受的按邀请时间；已移出/已退出的不出现。
SELECT m.*, u.uk_pub
FROM album_members m
JOIN users u ON u.id = m.user_id
WHERE m.album_id = $1 AND m.state IN ('active', 'invited')
ORDER BY (m.role = 'owner') DESC, (m.state = 'invited'), m.joined_at NULLS LAST, m.invited_at, m.user_id;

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
    -- 重复加入不把已归好的故事冲掉：只有显式给了 story_id 才改归属（§8.0.2）。
    story_id = COALESCE(EXCLUDED.story_id, album_items.story_id),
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
-- 只有活跃成员能看到相册本体；`visible_item_count` 按本人 joined_epoch 过滤
-- （from_join 成员看不到加入之前加入的条目，§8.4.2）。
SELECT a.*, m.role AS member_role, m.joined_epoch AS member_joined_epoch,
  (SELECT count(*) FROM album_items i
    WHERE i.album_id = a.id AND i.state = 'active' AND i.key_epoch >= m.joined_epoch)::bigint AS visible_item_count
FROM albums a
JOIN album_members m ON m.album_id = a.id AND m.user_id = sqlc.arg(user_id) AND m.state = 'active'
WHERE a.id = sqlc.arg(id) AND a.state <> 'purged';

-- name: ListAlbumsForUser :many
-- 「我创建的 / 我加入的 / 待接受的邀请」三栏：按角色与状态切分，回收站与已删除的不出现。
-- item_count 直接取列（写入时在同一事务里重算），避免列表页每行一次子查询；
-- 可见条目数按本人 joined_epoch 过滤（from_join 成员只数他看得到的）。
SELECT a.*, m.role AS member_role,
  (SELECT count(*) FROM album_items i
    WHERE i.album_id = a.id AND i.state = 'active' AND i.key_epoch >= m.joined_epoch)::bigint AS active_item_count
FROM albums a
JOIN album_members m ON m.album_id = a.id
WHERE m.user_id = sqlc.arg(user_id)
  AND a.state = 'active'
  AND (
    (sqlc.arg(scope)::text = 'created' AND m.state = 'active' AND m.role = 'owner')
    OR (sqlc.arg(scope)::text = 'joined' AND m.state = 'active' AND m.role <> 'owner')
    OR (sqlc.arg(scope)::text = 'invited' AND m.state = 'invited')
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
JOIN album_members m ON m.album_id = i.album_id AND m.user_id = sqlc.arg(user_id) AND m.state = 'active'
WHERE i.album_id = sqlc.arg(album_id)
  AND i.state = 'active'
  AND i.key_epoch >= m.joined_epoch
  AND (
    sqlc.arg(scope)::text = 'all'
    OR (sqlc.arg(scope)::text = 'loose' AND i.story_id IS NULL)
    OR (sqlc.arg(scope)::text = 'story' AND i.story_id = sqlc.narg(story_id)::char(16))
  )
  AND (
    sqlc.narg(before_at)::timestamptz IS NULL
    OR (COALESCE(a.taken_at, a.created_at), a.id) < (sqlc.narg(before_at)::timestamptz, sqlc.narg(before_id)::char(16))
  )
ORDER BY sort_at DESC, i.asset_id DESC
LIMIT sqlc.arg(row_limit);

-- name: CountAlbumItemsScoped :one
-- 时间线上的总张数：散片区与故事详情各有自己的口径（都受 from_join 过滤）。
SELECT count(*)::bigint AS count
FROM album_items i
JOIN album_members m ON m.album_id = i.album_id AND m.user_id = sqlc.arg(user_id) AND m.state = 'active'
WHERE i.album_id = sqlc.arg(album_id)
  AND i.state = 'active'
  AND i.key_epoch >= m.joined_epoch
  AND (
    sqlc.arg(scope)::text = 'all'
    OR (sqlc.arg(scope)::text = 'loose' AND i.story_id IS NULL)
    OR (sqlc.arg(scope)::text = 'story' AND i.story_id = sqlc.narg(story_id)::char(16))
  );

-- name: ListAlbumAssetIDsForMedia :many
-- 签名 URL 的第二种归属：素材不在我库里，但在我能解锁的这个相册里（成员看别人的照片）。
SELECT i.asset_id FROM album_items i
JOIN album_members m ON m.album_id = i.album_id AND m.user_id = sqlc.arg(user_id) AND m.state = 'active'
WHERE i.album_id = sqlc.arg(album_id)
  AND i.state = 'active'
  AND i.key_epoch >= m.joined_epoch
  AND i.asset_id = ANY(sqlc.arg(ids)::char(16)[]);

-- name: ListAlbumKeyEnvelopesForUserByAlbums :many
-- 列表页一次取回多册的信封（避免每册一次往返）；调用方取每册最大 epoch。
SELECT * FROM album_key_envelopes
WHERE user_id = sqlc.arg(user_id) AND album_id = ANY(sqlc.arg(album_ids)::char(16)[])
ORDER BY album_id, epoch;

-- ---------------------------------------------------------------- 成员邀请与轮换（Phase 1-2，§8.4.2 / §8.4.3）

-- name: CountAlbumMembers :one
-- 成员上限校验：待接受的邀请也占名额（否则可以无限堆积邀请）。
SELECT count(*)::bigint AS count FROM album_members
WHERE album_id = $1 AND state IN ('active', 'invited');

-- name: InviteAlbumMember :exec
-- 邀请 / 重新邀请：只写成员行，**不写任何密钥材料**（信封由成员接受后由在线成员代补）。
-- 已存在的行（被移出过的旧成员、重复邀请）走 UPDATE：重置为 invited 并清掉 joined_at。
INSERT INTO album_members (album_id, user_id, role, state, joined_epoch, invited_by, invited_at, seq)
VALUES (sqlc.arg(album_id), sqlc.arg(user_id), sqlc.arg(role), 'invited',
        sqlc.arg(joined_epoch), sqlc.arg(invited_by), now(), 1)
ON CONFLICT (album_id, user_id) DO UPDATE SET
    role = EXCLUDED.role,
    state = 'invited',
    joined_epoch = EXCLUDED.joined_epoch,
    invited_by = EXCLUDED.invited_by,
    invited_at = now(),
    joined_at = NULL,
    left_at = NULL,
    seq = album_members.seq + 1
WHERE album_members.role <> 'owner';

-- name: AcceptAlbumMember :execrows
-- 接受邀请：置 active 并写入真实的 joined_epoch（full=1 / from_join=当前 epoch+1）。
UPDATE album_members
SET state = 'active', joined_epoch = sqlc.arg(joined_epoch), joined_at = now(), seq = seq + 1
WHERE album_id = sqlc.arg(album_id) AND user_id = sqlc.arg(user_id) AND state = 'invited';

-- name: UpdateAlbumMemberRole :execrows
-- 改权限：只在 view ↔ upload 之间切换，**不换密钥**（两者都持 AK，§8.3）。
UPDATE album_members
SET role = sqlc.arg(role), seq = seq + 1
WHERE album_id = sqlc.arg(album_id) AND user_id = sqlc.arg(user_id)
  AND state = 'active' AND role <> 'owner';

-- name: RemoveAlbumMembers :execrows
-- 移出成员：**只能由 rekey 调用**（同一个原子请求里完成移出 + 换锁，§8.4.3）。
-- 待接受的邀请也走这里（它们从没有过信封，不推进 epoch）。
UPDATE album_members
SET state = 'removed', left_at = now(), seq = seq + 1
WHERE album_id = sqlc.arg(album_id)
  AND user_id = ANY(sqlc.arg(user_ids)::char(16)[])
  AND state IN ('active', 'invited')
  AND role <> 'owner';

-- name: SyncAlbumMemberCount :execrows
-- 成员数只统计"已加入"的；待接受的数量由成员列表给出。
UPDATE albums
SET member_count = (
      SELECT count(*) FROM album_members m
      WHERE m.album_id = sqlc.arg(id) AND m.state = 'active'
    ),
    updated_at = now(),
    seq = seq + 1
WHERE id = sqlc.arg(id);

-- name: AdvanceAlbumEpoch :one
-- 换锁的唯一写入口：必须命中期望 epoch，否则 0 行（调用方转 ALBUM_EPOCH_CONFLICT）。
UPDATE albums
SET key_epoch = key_epoch + 1,
    name_ct = sqlc.arg(name_ct),
    name_alg = sqlc.arg(name_alg),
    updated_at = now(),
    seq = seq + 1
WHERE id = sqlc.arg(id) AND key_epoch = sqlc.arg(expected_epoch) AND state = 'active'
RETURNING key_epoch;

-- name: ListMemberKeyGaps :many
-- 待补信封：把"成员需要的 epoch"与"已有信封"做差集（不落表，避免状态漂移）。
-- 每个 active 成员需要的区间是 [joined_epoch, max(joined_epoch, key_epoch)]：
-- from_join 成员接受后 joined_epoch = key_epoch+1，因此这里会生成一条"等下一代钥匙"的待办。
SELECT m.user_id,
  g.epoch::int AS epoch,
  a.key_epoch AS album_key_epoch
FROM album_members m
JOIN albums a ON a.id = m.album_id
CROSS JOIN LATERAL generate_series(m.joined_epoch, GREATEST(m.joined_epoch, a.key_epoch)) AS g(epoch)
WHERE m.album_id = sqlc.arg(album_id)
  AND m.state = 'active'
  AND NOT EXISTS (
    SELECT 1 FROM album_key_envelopes e
    WHERE e.album_id = m.album_id AND e.user_id = m.user_id AND e.epoch = g.epoch
  )
ORDER BY g.epoch, m.user_id;

-- name: CountAlbumKeyEnvelopesAtEpoch :one
-- 轮换后自检用：某个 epoch 上一共有几条信封。
SELECT count(*)::bigint AS count FROM album_key_envelopes
WHERE album_id = $1 AND epoch = $2;
