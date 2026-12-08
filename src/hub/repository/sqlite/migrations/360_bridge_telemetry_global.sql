BEGIN;

-- Bridge telemetry becomes one per-account switch (telemetry_account_default);
-- the per-bridge inherit|enabled|disabled override is removed. Absence of a
-- row still means off.

-- Never extend collection to a bridge its owner explicitly turned off: an
-- owner who had any live bridge set to 'disabled' starts with the global
-- switch off. The UPDATE fires account_telemetry_opt_out (still the 331
-- version here), which purges that owner's inheriting bridges' rollups.
UPDATE telemetry_account_default SET enabled = 0
WHERE enabled = 1 AND owner_user_id IN (
  SELECT owner_user_id FROM bridges WHERE telemetry_enabled = 'disabled' AND status <> 'revoked'
);

-- Drop everything that references bridges.telemetry_enabled before the column.
DROP TRIGGER IF EXISTS bridge_telemetry_intake_insert;
DROP TRIGGER IF EXISTS bridge_telemetry_opt_out;
DROP TRIGGER IF EXISTS account_telemetry_opt_out;

-- Stored metrics now require the owner's switch to be on: purge rollups kept
-- under a per-bridge 'enabled' override while the account default was off,
-- and anything left from an owner whose switch is off.
DELETE FROM metric_rollup WHERE owner_user_id NOT IN (
  SELECT owner_user_id FROM telemetry_account_default WHERE enabled = 1
);

ALTER TABLE bridges DROP COLUMN telemetry_enabled;

CREATE TRIGGER IF NOT EXISTS bridge_telemetry_intake_insert
INSTEAD OF INSERT ON bridge_telemetry_intake BEGIN
  INSERT OR IGNORE INTO telemetry_window_receipt(bridge_id, window_start_ms)
  SELECT b.bridge_id, NEW.window_start_ms
  FROM bridges b JOIN telemetry_account_default d USING (owner_user_id)
  WHERE b.bridge_id = NEW.bridge_id AND b.status <> 'revoked' AND d.enabled = 1;

  INSERT INTO metric_rollup(owner_user_id, bridge_id, metric, provider, window_start_ms, count, sum, min, max, buckets)
  SELECT b.owner_user_id, b.bridge_id, j.value->>'metric', COALESCE(j.value->>'provider', ''),
         NEW.window_start_ms, j.value->>'count', j.value->>'sum', j.value->>'min', j.value->>'max',
         COALESCE(j.value->'buckets', '[]')
  FROM bridges b, json_each(NEW.rows) j
  WHERE b.bridge_id = NEW.bridge_id AND changes() = 1;
END;

-- Revocation still ends a bridge's stored metrics.
CREATE TRIGGER IF NOT EXISTS bridge_telemetry_opt_out
AFTER UPDATE OF status ON bridges
WHEN NEW.status = 'revoked' AND OLD.status <> 'revoked' BEGIN
  DELETE FROM metric_rollup WHERE owner_user_id=NEW.owner_user_id AND bridge_id=NEW.bridge_id;
END;

-- Turning the switch off purges every stored metric of that owner.
CREATE TRIGGER IF NOT EXISTS account_telemetry_opt_out
AFTER UPDATE OF enabled ON telemetry_account_default
WHEN NEW.enabled = 0 AND OLD.enabled <> 0 BEGIN
  DELETE FROM metric_rollup WHERE owner_user_id=NEW.owner_user_id;
END;

COMMIT;
