-- Outbox 任务（§7.2 jobs）：verify_asset 校验、purge_asset 彻底删除。

-- name: EnqueueJob :one
INSERT INTO jobs (kind, payload, run_after)
VALUES ($1, $2, $3)
RETURNING *;

-- name: PickJobs :many
-- 取待跑任务：到点的 pending，或锁定已过期的 running。
SELECT * FROM jobs
WHERE state = 'pending' AND run_after <= now()
   OR (state = 'running' AND locked_until < now())
ORDER BY id
LIMIT $1
FOR UPDATE SKIP LOCKED;

-- name: LockJob :execrows
UPDATE jobs
SET state = 'running', attempts = attempts + 1, locked_by = $2, locked_until = now() + interval '5 minutes'
WHERE id = $1;

-- name: FinishJob :execrows
UPDATE jobs SET state = 'done', locked_by = NULL, locked_until = NULL WHERE id = $1;

-- name: RetryJob :execrows
-- 失败重试：3 次以内回到 pending（按指数退避），超过则 failed 并留给告警。
UPDATE jobs
SET state = CASE WHEN attempts >= $2 THEN 'failed' ELSE 'pending' END,
    run_after = now() + make_interval(secs => $3),
    locked_by = NULL,
    locked_until = NULL
WHERE id = $1;

-- name: GetJob :one
SELECT * FROM jobs WHERE id = $1;
