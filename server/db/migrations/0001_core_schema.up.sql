-- 娓娓时光 · Phase 0 契约基线：核心数据模型
-- 来源：ARCHITECTURE v2.1 §7.2（DDL 唯一来源），附录 E.1 十项决策已定稿，此处不改数据形状。
-- 约定：bytea 一律存密文或不可逆值；char(16) 为客户端生成的 Crockford Base32 资源 ID（§7.1）。
-- 说明：仅调整了 §7.2 中的两处书写问题（albums 末尾多余逗号）并给索引显式命名，字段与约束不变。

BEGIN;

-- ---------------------------------------------------------------- 账号与身份

-- 账号：没有任何口令/邮箱字段。身份在 account_identities，密钥材料只由恢复码/独立口令包裹。
CREATE TABLE users (
  id                   char(16) PRIMARY KEY,               -- 客户端生成
  mk_salt              bytea NOT NULL,                     -- 独立口令 KDF 盐（公开；恢复码走 HKDF 不需要盐）
  argon2_params        jsonb NOT NULL,                     -- {m,t,p}，随信封存，便于未来升级参数（P1-3）
  mk_envelope_recovery bytea NOT NULL,                     -- MK 被 KEK_rec 包裹（恢复码路径，主路径）
  mk_envelope_pass     bytea,                              -- MK 被 KEK_pass 包裹（独立口令，可选第二份）
  uk_pub               bytea NOT NULL,                     -- UK 公钥（X25519），公开
  uk_priv_wrapped      bytea NOT NULL,                     -- UK 私钥被 MK 包裹
  state                text  NOT NULL DEFAULT 'active',    -- active | pending_deletion | disabled
  deletion_due_at      timestamptz,                        -- 注销冷静期
  quota_bytes          bigint NOT NULL DEFAULT 5368709120,-- 5 GiB 免费（账号级额度；用量记在 libraries.used_bytes）
  quota_plan           text  NOT NULL DEFAULT 'free',      -- free | plus（付费扩容预留，Phase 2）
  quota_expires_at     timestamptz,                        -- 付费额度到期时间（free 为 NULL）
  created_at           timestamptz NOT NULL DEFAULT now(),
  CHECK (quota_bytes > 0)
);

-- 身份绑定：微信 openid / 手机号，一条账号可绑定 0..N 个身份（A10）
CREATE TABLE account_identities (
  user_id      char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  kind         text NOT NULL,                              -- wechat | phone
  app_id       text,                                       -- 微信 AppID（区分多应用；手机号为 NULL）
  open_id      text,                                       -- 微信 openid（未绑定微信为 NULL）
  union_id     text,                                       -- 微信 unionid（可空）
  phone_hash   bytea,                                      -- HMAC(k_phone, E.164)，唯一索引用
  phone_enc    bytea,                                      -- KMS AEAD 密文（客服/DLT 可解，读取需审计）
  verified_at  timestamptz NOT NULL DEFAULT now(),
  last_used_at timestamptz,
  PRIMARY KEY (user_id, kind),
  CHECK ((kind = 'wechat' AND open_id IS NOT NULL AND phone_hash IS NULL)
      OR (kind = 'phone'  AND phone_hash IS NOT NULL AND open_id IS NULL))
);
CREATE UNIQUE INDEX uq_account_identities_open_id ON account_identities (app_id, open_id) WHERE open_id IS NOT NULL;
CREATE UNIQUE INDEX uq_account_identities_phone_hash ON account_identities (phone_hash) WHERE phone_hash IS NOT NULL;
CREATE INDEX idx_account_identities_union_id ON account_identities (union_id) WHERE union_id IS NOT NULL;

