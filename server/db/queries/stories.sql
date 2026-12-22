-- 故事：相册的下级对象，必须属于一个相册；唯一必填字段 story_date（§7.2、§8.0.2）。
--
-- 读口径与条目一致：只写 key_epoch，读取时按"我持有的信封"过滤（`key_epoch >= joined_epoch`），
-- 因此 `from_join` 成员看不到加入前的故事，轮换后旧故事也不需要重封标题。

-- name: CreateStory :one
INSERT INTO stories (id, album_id, story_date, title_ct, key_epoch, note_ct, created_by, seq)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
RETURNING *;

-- name: GetStory :one
SELECT * FROM stories WHERE id = $1 AND state = 'active';

-- name: GetStoryForMember :one
-- 单册详情：必须是我能看见的故事（在册 + 该故事的 epoch 我有信封）。
SELECT s.*, m.joined_epoch AS member_joined_epoch, m.role AS member_role
FROM stories s
JOIN albums a ON a.id = s.album_id AND a.state = 'active'
JOIN album_members m ON m.album_id = s.album_id AND m.user_id = sqlc.arg(user_id) AND m.state = 'active'
WHERE s.id = sqlc.arg(id)
  AND s.album_id = sqlc.arg(album_id)
  AND s.state = 'active'
  AND s.key_epoch >= m.joined_epoch;

-- name: ListStoriesForAlbum :many
-- 故事时间线：按 story_date DESC 翻页（跨年由客户端按日期归组），游标是 (story_date, id)。
SELECT
  s.*,
  (SELECT count(*) FROM album_items i
     WHERE i.album_id = s.album_id AND i.story_id = s.id AND i.state = 'active')::bigint AS item_count,
  COALESCE((SELECT i.asset_id FROM album_items i
     WHERE i.album_id = s.album_id AND i.story_id = s.id AND i.state = 'active'
     ORDER BY i.added_at DESC, i.asset_id DESC LIMIT 1), '')::text AS cover_asset_id
FROM stories s
JOIN album_members m ON m.album_id = s.album_id AND m.user_id = sqlc.arg(user_id) AND m.state = 'active'
WHERE s.album_id = sqlc.arg(album_id)
  AND s.state = 'active'
  AND s.key_epoch >= m.joined_epoch
  AND (
    sqlc.narg(before_date)::date IS NULL
    OR (s.story_date, s.id) < (sqlc.narg(before_date)::date, sqlc.narg(before_id)::char(16))
  )
ORDER BY s.story_date DESC, s.id DESC
LIMIT sqlc.arg(row_limit);

-- name: CountStoriesForAlbum :one
SELECT count(*)::bigint AS count
FROM stories s
JOIN album_members m ON m.album_id = s.album_id AND m.user_id = sqlc.arg(user_id) AND m.state = 'active'
WHERE s.album_id = sqlc.arg(album_id)
  AND s.state = 'active'
  AND s.key_epoch >= m.joined_epoch;

-- name: UpdateStoryText :execrows
-- 只允许改 title_ct / note_ct / story_date（§7.3 #56）；key_epoch 随 rekey 由服务端重封后更新。
UPDATE stories
SET title_ct = sqlc.arg(title_ct),
    note_ct = sqlc.arg(note_ct),
    story_date = sqlc.arg(story_date),
    key_epoch = sqlc.arg(key_epoch),
    updated_at = now(),
    seq = sqlc.arg(seq)
WHERE id = sqlc.arg(id) AND state = 'active';

-- name: SoftDeleteStory :execrows
UPDATE stories SET state = 'removed', updated_at = now(), seq = $2 WHERE id = $1 AND state = 'active';

-- name: DetachStoryItems :execrows
-- 删故事只解散分组：条目回到散片区（story_id 置空），照片、对象与配额一概不动。
UPDATE album_items
SET story_id = NULL, seq = seq + 1
WHERE album_id = sqlc.arg(album_id) AND story_id = sqlc.arg(story_id) AND state = 'active';

-- name: SetAlbumItemStory :execrows
-- 条目归入 / 移出故事（story_id 为空即移出）。`only_added_by` 给非 owner 用：
-- upload 成员只能动自己加的条目。
UPDATE album_items
SET story_id = sqlc.narg(story_id)::char(16), seq = seq + 1
WHERE album_id = sqlc.arg(album_id)
  AND state = 'active'
  AND asset_id = ANY(sqlc.arg(asset_ids)::char(16)[])
  AND (sqlc.narg(only_added_by)::char(16) IS NULL OR added_by = sqlc.narg(only_added_by)::char(16));

-- name: ListAssignableAlbumItems :many
-- 归入前的一次性校验：只返回"本册 active 且我有权移动"的条目。
SELECT asset_id FROM album_items
WHERE album_id = sqlc.arg(album_id)
  AND state = 'active'
  AND asset_id = ANY(sqlc.arg(asset_ids)::char(16)[])
  AND (sqlc.narg(only_added_by)::char(16) IS NULL OR added_by = sqlc.narg(only_added_by)::char(16));
