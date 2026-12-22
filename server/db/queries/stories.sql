-- 故事：相册的下级对象，必须属于一个相册；唯一必填字段 story_date（§7.2、§8.0.2）。

-- name: CreateStory :one
INSERT INTO stories (id, album_id, story_date, title_ct, key_epoch, note_ct, created_by, seq)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
RETURNING *;

-- name: GetStory :one
SELECT * FROM stories WHERE id = $1 AND state = 'active';

-- name: ListStoriesByAlbum :many
SELECT * FROM stories
WHERE album_id = $1 AND state = 'active'
ORDER BY story_date DESC, id DESC
LIMIT $2;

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
