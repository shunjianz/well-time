-- 分享链接：快照一次写入、永不跟随相册变化（R30）；服务端只中转密文（§8.12）。

-- name: CreateShareLink :one
INSERT INTO share_links (
    id, album_id, created_by, ck_wrapped_by_pwd, pwd_salt, pwd_kdf,
    snapshot_item_count, snapshot_bytes, expires_at, seq
) VALUES (
    $1, $2, $3, $4, $5, $6, $7, $8, $9, $10
) RETURNING *;

-- name: GetShareLink :one
SELECT * FROM share_links WHERE id = $1;

-- name: InsertShareLinkItem :exec
INSERT INTO share_link_items (link_id, asset_id, variant, wrapped_fk, alg)
VALUES ($1, $2, $3, $4, $5);

-- name: ListShareLinkItems :many
-- 快照条目（P1-8）：素材被彻底删除后行仍在，state='unavailable'，页面显示"该内容已不可用"。
SELECT * FROM share_link_items WHERE link_id = $1 ORDER BY asset_id, variant;

-- name: MarkShareLinkItemsUnavailableByAsset :execrows
-- 素材彻底删除时调用（worker）：保留快照行、置不可用，同时销毁 wrapped_fk（密钥一并销毁）。
UPDATE share_link_items
SET state = 'unavailable', unavailable_at = now(), wrapped_fk = NULL
WHERE asset_id = $1 AND state = 'active';

-- name: DeleteShareLinkItems :execrows
-- 撤销/过期时由应用层在同一事务里先删 items，再删 share_links 行（v2.2：link 侧不再级联）。
DELETE FROM share_link_items WHERE link_id = $1;

-- name: CountShareLinkItemsByState :one
SELECT count(*)::bigint AS count FROM share_link_items WHERE link_id = $1 AND state = $2;

-- name: RevokeShareLink :execrows
UPDATE share_links SET state = 'revoked', revoked_at = now()
WHERE id = $1 AND state = 'active';

-- name: RecordShareLinkHit :exec
UPDATE share_links SET hit_count = hit_count + 1, last_hit_at = now() WHERE id = $1;

-- name: InsertShareLinkHit :exec
INSERT INTO share_link_hits (link_id, ip_hash) VALUES ($1, $2);
