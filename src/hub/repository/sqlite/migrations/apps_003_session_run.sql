-- The app run a kind=app session belongs to; '' for every other kind.
ALTER TABLE shell_sessions ADD COLUMN app_run_id TEXT NOT NULL DEFAULT '';
