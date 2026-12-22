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
