-- 回滚 0004：删除云图库读取的键集分页索引。
DROP INDEX IF EXISTS idx_assets_lib_device_sort;
DROP INDEX IF EXISTS idx_assets_lib_source_sort;
DROP INDEX IF EXISTS idx_assets_lib_state_sort;
