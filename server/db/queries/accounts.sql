-- 账号：Phase 0 只落契约所需的最小读写（登录/注册细节在 Phase 0-3）。

-- name: CreateUser :one
INSERT INTO users (
    id, mk_salt, argon2_params, mk_envelope_recovery, mk_envelope_pass, uk_pub, uk_priv_wrapped, quota_bytes, quota_plan
) VALUES (
    $1, $2, $3, $4, $5, $6, $7, $8, $9
) RETURNING *;

-- name: GetUser :one
SELECT * FROM users WHERE id = $1;
