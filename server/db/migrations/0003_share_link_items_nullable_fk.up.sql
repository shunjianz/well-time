-- v2.2 对齐：分享链接快照行必须能在素材彻底删除后保留（§8.10 删除顺序 ⑤）。
-- 0002 只加了 state/unavailable_at，wrapped_fk 仍是 NOT NULL，素材删除时无法"密钥一并销毁"，
-- 因此这里把 wrapped_fk 放宽为可空，并用成对 CHECK 保证 active 行一定有信封。
BEGIN;

-- link 侧不再隐式级联：撤销/过期由应用层在同一事务里先删 items 再删 share_links 行
ALTER TABLE share_link_items DROP CONSTRAINT IF EXISTS share_link_items_link_id_fkey;
ALTER TABLE share_link_items
  ADD CONSTRAINT share_link_items_link_id_fkey
  FOREIGN KEY (link_id) REFERENCES share_links(id) ON DELETE RESTRICT;

ALTER TABLE share_link_items ALTER COLUMN wrapped_fk DROP NOT NULL;
ALTER TABLE share_link_items
  ADD CONSTRAINT share_link_items_wrapped_fk_paired
  CHECK ((state = 'active') = (wrapped_fk IS NOT NULL));

-- 上传主链的查询路径索引（按用户取会话、按素材续传、按库删对象）
CREATE INDEX idx_upload_sessions_user_state ON upload_sessions (user_id, state);
CREATE INDEX idx_upload_sessions_asset ON upload_sessions (asset_id);
CREATE INDEX idx_storage_objects_library ON storage_objects (library_id);

COMMIT;
