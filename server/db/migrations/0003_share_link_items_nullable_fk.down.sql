-- 回滚 0003：恢复 wrapped_fk NOT NULL 与 link 侧级联。
-- 先清掉 unavailable 行（它们的 wrapped_fk 已销毁，无法回填），这是 down 迁移的可接受代价。
BEGIN;

DELETE FROM share_link_items WHERE wrapped_fk IS NULL;

ALTER TABLE share_link_items DROP CONSTRAINT IF EXISTS share_link_items_wrapped_fk_paired;
ALTER TABLE share_link_items ALTER COLUMN wrapped_fk SET NOT NULL;

ALTER TABLE share_link_items DROP CONSTRAINT IF EXISTS share_link_items_link_id_fkey;
ALTER TABLE share_link_items
  ADD CONSTRAINT share_link_items_link_id_fkey
  FOREIGN KEY (link_id) REFERENCES share_links(id) ON DELETE CASCADE;

DROP INDEX IF EXISTS idx_storage_objects_library;
DROP INDEX IF EXISTS idx_upload_sessions_asset;
DROP INDEX IF EXISTS idx_upload_sessions_user_state;

COMMIT;
