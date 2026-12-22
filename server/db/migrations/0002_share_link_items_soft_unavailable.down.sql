-- 回滚 0002：恢复级联删除（仅本地/CI）。若已存在 unavailable 行，回到 0001 语义会丢失"保留行"能力。
BEGIN;

DROP INDEX IF EXISTS idx_share_link_items_asset_state;
ALTER TABLE share_link_items DROP CONSTRAINT IF EXISTS share_link_items_unavailable_paired;
ALTER TABLE share_link_items DROP CONSTRAINT IF EXISTS share_link_items_state_check;
DELETE FROM share_link_items WHERE state = 'unavailable' AND unavailable_at IS NOT NULL;
ALTER TABLE share_link_items DROP COLUMN IF EXISTS unavailable_at;
ALTER TABLE share_link_items DROP COLUMN IF EXISTS state;
ALTER TABLE share_link_items
  ADD CONSTRAINT share_link_items_asset_id_fkey
  FOREIGN KEY (asset_id) REFERENCES assets(id) ON DELETE CASCADE;

COMMIT;
