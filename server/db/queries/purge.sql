-- 素材彻底删除（§8.10 删除顺序 ⑤）：必须先置分享快照 unavailable，再删对象，最后删行。
-- 顺序由 internal/purge 保证；这里只提供单表操作，便于在同一个事务里串起来。

-- name: DeleteAssetFiles :execrows
DELETE FROM asset_files WHERE asset_id = $1;

-- name: DeleteAssetResources :execrows
DELETE FROM asset_resources WHERE asset_id = $1;

-- name: DeleteAlbumItemsByAsset :execrows
DELETE FROM album_items WHERE asset_id = $1;

-- name: DeleteStorageObject :execrows
DELETE FROM storage_objects WHERE storage_key = $1;

-- name: DeleteAssetRow :execrows
DELETE FROM assets WHERE id = $1 AND library_id = $2;

-- name: MarkAssetTrashed :execrows
UPDATE assets
SET state = 'trashed',
    trashed_at = now(),
    purge_after = now() + interval '60 days',
    updated_at = now()
WHERE id = $1 AND library_id = $2 AND state = 'active';

-- name: ListDuePurgeAssets :many
SELECT * FROM assets
WHERE state = 'trashed' AND purge_after <= now()
ORDER BY purge_after
LIMIT $1;

-- name: DeleteUploadSessionsByAsset :execrows
DELETE FROM upload_sessions WHERE asset_id = $1 AND state <> 'completed';

-- name: InsertTombstone :exec
INSERT INTO tombstones (scope, scope_id, entity, entity_id, seq)
VALUES ($1, $2, $3, $4, $5)
ON CONFLICT (scope, scope_id, entity, entity_id) DO UPDATE SET seq = EXCLUDED.seq, deleted_at = now();