-- 短信验证码：只存哈希，5 分钟过期（§6.5.5）
CREATE TABLE sms_codes (
  id           bigserial PRIMARY KEY,
  phone_hash   bytea NOT NULL,
  code_hash    bytea NOT NULL,                             -- HMAC(pepper, code)
  purpose      text NOT NULL,                              -- login | bind | rebind
  attempts     int  NOT NULL DEFAULT 0,
  ip_hash      bytea,
  expires_at   timestamptz NOT NULL,
  consumed_at  timestamptz,
  created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_sms_codes_phone_created ON sms_codes (phone_hash, created_at DESC);
CREATE INDEX idx_sms_codes_expires ON sms_codes (expires_at);

-- 设备：只承担"凭证绑定与吊销"，不持有任何密钥信封
CREATE TABLE devices (
  id                 char(16) PRIMARY KEY,
  user_id            char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name               text NOT NULL,
  platform           text NOT NULL,                        -- ios | android
  refresh_token_hash bytea,                                -- 旋转后只留存哈希
  last_seen_at       timestamptz,
  revoked_at         timestamptz
);

-- ---------------------------------------------------------------- 云图库

-- 云图库：每用户唯一、无成员、无密码、无链接；素材的唯一归属域（§8.0、§8.14）
CREATE TABLE libraries (
  id          char(16) PRIMARY KEY,                        -- 客户端生成（注册时一并创建）
  user_id     char(16) NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,
  lk_wrapped  bytea NOT NULL,                              -- LK 被 MK 包裹（服务端只见密文）
  alg         text  NOT NULL DEFAULT 'xchacha20p1305-1',
  key_version int   NOT NULL DEFAULT 1,                    -- LK 轮换预留；MVP 恒为 1
  asset_count int   NOT NULL DEFAULT 0,
  used_bytes  bigint NOT NULL DEFAULT 0,                   -- 全库用量（唯一权威计数）
  state       text  NOT NULL DEFAULT 'active',             -- active | purged
  seq         bigint NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------- 相册（叙事容器）

-- 相册不持有素材所有权，只通过 album_items 引用云图库素材（§8.0）
CREATE TABLE albums (
  id              char(16) PRIMARY KEY,                    -- 客户端生成
  owner_user_id   char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name_ct         bytea NOT NULL,                          -- 相册名明文不上传；用当前 AK 加密
  name_alg        text  NOT NULL DEFAULT 'xchacha20p1305-1',
  key_epoch       int   NOT NULL DEFAULT 1,                -- 当前 epoch；每次 rekey +1
  history_policy  text  NOT NULL DEFAULT 'full',           -- full | from_join
  access_mode     text  NOT NULL DEFAULT 'members',        -- members | members_and_password
  pwd_salt        bytea,                                   -- 密码 KDF 盐（32B；改密码即换盐）
  pwd_kdf         jsonb,                                   -- {alg:'argon2id', m, t, p}
  pwd_set_at      timestamptz,
  pwd_epoch_count int   NOT NULL DEFAULT 0,                -- 密码信封已覆盖的 epoch 数
  cover_asset_id  char(16),                                -- 仅作封面引用，可为空
  member_count    int   NOT NULL DEFAULT 1,
  item_count      int   NOT NULL DEFAULT 0,                -- 引用的条目数（不是素材数，也不是字节数）
  state           text  NOT NULL DEFAULT 'active',         -- active | frozen | trashed | deleted
  frozen_reason   text,                                    -- 举报处置等
  trashed_at      timestamptz,
  purge_after     timestamptz,                             -- 相册回收站 30 天
  seq             bigint NOT NULL,                         -- 同步游标
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  CHECK (access_mode IN ('members','members_and_password'))
);

-- 成员：两级权限（view ⊂ upload），不存在"仅上传不可看"
CREATE TABLE album_members (
  album_id     char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  user_id      char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  role         text NOT NULL,                              -- owner | upload | view
  state        text NOT NULL,                              -- invited | active | removed | left
  joined_epoch int  NOT NULL,                              -- 从哪个 epoch 起可见（from_join 过滤依据）
  invited_by   char(16),
  joined_at    timestamptz,
  left_at      timestamptz,
  seq          bigint NOT NULL,
  PRIMARY KEY (album_id, user_id),
  CHECK (role IN ('owner','upload','view'))
);
CREATE INDEX idx_album_members_user_state ON album_members (user_id, state);  -- "我在哪些相册里"

-- 成员信封：每个成员 × 每个 epoch 一条（~80B），服务端只中转
CREATE TABLE album_key_envelopes (
  album_id    char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  user_id     char(16) NOT NULL,
  epoch       int  NOT NULL,
  wrapped_ak  bytea NOT NULL,                              -- AK_epoch 用该用户 UK 公钥包裹
  alg         text NOT NULL DEFAULT 'ecies-x25519-hkdf-1',
  created_by  char(16) NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (album_id, user_id, epoch)
);

-- 密码信封：每个 epoch 一条，用 KEK_pw_album 包裹（非成员只读入口）
CREATE TABLE album_password_envelopes (
  album_id   char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  epoch      int  NOT NULL,
  wrapped_ak bytea NOT NULL,
  alg        text NOT NULL DEFAULT 'xchacha20p1305-1',
  created_by char(16) NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (album_id, epoch)
);

-- 待补信封的待办（邀请者离线时可由其他在线成员代劳）
CREATE TABLE album_key_requests (
  album_id   char(16) NOT NULL,
  user_id    char(16) NOT NULL,
  epoch      int  NOT NULL,
  reason     text NOT NULL,                                -- member_accepted | epoch_advanced
  state      text NOT NULL DEFAULT 'pending',              -- pending | done
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (album_id, user_id, epoch)
);

-- ---------------------------------------------------------------- 素材

-- 素材：必属一个云图库（每用户唯一）；不属于任何相册（相册通过 album_items 引用）
CREATE TABLE assets (
  id                char(16) PRIMARY KEY,
  library_id        char(16) NOT NULL REFERENCES libraries(id) ON DELETE CASCADE,
  uploader_user_id  char(16) NOT NULL REFERENCES users(id),-- 与 library.user_id 相同；配额归属（谁传谁付）
  state             text NOT NULL DEFAULT 'active',        -- active | trashed | purged
  media_type        text NOT NULL,                         -- photo | video
  source            text NOT NULL DEFAULT 'camera',        -- camera | screenshot | imported | other
  source_device_id  char(16),                              -- 拍摄/导入设备的本机标识（非硬件序列号，§6.6）
  taken_at          timestamptz,                           -- EXIF 解析后的拍摄时间（空则用上传时间）
  width             int,
  height            int,
  duration_ms       int,
  dedupe_tag        bytea NOT NULL,                        -- HMAC(k_dedupe, BLAKE3-256(明文))；素材稳定标识 + FK 派生输入
  hash_alg          text NOT NULL DEFAULT 'blake3-256-1',  -- 哈希算法版本；选后永不切换（R34）
  taken_tz_offset   int,                                   -- EXIF 时区偏移（分钟）；按天分组用本地拍摄日
  ciphertext_size   bigint NOT NULL,                       -- 三档变体合计
  verify_state      text NOT NULL DEFAULT 'pending',       -- pending | verified | mismatch（本地清理准入门槛）
  verified_at       timestamptz,                           -- 服务端全部校验通过的时间
  is_favorite       boolean NOT NULL DEFAULT false,        -- 收藏：跨设备一致的"永不建议清理"标记
  seq               bigint NOT NULL,                       -- 行版本（只做行版本，不对外）
  trashed_at        timestamptz,
  purge_after       timestamptz,                           -- 素材回收站 60 天
  created_at        timestamptz NOT NULL DEFAULT now(),
  updated_at        timestamptz NOT NULL DEFAULT now(),
  UNIQUE (library_id, dedupe_tag)                          -- 去重只在云图库（= 单用户）内生效
);
CREATE INDEX idx_assets_lib_state_taken ON assets (library_id, state, taken_at DESC, id DESC);
CREATE INDEX idx_assets_lib_source ON assets (library_id, source, state, taken_at DESC);
CREATE INDEX idx_assets_lib_device ON assets (library_id, source_device_id, taken_at DESC);
CREATE INDEX idx_assets_lib_seq ON assets (library_id, seq);
CREATE INDEX idx_assets_lib_verify_pending ON assets (library_id, verify_state) WHERE verify_state <> 'verified';
CREATE INDEX idx_assets_purge ON assets (purge_after) WHERE state = 'trashed';

-- 原始资源（P0-6）：一个素材可含多个原始资源（Live Photo = photo+live_video；RAW+JPEG；编辑版 adjustment）
CREATE TABLE asset_resources (
  asset_id          char(16) NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  role              text NOT NULL,                         -- photo | live_video | raw | adjustment | depth | other
  storage_key       text NOT NULL,                         -- 服务端生成，客户端不可提交（R33）
  content_type      text NOT NULL,                         -- 唯一格式来源（P1-2）
  plaintext_size    bigint NOT NULL,
  ciphertext_size   bigint NOT NULL,
  ciphertext_sha256 bytea NOT NULL,
  header            bytea NOT NULL,                        -- 24B secretstream header（随密文存）
  chunk_size        int   NOT NULL,
  is_required       boolean NOT NULL DEFAULT true,         -- verify_state=verified 要求全部必需资源齐全
  PRIMARY KEY (asset_id, role)
);

-- 派生变体（thumb/preview 等，按资源派生；各自独立加密对象）
-- 注意：库侧不存 FK 信封——FK 由 (LK, dedupeTag) 派生，换机可重算（ADR-44）
CREATE TABLE asset_files (
  asset_id          char(16) NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  resource_role     text NOT NULL,                         -- 对应 asset_resources.role
  variant           text NOT NULL,                         -- thumb | preview | video_poster
  storage_key       text NOT NULL,                         -- 对象 key（服务端生成）
  ciphertext_size   bigint NOT NULL,
  ciphertext_sha256 bytea NOT NULL,                        -- 覆盖整个容器（含 header），服务端可验证
  header            bytea NOT NULL,                        -- 24B 随机 header
  chunk_size        int   NOT NULL,
  alg               text NOT NULL DEFAULT 'xchacha20p1305-1',
  PRIMARY KEY (asset_id, resource_role, variant)
);

-- ---------------------------------------------------------------- 相册条目与故事

-- 故事：相册的下级对象，是时间线的单位；必须属于一个相册（album_id NOT NULL）
-- 极简模型：只有一个必填字段 story_date；没有地点、没有起止区间、没有显式封面
CREATE TABLE stories (
  id         char(16) PRIMARY KEY,                         -- 客户端生成（§7.1）
  album_id   char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  story_date date NOT NULL DEFAULT current_date,           -- 唯一必填字段；排序主键
  title_ct   bytea,                                        -- 标题可选；为空时客户端按 story_date 渲染
  key_epoch  int  NOT NULL,                                -- 加密所用 AK epoch；读取按"已持有信封"过滤
  note_ct    bytea,                                        -- 说明可选，且不在新建页出现
  created_by char(16) NOT NULL,                            -- 决定"非 owner 只能改/删自己创建的故事"
  state      text NOT NULL DEFAULT 'active',               -- active | removed
  seq        bigint NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_stories_album_date ON stories (album_id, state, story_date DESC, id DESC);
CREATE INDEX idx_stories_album_creator ON stories (album_id, created_by) WHERE state = 'active';

-- 相册条目：引用，不是归属。一条 = "某相册引用了某素材"
CREATE TABLE album_items (
  album_id        char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  asset_id        char(16) NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  added_by        char(16) NOT NULL,                       -- 谁加的（决定"非 owner 只能移出自己的条目"）
  wrapped_fk      bytea NOT NULL,                          -- FK 用加入时的 AK_epoch 包裹（一条条目一份）
  key_epoch       int  NOT NULL,                           -- 加入时的 epoch（history_policy 依据）
  story_id        char(16) REFERENCES stories(id) ON DELETE SET NULL,  -- 归属故事（可空：未归档散片）
  state           text NOT NULL DEFAULT 'active',          -- active | removed
  seq             bigint NOT NULL,
  added_at        timestamptz NOT NULL DEFAULT now(),
  removed_at      timestamptz,
  removed_by      char(16),
  removed_reason  text,                                    -- manual | album_trashed | asset_trashed
  PRIMARY KEY (album_id, asset_id)
);
CREATE INDEX idx_album_items_album_state ON album_items (album_id, state, added_at DESC, asset_id DESC);
CREATE INDEX idx_album_items_album_story ON album_items (album_id, story_id, added_at DESC) WHERE state = 'active';
CREATE INDEX idx_album_items_asset ON album_items (asset_id, state);
CREATE INDEX idx_album_items_album_seq ON album_items (album_id, seq);

-- ---------------------------------------------------------------- 分享链接

-- 分享链接：一条链接 = 一份"资产快照 + 每条资产一个 CK 包裹"；服务端不持有 CK（§8.12）
CREATE TABLE share_links (
  id                  char(16) PRIMARY KEY,                -- linkId，客户端生成（§7.1）
  album_id            char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  created_by          char(16) NOT NULL REFERENCES users(id),
  ck_wrapped_by_pwd   bytea,                               -- 仅当设了链接访问密码：CK 被 KEK_link 包裹
  pwd_salt            bytea,                               -- 随 fragment 下发；不入日志
  pwd_kdf             jsonb,                               -- {alg:'argon2id', m:32768, t:3, p:1}
  state               text  NOT NULL DEFAULT 'active',     -- active | revoked | expired
  snapshot_item_count int   NOT NULL,                      -- 创建时的条目数（冻结，永不随之更新）
  snapshot_bytes      bigint NOT NULL,                     -- 创建时的密文总量
  expires_at          timestamptz NOT NULL,                -- 上限 now()+30d；不提供永久链接
  revoked_at          timestamptz,
  hit_count           bigint NOT NULL DEFAULT 0,           -- 只用于给 owner 看"被打开次数"
  last_hit_at         timestamptz,
  seq                 bigint NOT NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  CHECK (state IN ('active','revoked','expired')),
  CHECK (expires_at > created_at),
  CHECK (expires_at <= created_at + interval '30 days'),
  CHECK ((pwd_salt IS NULL) = (ck_wrapped_by_pwd IS NULL))
);
CREATE INDEX idx_share_links_album_state ON share_links (album_id, state);
CREATE INDEX idx_share_links_active_expiry ON share_links (state, expires_at) WHERE state = 'active';

-- 链接快照：创建时一次性写入，之后与相册彻底解耦（R30）
CREATE TABLE share_link_items (
  link_id    char(16) NOT NULL REFERENCES share_links(id) ON DELETE CASCADE,
  asset_id   char(16) NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  variant    text NOT NULL,                                -- thumb | preview | original | video_poster
  wrapped_fk bytea NOT NULL,                               -- FK 被 CK 包裹；撤销即删这一行
  alg        text NOT NULL DEFAULT 'xchacha20p1305-1',
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (link_id, asset_id, variant)
);
CREATE INDEX idx_share_link_items_asset ON share_link_items (asset_id);

-- 匿名访问计数：不存身份，只存 IP 哈希，保留 7 天（§6.6、§8.12.5）
CREATE TABLE share_link_hits (
  id      bigserial PRIMARY KEY,                           -- 内部用，不对外
  link_id char(16) NOT NULL,
  ip_hash bytea NOT NULL,                                  -- HMAC(pepper, ip)：不可逆、不可反查身份
  at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_share_link_hits_link_at ON share_link_hits (link_id, at DESC);
CREATE INDEX idx_share_link_hits_ip_at ON share_link_hits (ip_hash, at DESC);

-- ---------------------------------------------------------------- 上传与对象

-- 上传事务
CREATE TABLE upload_sessions (
  id              char(16) PRIMARY KEY,                    -- 上传会话 ID（16 字符）
  user_id         char(16) NOT NULL,
  asset_id        char(16) NOT NULL,
  resource_role   text NOT NULL DEFAULT 'photo',           -- 与 asset_resources.role 对齐
  variant         text NOT NULL,
  storage_key     text NOT NULL,                           -- 服务端生成并绑定本会话；客户端不回传（R33）
  s3_upload_id    text,                                    -- multipart 时为 S3 uploadId；单 PUT 为 NULL
  mode            text NOT NULL,                           -- single | multipart
  chunk_size      int,
  expected_size   bigint NOT NULL,                         -- 密文大小
  expected_sha256 bytea NOT NULL,                          -- 密文哈希
  state           text NOT NULL DEFAULT 'open',            -- open | completed | aborted
  expires_at      timestamptz NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now()
);

-- 物理对象清单（无 refcount：秒传复用同一 assetId，一个对象只属一个素材）
CREATE TABLE storage_objects (
  storage_key     text PRIMARY KEY,                        -- 服务端按 (uid, assetId, role, variant) 计算
  library_id      char(16) NOT NULL,
  ciphertext_size bigint NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now()
);

-- 墓碑：按作用域记录（云图库或相册）
CREATE TABLE tombstones (
  scope      text NOT NULL,                                -- library | album
  scope_id   char(16) NOT NULL,                            -- library_id 或 album_id
  entity     text NOT NULL DEFAULT 'asset',                -- asset | album_item | album
  entity_id  char(16) NOT NULL,                            -- 素材 ID（album_item 时同样用 asset_id）
  seq        bigint NOT NULL,
  deleted_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (scope, scope_id, entity, entity_id)
);
CREATE INDEX idx_tombstones_scope_seq ON tombstones (scope, scope_id, seq);

-- ---------------------------------------------------------------- 变更日志与运维

-- 单一变更日志（P0-8）：所有写路径在同一事务内插入；客户端只按这一张表推游标
CREATE TABLE changes (
  seq        bigserial PRIMARY KEY,                        -- 只做"日志序号"，不保证提交顺序
  scope      text NOT NULL,                                -- library | album | account
  scope_id   char(16) NOT NULL,
  entity     text NOT NULL,                                -- asset | album_item | story | album | member | share_link | library
  entity_id  char(16) NOT NULL,
  op         text NOT NULL,                                -- upsert | delete
  payload    jsonb,                                        -- 最小字段（状态、epoch、计数），永不含内容
  -- 提交水位（§7.2 记为 xmin）：PG 不允许列名与系统列 xmin 重名（SQLSTATE 42701），故列名落为 commit_xid，类型与默认值不变。
  commit_xid xid8 NOT NULL DEFAULT pg_current_xact_id(),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_changes_scope_seq ON changes (scope, scope_id, seq);
-- 读法：只返回 commit_xid < pg_snapshot_xmin(pg_current_snapshot()) 的行，避免"未提交的小 seq 被跳过"

-- 每个相册恰有一个 owner（P1-11）
CREATE UNIQUE INDEX uq_album_members_single_owner ON album_members (album_id) WHERE role = 'owner' AND state = 'active';

-- 审计（append-only；不含内容）
CREATE TABLE audit_log (
  id            bigserial PRIMARY KEY,                     -- 内部用，不对外
  actor_hash    bytea NOT NULL,                            -- HMAC(pepper, admin_uid)
  action        text NOT NULL,
  target_uid_hash bytea,
  ip            inet,
  detail        jsonb,                                     -- 白名单字段，禁含内容与密钥
  at            timestamptz NOT NULL DEFAULT now()
);

-- Outbox（MVP 用它代替 MQ）
CREATE TABLE jobs (
  id           bigserial PRIMARY KEY,
  kind         text NOT NULL,                              -- purge_asset | purge_album | purge_library | recount_refs | export_pack | rebuild_tags
  payload      jsonb NOT NULL,
  run_after    timestamptz NOT NULL DEFAULT now(),
  attempts     int NOT NULL DEFAULT 0,
  state        text NOT NULL DEFAULT 'pending',            -- pending | running | done | failed
  locked_by    text,
  locked_until timestamptz
);
CREATE INDEX idx_jobs_pick ON jobs (state, run_after) WHERE state IN ('pending','running');

COMMIT;
