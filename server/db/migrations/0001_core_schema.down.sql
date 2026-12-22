-- 回滚 0001_core_schema（仅本地/CI 使用）
BEGIN;

DROP TABLE IF EXISTS jobs;
DROP TABLE IF EXISTS audit_log;
DROP TABLE IF EXISTS changes;
DROP TABLE IF EXISTS tombstones;
DROP TABLE IF EXISTS storage_objects;
DROP TABLE IF EXISTS upload_sessions;
DROP TABLE IF EXISTS share_link_hits;
DROP TABLE IF EXISTS share_link_items;
DROP TABLE IF EXISTS share_links;
DROP TABLE IF EXISTS album_items;
DROP TABLE IF EXISTS stories;
DROP TABLE IF EXISTS asset_files;
DROP TABLE IF EXISTS asset_resources;
DROP TABLE IF EXISTS assets;
DROP TABLE IF EXISTS album_key_requests;
DROP TABLE IF EXISTS album_password_envelopes;
DROP TABLE IF EXISTS album_key_envelopes;
DROP TABLE IF EXISTS album_members;
DROP TABLE IF EXISTS albums;
DROP TABLE IF EXISTS libraries;
DROP TABLE IF EXISTS devices;
DROP TABLE IF EXISTS sms_codes;
DROP TABLE IF EXISTS account_identities;
DROP TABLE IF EXISTS users;

COMMIT;
