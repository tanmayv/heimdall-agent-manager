-- Distinguish an app being hard-deleted from an ordinary archived app.
ALTER TABLE apps ADD COLUMN deleting INTEGER NOT NULL DEFAULT 0 CHECK (deleting IN (0,1));
