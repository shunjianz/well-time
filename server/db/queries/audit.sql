-- 审计（append-only，不含内容与密钥，§7.2）。
-- name: InsertAuditLog :exec
INSERT INTO audit_log (actor_hash, action, target_uid_hash, ip, detail)
VALUES (sqlc.arg(actor_hash), sqlc.arg(action), sqlc.narg(target_uid_hash), sqlc.narg(ip), sqlc.arg(detail));
