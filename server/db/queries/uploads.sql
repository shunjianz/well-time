-- 上传主链（§5.1 ④⑤⑥、§5.2 断点续传）。
-- storage_key 只由服务端写入，任何查询都不接受客户端传入的 key（R33）。

-- name: CreateUploadSession :one
INSERT INTO upload_sessions (
    id, user_id, asset_id, resource_role, variant, storage_key,
    s3_upload_id, mode, chunk_size, expected_size, expected_sha256,
    state, expires_at
) VALUES (
    $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13
) RETURNING *;

-- name: GetUploadSession :one
SELECT * FROM upload_sessions WHERE id = $1;

-- name: GetUploadSessionForUser :one
SELECT * FROM upload_sessions WHERE id = $1 AND user_id = $2;

-- 断点续传：同一素材同一资源同一变体只允许一个未完成会话
-- name: GetOpenUploadSession :one
SELECT * FROM upload_sessions
WHERE user_id = $1 AND asset_id = $2 AND resource_role = $3 AND variant = $4 AND state = 'open'
ORDER BY created_at DESC
LIMIT 1;

-- name: CompleteUploadSession :execrows
UPDATE upload_sessions SET state = 'completed'
WHERE id = $1 AND user_id = $2 AND state = 'open';

-- name: AbortUploadSession :execrows
UPDATE upload_sessions SET state = 'aborted'
WHERE id = $1 AND user_id = $2 AND state IN ('open', 'completed');

-- 三方校验的第一方：这个 key 是不是"本用户、本素材、已完成"的上传会话产出的
-- name: GetCompletedSessionByStorageKey :one
SELECT * FROM upload_sessions
WHERE storage_key = $1 AND user_id = $2 AND asset_id = $3 AND state = 'completed';

-- name: ListCompletedSessionsByAsset :many
SELECT * FROM upload_sessions
WHERE user_id = $1 AND asset_id = $2 AND state = 'completed'
ORDER BY resource_role, variant;

-- name: UpsertStorageObject :exec
INSERT INTO storage_objects (storage_key, library_id, ciphertext_size)
VALUES ($1, $2, $3)
ON CONFLICT (storage_key) DO UPDATE SET ciphertext_size = EXCLUDED.ciphertext_size;

-- name: GetStorageObject :one
SELECT * FROM storage_objects WHERE storage_key = $1;

-- name: ListStorageObjectsForAsset :many
-- 物理对象 key 由 (uid, assetId, role, variant) 决定，按会话反查即可，不依赖字符串拼接。
SELECT o.* FROM storage_objects o
JOIN upload_sessions s ON s.storage_key = o.storage_key
WHERE s.asset_id = $1;
