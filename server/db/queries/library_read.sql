-- 云图库读取（§7.3 #42、#16）：宫格分页、按天分组、按来源/设备筛选、用量与配额。
-- 读侧只按本人的 library_id 过滤，没有 ACL 判断——库就是"我拍到的东西"（§8.14）。

-- dedupe_tag 必须返回：客户端用 FK = HKDF(LK,"fk"‖dedupeTag) 解密，换机/清理后
-- 只有服务端元数据能重算这把钥匙（P0-1、ADR-44）。它是本库内鉴权字段，不是公开标识。
--
-- 键集分页：排序键 (COALESCE(taken_at, created_at), id)，游标是上一页最后一行的这两列。
-- 不用 OFFSET：库会持续新增，offset 分页在翻页时必然重复或漏行（§7.3 参数说明：禁止 offset）。
-- 按天分桶用 taken_tz_offset 快照算出"拍摄当地日期"，跨时区旅行不会把历史照片重排（§8.0.2）。
-- 每桶计数用窗口函数在 LIMIT 之前算完，因此 count 是整天（含未加载页）的真实数量。
-- name: ListLibraryAssetsPage :many
WITH filtered AS (
  SELECT
    a.id,
    a.media_type,
    a.source,
    a.source_device_id,
    a.taken_at,
    a.width,
    a.height,
    a.duration_ms,
    a.verify_state,
    a.verified_at,
    a.is_favorite,
    a.ciphertext_size,
    a.created_at,
    encode(a.dedupe_tag, 'hex') AS dedupe_tag,
    a.hash_alg,
    COALESCE(a.taken_at, a.created_at) AS sort_at,
    (
      ((COALESCE(a.taken_at, a.created_at) AT TIME ZONE 'UTC')
        + make_interval(mins => COALESCE(a.taken_tz_offset, 0)))::date
    ) AS taken_day
  FROM assets a
  WHERE a.library_id = sqlc.arg(library_id)
    AND a.state = 'active'
    AND (sqlc.narg(sources)::text[] IS NULL OR a.source = ANY(sqlc.narg(sources)::text[]))
    AND (sqlc.narg(device_id)::text IS NULL OR a.source_device_id = sqlc.narg(device_id)::char(16))
    AND (
      sqlc.narg(before_at)::timestamptz IS NULL
      OR (COALESCE(a.taken_at, a.created_at), a.id)
         < (sqlc.narg(before_at)::timestamptz, sqlc.narg(before_id)::char(16))
    )
)
SELECT
  f.id,
  f.media_type,
  f.source,
  f.source_device_id,
  f.taken_at,
  f.width,
  f.height,
  f.duration_ms,
  f.verify_state,
  f.verified_at,
  f.is_favorite,
  f.ciphertext_size,
  f.created_at,
  f.dedupe_tag,
  f.hash_alg,
  f.sort_at,
  f.taken_day,
  count(*) OVER (PARTITION BY f.taken_day)::bigint AS day_count,
  count(*) FILTER (WHERE f.verify_state = 'verified')
    OVER (PARTITION BY f.taken_day)::bigint AS day_verified,
  ARRAY(SELECT DISTINCT r.role FROM asset_resources r WHERE r.asset_id = f.id)::text[] AS resource_roles,
  ARRAY(SELECT DISTINCT af.variant FROM asset_files af WHERE af.asset_id = f.id)::text[] AS variants
FROM filtered f
ORDER BY f.sort_at DESC, f.id DESC
LIMIT sqlc.arg(row_limit);

-- 同一筛选条件下的总数（含未加载页），用于"共 N 张"与筛选结果计数。
-- name: CountLibraryAssets :one
SELECT count(*)::bigint AS count
FROM assets
WHERE library_id = sqlc.arg(library_id)
  AND state = 'active'
  AND (sqlc.narg(sources)::text[] IS NULL OR source = ANY(sqlc.narg(sources)::text[]))
  AND (sqlc.narg(device_id)::text IS NULL OR source_device_id = sqlc.narg(device_id)::char(16));

-- 筛选页的"按设备"列表：只用 source_device_id（本机安装标识），不碰任何硬件序列号（§6.6）。
-- name: ListLibraryDevices :many
SELECT
  source_device_id AS device_id,
  count(*)::bigint AS asset_count,
  COALESCE(sum(ciphertext_size), 0)::bigint AS bytes,
  max(COALESCE(taken_at, created_at))::timestamptz AS last_taken_at
FROM assets
WHERE library_id = $1 AND state = 'active' AND source_device_id IS NOT NULL
GROUP BY source_device_id
ORDER BY last_taken_at DESC
LIMIT 50;

-- 用量：按来源分布（容量页的三段图之一）。
-- name: LibraryUsageBySource :many
SELECT
  source,
  count(*)::bigint AS asset_count,
  COALESCE(sum(ciphertext_size), 0)::bigint AS bytes
FROM assets
WHERE library_id = $1 AND state = 'active'
GROUP BY source
ORDER BY bytes DESC;

-- 用量：按媒体类型分布（照片 / 视频）。
-- name: LibraryUsageByMediaType :many
SELECT
  media_type,
  count(*)::bigint AS asset_count,
  COALESCE(sum(ciphertext_size), 0)::bigint AS bytes
FROM assets
WHERE library_id = $1 AND state = 'active'
GROUP BY media_type
ORDER BY bytes DESC;

-- 用量：按设备分布。
-- name: LibraryUsageByDevice :many
SELECT
  source_device_id AS device_id,
  count(*)::bigint AS asset_count,
  COALESCE(sum(ciphertext_size), 0)::bigint AS bytes
FROM assets
WHERE library_id = $1 AND state = 'active' AND source_device_id IS NOT NULL
GROUP BY source_device_id
ORDER BY bytes DESC
LIMIT 50;

-- 用量：回收站占用（计入 usedBytes，但可以提前清空，§8.10）。
-- name: LibraryTrashedUsage :one
SELECT
  count(*)::bigint AS asset_count,
  COALESCE(sum(ciphertext_size), 0)::bigint AS bytes
FROM assets
WHERE library_id = $1 AND state = 'trashed';

-- 批量签发下载地址（§7.3 #13）前的一次性归属校验：只返回本库的素材 id，
-- 少一个都说明调用者越权，整批拒绝（ASSET_NOT_IN_LIBRARY），不做"部分成功"。
-- name: ListActiveAssetIDsInLibrary :many
SELECT id FROM assets
WHERE library_id = $1 AND state = 'active' AND id = ANY(sqlc.arg(ids)::char(16)[]);

-- 批量取槽位：一次把 N 个素材的原始资源与派生变体全捞回来，避免每张照片两次往返。
-- name: ListAssetResourcesForAssets :many
SELECT * FROM asset_resources
WHERE asset_id = ANY(sqlc.arg(asset_ids)::char(16)[])
ORDER BY asset_id, role;

-- name: ListAssetFilesForAssets :many
SELECT * FROM asset_files
WHERE asset_id = ANY(sqlc.arg(asset_ids)::char(16)[])
ORDER BY asset_id, resource_role, variant;

-- 用量页与宫格顶部的「已备份 N / 共 M 张」：两个计数必须来自同一条 SQL，
-- 否则用户会看到"已备份 4206 / 共 4218"与筛选后的张数对不上。
-- name: LibraryAssetCounts :one
SELECT
  count(*) FILTER (WHERE state = 'active')::bigint AS active_count,
  count(*) FILTER (WHERE state = 'active' AND verify_state = 'verified')::bigint AS backed_up_count
FROM assets
WHERE library_id = $1;
