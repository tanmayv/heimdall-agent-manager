BEGIN;
-- REQ-TOPQ-6: a delayed trigger with aggregate=1 collects every matching event
-- into one run for a fixed window (delay_s) instead of debouncing per entity.
ALTER TABLE action_triggers ADD COLUMN aggregate INTEGER NOT NULL DEFAULT 0;
COMMIT;
