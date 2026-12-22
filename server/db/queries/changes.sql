-- 单一变更日志（P0-8）：所有写路径在同一事务内插入；客户端只按这一张表推游标。

-- name: InsertChange :one
INSERT INTO changes (scope, scope_id, entity, entity_id, op, payload)
VALUES ($1, $2, $3, $4, $5, $6)
RETURNING seq, created_at;

-- name: ListChangesSince :many
-- 只返回已提交水位（commit_xid < pg_snapshot_xmin）内的行：避免"未提交的小 seq 先被读到"。
SELECT seq, scope, scope_id, entity, entity_id, op, payload, created_at
FROM changes
WHERE scope = sqlc.arg(scope)
  AND scope_id = sqlc.arg(scope_id)
  AND seq > sqlc.arg(since_seq)
  AND commit_xid < pg_snapshot_xmin(pg_current_snapshot())
ORDER BY seq
LIMIT sqlc.arg(row_limit);

-- name: LatestChangeSeq :one
SELECT COALESCE(max(seq), 0)::bigint AS seq FROM changes WHERE scope = $1 AND scope_id = $2;
