-- 素材与原始资源/派生变体（§7.2、P0-6）。
-- Phase 0 只提供契约级读写；上传主链（presign/commit/校验）在 Phase 0-4 落地。

-- name: CreateAsset :one
INSERT INTO assets (
    id, library_id, uploader_user_id, media_type, source, source_device_id,
    taken_at, width, height, duration_ms, dedupe_tag, hash_alg, taken_tz_offset,
    ciphertext_size, verify_state, is_favorite, seq
) VALUES (
    $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17
) RETURNING *;

-- name: GetAsset :one
SELECT * FROM assets WHERE id = $1;

-- name: GetAssetInLibrary :one
SELECT * FROM assets WHERE id = $1 AND library_id = $2;

-- name: GetAssetByDedupeTag :one
SELECT * FROM assets WHERE library_id = $1 AND dedupe_tag = $2;

-- name: ListLibraryAssets :many
SELECT * FROM assets
WHERE library_id = $1 AND state = 'active'
ORDER BY COALESCE(taken_at, created_at) DESC, id DESC
LIMIT $2;

-- name: CountActiveAssets :one
SELECT count(*)::bigint AS count FROM assets WHERE library_id = $1 AND state = 'active';

-- name: MarkAssetVerified :exec
UPDATE assets
SET verify_state = 'verified', verified_at = now(), updated_at = now()
WHERE id = $1 AND library_id = $2;

-- name: SetAssetFavorite :execrows
UPDATE assets
SET is_favorite = sqlc.arg(is_favorite), updated_at = now()
WHERE id = sqlc.arg(id) AND library_id = sqlc.arg(library_id);

-- 原始资源：Live Photo / RAW+JPEG / 编辑版各自一行，storage_key 由服务端生成（R33）。
-- name: UpsertAssetResource :exec
INSERT INTO asset_resources (
    asset_id, role, storage_key, content_type, plaintext_size, ciphertext_size,
    ciphertext_sha256, header, chunk_size, is_required
) VALUES (
    $1, $2, $3, $4, $5, $6, $7, $8, $9, $10
) ON CONFLICT (asset_id, role) DO UPDATE SET
    storage_key = EXCLUDED.storage_key,
    content_type = EXCLUDED.content_type,
    plaintext_size = EXCLUDED.plaintext_size,
    ciphertext_size = EXCLUDED.ciphertext_size,
    ciphertext_sha256 = EXCLUDED.ciphertext_sha256,
    header = EXCLUDED.header,
    chunk_size = EXCLUDED.chunk_size,
    is_required = EXCLUDED.is_required;

-- name: ListAssetResources :many
SELECT * FROM asset_resources WHERE asset_id = $1 ORDER BY role;

-- 派生变体：thumb / preview / video_poster，各自独立密钥与随机 header（R35）。
-- name: UpsertAssetFile :exec
INSERT INTO asset_files (
    asset_id, resource_role, variant, storage_key, ciphertext_size,
    ciphertext_sha256, header, chunk_size, alg
) VALUES (
    $1, $2, $3, $4, $5, $6, $7, $8, $9
) ON CONFLICT (asset_id, resource_role, variant) DO UPDATE SET
    storage_key = EXCLUDED.storage_key,
    ciphertext_size = EXCLUDED.ciphertext_size,
    ciphertext_sha256 = EXCLUDED.ciphertext_sha256,
    header = EXCLUDED.header,
    chunk_size = EXCLUDED.chunk_size,
    alg = EXCLUDED.alg;

-- name: ListAssetFiles :many
SELECT * FROM asset_files WHERE asset_id = $1 ORDER BY resource_role, variant;

-- name: SetAssetVerifyState :execrows
UPDATE assets
SET verify_state = $2,
    verified_at = CASE WHEN $2 = 'verified' THEN now() ELSE NULL END,
    updated_at = now()
WHERE id = $1 AND library_id = $3;
