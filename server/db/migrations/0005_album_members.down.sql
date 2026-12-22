BEGIN;

DROP INDEX IF EXISTS idx_album_members_album_state;

ALTER TABLE album_members DROP COLUMN IF EXISTS invited_at;

COMMIT;
