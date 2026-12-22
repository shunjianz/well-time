-- 相册访问口令（§8.16.2 P1-5 / P1-15）：
--   - 口令只用于派生 `KEK_pw`，服务端**只存密文信封与校验哈希**，不存口令也不存派生密钥；
--   - KDF 参数随口令一起存（换机、低端机都必须按存下来的参数解，P1-3）；
--   - `grantToken` 只存哈希：库里泄露也拿不到可用的令牌。
CREATE TABLE album_passwords (
  album_id      char(16) PRIMARY KEY REFERENCES albums(id) ON DELETE CASCADE,
  kdf_alg       text NOT NULL,                -- argon2id13-1
  kdf_salt      bytea NOT NULL,               -- 16 字节
  kdf_mem       int NOT NULL,                 -- KiB；低端机按此值，不做"设备当前档位"解旧信封
  kdf_ops       int NOT NULL,                 -- 时间成本 t
  kdf_par       int NOT NULL DEFAULT 1,       -- 并行度 p
  verifier_hash bytea NOT NULL,               -- sha256(verifier)，verifier = HMAC(KEK_pw, "album-password-verifier\0albumId")
  created_by    char(16) NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE album_grants (
  token_hash bytea PRIMARY KEY,               -- sha256(grantToken)
  album_id   char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  user_id    char(16) NOT NULL,
  issued_at  timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,            -- TTL 30 分钟
  revoked_at timestamptz
);

CREATE INDEX idx_album_grants_user ON album_grants (album_id, user_id);
CREATE INDEX idx_album_grants_expires ON album_grants (expires_at);
