-- 相册成员邀请（Phase 1-2，§8.4.2）。
--
-- 0001 已经按"成员 × epoch 一条信封"建好了 album_members / album_key_envelopes，
-- 这里只补两个邀请必需的东西：
--   1. invited_at：成员列表要显示"已邀请 · 等待接受"，joined_at 在接受前为空；
--   2. (album_id, state) 索引：成员上限校验与成员列表都按"某册的 active/invited 行"过滤。
--
-- 说明：不改任何列语义。joined_epoch 在**接受时**才被写成真实值
-- （full 策略 = 1；from_join 策略 = 当前 epoch + 1），邀请阶段先写入当前 epoch 占位。

BEGIN;

ALTER TABLE album_members
  ADD COLUMN invited_at timestamptz NOT NULL DEFAULT now();

CREATE INDEX idx_album_members_album_state ON album_members (album_id, state);

COMMIT;
