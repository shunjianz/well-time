-- 身份绑定与短信验证码（§6.5、§6.5.5）
-- 铁律：库里只出现 phone_hash（HMAC）与 phone_enc（KMS AEAD 密文），绝无明文号码（R27）；
--       验证码只存 HMAC(pepper, code)。

-- name: GetIdentityByPhone :one
SELECT * FROM account_identities WHERE phone_hash = $1;

-- name: GetIdentityByWechat :one
SELECT * FROM account_identities WHERE app_id = $1 AND open_id = $2;

-- name: ListIdentitiesByUser :many
SELECT * FROM account_identities WHERE user_id = $1 ORDER BY kind;

-- name: CreatePhoneIdentity :exec
INSERT INTO account_identities (user_id, kind, phone_hash, phone_enc)
VALUES ($1, 'phone', $2, $3);

-- name: CreateWechatIdentity :exec
INSERT INTO account_identities (user_id, kind, app_id, open_id, union_id)
VALUES ($1, 'wechat', $2, $3, $4);

-- name: TouchIdentity :exec
UPDATE account_identities SET last_used_at = now()
WHERE user_id = $1 AND kind = $2;

-- name: CreateSMSCode :one
INSERT INTO sms_codes (phone_hash, code_hash, purpose, ip_hash, expires_at)
VALUES ($1, $2, $3, $4, $5)
RETURNING id;

-- name: LatestSMSCode :one
-- 取最近一条仍在有效期内、未消费的验证码；调用方负责校验尝试次数。
SELECT * FROM sms_codes
WHERE phone_hash = $1 AND purpose = $2 AND consumed_at IS NULL AND expires_at > now()
ORDER BY created_at DESC
LIMIT 1;

-- name: IncrementSMSCodeAttempts :exec
UPDATE sms_codes SET attempts = attempts + 1 WHERE id = $1;

-- name: ConsumeSMSCode :execrows
UPDATE sms_codes SET consumed_at = now() WHERE id = $1 AND consumed_at IS NULL;

-- name: CountSMSCodesSince :one
-- 限流用：某号码 / 某 IP 在时间窗内已发送的条数（§6.5.5）。
SELECT count(*)::bigint AS count FROM sms_codes
WHERE created_at >= sqlc.arg(since)
  AND (sqlc.narg(phone_hash)::bytea IS NULL OR phone_hash = sqlc.narg(phone_hash)::bytea)
  AND (sqlc.narg(ip_hash)::bytea IS NULL OR ip_hash = sqlc.narg(ip_hash)::bytea);

-- name: LastSMSCodeCreatedAt :one
SELECT COALESCE(max(created_at), to_timestamp(0))::timestamptz AS at
FROM sms_codes WHERE phone_hash = $1;

-- name: DeleteExpiredSMSCodes :execrows
DELETE FROM sms_codes WHERE expires_at < now() - interval '30 days';
