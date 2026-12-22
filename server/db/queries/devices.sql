-- 设备与刷新令牌（§6.5.3）：设备只承担"凭证绑定与吊销"，不持有任何密钥信封。

-- name: CreateDevice :one
INSERT INTO devices (id, user_id, name, platform, refresh_token_hash, last_seen_at)
VALUES ($1, $2, $3, $4, $5, now())
RETURNING *;

-- name: GetDevice :one
SELECT * FROM devices WHERE id = $1;

-- name: GetDeviceForUser :one
SELECT * FROM devices WHERE id = $1 AND user_id = $2;

-- name: ListDevicesByUser :many
SELECT * FROM devices WHERE user_id = $1 ORDER BY last_seen_at DESC NULLS LAST, id;

-- name: ListActiveDevicesByUser :many
SELECT * FROM devices WHERE user_id = $1 AND revoked_at IS NULL ORDER BY last_seen_at DESC NULLS LAST, id;

-- name: UpdateDeviceRefreshHash :execrows
UPDATE devices SET refresh_token_hash = $2, last_seen_at = now()
WHERE id = $1 AND revoked_at IS NULL;

-- name: GetDeviceByRefreshHash :one
SELECT * FROM devices WHERE refresh_token_hash = $1;

-- name: TouchDevice :exec
UPDATE devices SET last_seen_at = now() WHERE id = $1;

-- 吊销时保留 refresh_token_hash：刷新请求才能被识别成"设备已吊销"（DEVICE_REVOKED），
-- 而不是笼统的 AUTH_INVALID。哈希本身不可反推出令牌。
-- name: RevokeDevice :execrows
UPDATE devices SET revoked_at = now()
WHERE id = $1 AND user_id = $2 AND revoked_at IS NULL;

-- name: RevokeAllDevices :execrows
UPDATE devices SET revoked_at = now()
WHERE user_id = $1 AND revoked_at IS NULL;

-- name: CountActiveDevices :one
SELECT count(*)::bigint AS count FROM devices WHERE user_id = $1 AND revoked_at IS NULL;
