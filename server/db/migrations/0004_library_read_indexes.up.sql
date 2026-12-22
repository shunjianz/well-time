-- 云图库读取（§7.3 #42）的键集分页索引。
--
-- 排序键是 COALESCE(taken_at, created_at)：没有 EXIF 拍摄时间的素材（多数截图、
-- 部分导入件）按上传时间归位，而不是被甩到列表末尾。0001 的 idx_assets_lib_state_taken
-- 是 plain 列索引，对这个表达式无效，因此这里按表达式重建一条，
-- 否则每一页都会退化成全表排序（宫格上拉分页会随库增大线性变慢）。

CREATE INDEX idx_assets_lib_state_sort
  ON assets (library_id, state, (COALESCE(taken_at, created_at)) DESC, id DESC);

-- 按来源筛选 + 同一排序键（§8.0.2「按设备/来源筛选是索引覆盖查询」）。
CREATE INDEX idx_assets_lib_source_sort
  ON assets (library_id, source, state, (COALESCE(taken_at, created_at)) DESC, id DESC);

-- 按设备筛选 + 同一排序键。
CREATE INDEX idx_assets_lib_device_sort
  ON assets (library_id, source_device_id, state, (COALESCE(taken_at, created_at)) DESC, id DESC);
