-- 故事时间线的读放大点（§8.0.2）：
--  - 册内按故事翻页：story_date DESC, id DESC；
--  - 故事详情与"散片区"各自独立游标，两者都走 album_items；
--  - 故事卡要张数与封面，子查询也吃这两个索引。
CREATE INDEX IF NOT EXISTS idx_album_items_album_story
  ON album_items (album_id, story_id, state, added_at DESC, asset_id DESC);

CREATE INDEX IF NOT EXISTS idx_album_items_loose
  ON album_items (album_id, added_at DESC, asset_id DESC)
  WHERE state = 'active' AND story_id IS NULL;
