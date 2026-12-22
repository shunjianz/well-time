-- 相册访问口令与一次性 grantToken（§7.3 #18/#31/#33、§8.16.2 P1-15）。

-- name: UpsertAlbumPassword :exec
-- 设置 / 修改口令：只换信封与校验哈希，口令本身从不落库。
INSERT INTO album_passwords (
    album_id, kdf_alg, kdf_salt, kdf_mem, kdf_ops, kdf_par, verifier_hash, created_by
) VALUES (
    sqlc.arg(album_id), sqlc.arg(kdf_alg), sqlc.arg(kdf_salt), sqlc.arg(kdf_mem),
    sqlc.arg(kdf_ops), sqlc.arg(kdf_par), sqlc.arg(verifier_hash), sqlc.arg(created_by)
)
ON CONFLICT (album_id) DO UPDATE SET
    kdf_alg = EXCLUDED.kdf_alg,
    kdf_salt = EXCLUDED.kdf_salt,
    kdf_mem = EXCLUDED.kdf_mem,
    kdf_ops = EXCLUDED.kdf_ops,
    kdf_par = EXCLUDED.kdf_par,
    verifier_hash = EXCLUDED.verifier_hash,
    created_by = EXCLUDED.created_by,
    updated_at = now();

-- name: GetAlbumPassword :one
SELECT * FROM album_passwords WHERE album_id = $1;

-- name: DeleteAlbumPassword :execrows
DELETE FROM album_passwords WHERE album_id = $1;

-- name: SetAlbumAccessMode :execrows
UPDATE albums SET access_mode = sqlc.arg(access_mode), updated_at = now(), seq = seq + 1
WHERE id = sqlc.arg(id) AND state <> 'purged';

-- name: UpsertAlbumPasswordEnvelope :exec
INSERT INTO album_password_envelopes (album_id, epoch, wrapped_ak, alg, created_by)
VALUES (sqlc.arg(album_id), sqlc.arg(epoch), sqlc.arg(wrapped_ak), sqlc.arg(alg), sqlc.arg(created_by))
ON CONFLICT (album_id, epoch) DO UPDATE SET
    wrapped_ak = EXCLUDED.wrapped_ak,
    alg = EXCLUDED.alg,
    created_by = EXCLUDED.created_by,
    created_at = now();

-- name: ListAlbumPasswordEnvelopes :many
SELECT * FROM album_password_envelopes WHERE album_id = $1 ORDER BY epoch DESC;

-- name: DeleteAlbumPasswordEnvelopes :execrows
DELETE FROM album_password_envelopes WHERE album_id = $1;

-- name: InsertAlbumGrant :exec
INSERT INTO album_grants (token_hash, album_id, user_id, expires_at)
VALUES (sqlc.arg(token_hash), sqlc.arg(album_id), sqlc.arg(user_id), sqlc.arg(expires_at));

-- name: GetAlbumGrant :one
-- 取令牌时只认"未撤销"，过期与否由调用方比较，便于给出准确文案。
SELECT * FROM album_grants WHERE token_hash = $1 AND revoked_at IS NULL;

-- name: RevokeAlbumGrantsForUser :execrows
-- 每次解锁成功都先撤掉同一成员手上的旧令牌：一个成员同时只有一个有效口令会话。
UPDATE album_grants SET revoked_at = now()
WHERE album_id = sqlc.arg(album_id) AND user_id = sqlc.arg(user_id) AND revoked_at IS NULL;

-- name: RevokeAllAlbumGrants :execrows
UPDATE album_grants SET revoked_at = now() WHERE album_id = $1 AND revoked_at IS NULL;
