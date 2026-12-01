-- The version the app's publish rule names now, as a bridge last reported it, and that last look.
-- newest_version_id is not the highest number: a branch can be moved back.
ALTER TABLE apps ADD COLUMN newest_version_id TEXT NOT NULL DEFAULT '';
ALTER TABLE apps ADD COLUMN checked_at TEXT NOT NULL DEFAULT '';
ALTER TABLE apps ADD COLUMN check_error TEXT NOT NULL DEFAULT '';
