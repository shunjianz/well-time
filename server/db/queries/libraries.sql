-- 云图库：每用户唯一（§8.14）。

-- name: CreateLibrary :one
INSERT INTO libraries (id, user_id, lk_wrapped, alg, key_version, seq)
VALUES ($1, $2, $3, $4, $5, $6)
RETURNING *;

-- name: GetLibrary :one
SELECT * FROM libraries WHERE id = $1;

-- name: GetLibraryByUser :one
SELECT * FROM libraries WHERE user_id = $1;

-- name: AddLibraryUsage :one
UPDATE libraries
SET used_bytes = used_bytes + sqlc.arg(delta_bytes)::bigint,
    asset_count = asset_count + sqlc.arg(delta_assets)::int
WHERE id = sqlc.arg(id)
RETURNING used_bytes, asset_count;

-- name: BumpLibrarySeq :one
-- 库内单调游标：素材行 seq 与同步事件共用，读侧按 seq 增量拉取。
UPDATE libraries SET seq = seq + 1 WHERE id = $1 RETURNING seq;

-- name: GetLibraryForUpdate :one
SELECT * FROM libraries WHERE id = $1 FOR UPDATE;
