-- 0002：分享链接快照条目不再随素材级联删除（ARCHITECTURE §8.16.2 P1-8）
--
-- 原因：`share_link_items` 使用 ON DELETE CASCADE 时，素材被彻底删除会让快照行静静消失，
-- 分享页只能整条 500 或"张数对不上"。改为：保留行、标 unavailable，页面显示"该内容已不可用"。
-- 只改引用完整性，不动 §7.2 的其余字段。

BEGIN;

ALTER TABLE share_link_items DROP CONSTRAINT IF EXISTS share_link_items_asset_id_fkey;

-- active：可解；unavailable：素材已被彻底删除（或对象已清理），行保留用于"张数对得上"
ALTER TABLE share_link_items ADD COLUMN state text NOT NULL DEFAULT 'active';
ALTER TABLE share_link_items ADD COLUMN unavailable_at timestamptz;

ALTER TABLE share_link_items
  ADD CONSTRAINT share_link_items_state_check CHECK (state IN ('active','unavailable'));

-- 两者必须同时出现，避免出现"标了不可用却没有时间"的半状态
ALTER TABLE share_link_items
  ADD CONSTRAINT share_link_items_unavailable_paired
  CHECK ((state = 'unavailable') = (unavailable_at IS NOT NULL));

CREATE INDEX idx_share_link_items_asset_state ON share_link_items (asset_id, state);

COMMIT;
