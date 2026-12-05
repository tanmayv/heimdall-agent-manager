BEGIN;

-- Absence means off, including existing accounts. Deliberately do not import
-- the former browser-local toggle, which was not an authoritative opt-in.
CREATE TABLE IF NOT EXISTS telemetry_account_default (
  owner_user_id TEXT PRIMARY KEY,
  enabled INTEGER NOT NULL CHECK (enabled IN (0, 1))
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS metric_rollup (
  owner_user_id TEXT NOT NULL,
  bridge_id TEXT NOT NULL,
  metric TEXT NOT NULL,
  provider TEXT NOT NULL DEFAULT '',
  window_start_ms INTEGER NOT NULL,
  count INTEGER NOT NULL,
  sum REAL NOT NULL,
  min REAL NOT NULL,
  max REAL NOT NULL,
  buckets TEXT NOT NULL DEFAULT '[]',
  PRIMARY KEY (owner_user_id, bridge_id, window_start_ms, metric, provider)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS metric_rollup_retention ON metric_rollup(window_start_ms);

-- A receipt contains no sample data. Keep it through a short off/on cycle so
-- duplicate submissions remain impossible even after opt-out purges rollups.
CREATE TABLE IF NOT EXISTS telemetry_window_receipt (
  bridge_id TEXT NOT NULL,
  window_start_ms INTEGER NOT NULL,
  PRIMARY KEY (bridge_id, window_start_ms)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS telemetry_receipt_retention ON telemetry_window_receipt(window_start_ms);

CREATE VIEW IF NOT EXISTS bridge_telemetry_intake AS
  SELECT '' AS bridge_id, 0 AS window_start_ms, '[]' AS rows WHERE 0;

CREATE TRIGGER IF NOT EXISTS bridge_telemetry_intake_insert
INSTEAD OF INSERT ON bridge_telemetry_intake BEGIN
  INSERT OR IGNORE INTO telemetry_window_receipt(bridge_id, window_start_ms)
  SELECT b.bridge_id, NEW.window_start_ms
  FROM bridges b LEFT JOIN telemetry_account_default d USING (owner_user_id)
  WHERE b.bridge_id = NEW.bridge_id AND b.status <> 'revoked'
    AND (b.telemetry_enabled = 'enabled'
         OR (b.telemetry_enabled IN ('', 'inherit') AND d.enabled = 1));

  INSERT INTO metric_rollup(owner_user_id, bridge_id, metric, provider, window_start_ms, count, sum, min, max, buckets)
  SELECT b.owner_user_id, b.bridge_id, j.value->>'metric', COALESCE(j.value->>'provider', ''),
         NEW.window_start_ms, j.value->>'count', j.value->>'sum', j.value->>'min', j.value->>'max',
         COALESCE(j.value->'buckets', '[]')
  FROM bridges b, json_each(NEW.rows) j
  WHERE b.bridge_id = NEW.bridge_id AND changes() = 1;
END;

CREATE TRIGGER IF NOT EXISTS bridge_telemetry_opt_out
AFTER UPDATE OF telemetry_enabled, status ON bridges
WHEN (NEW.status = 'revoked' AND OLD.status <> 'revoked')
  OR (NEW.telemetry_enabled <> OLD.telemetry_enabled
      AND NEW.telemetry_enabled <> 'enabled'
      AND (NEW.telemetry_enabled = 'disabled' OR NOT EXISTS (
          SELECT 1 FROM telemetry_account_default WHERE owner_user_id=NEW.owner_user_id AND enabled=1
      )))
BEGIN
  DELETE FROM metric_rollup WHERE owner_user_id=NEW.owner_user_id AND bridge_id=NEW.bridge_id;
END;

CREATE TRIGGER IF NOT EXISTS account_telemetry_opt_out
AFTER UPDATE OF enabled ON telemetry_account_default
WHEN NEW.enabled = 0 AND OLD.enabled <> 0 BEGIN
  DELETE FROM metric_rollup WHERE owner_user_id=NEW.owner_user_id AND bridge_id IN (
    SELECT bridge_id FROM bridges WHERE owner_user_id=NEW.owner_user_id AND telemetry_enabled IN ('', 'inherit')
  );
END;

-- Uptime is an operational Hub fact and does not follow the telemetry gate.
CREATE TABLE IF NOT EXISTS bridge_uptime_transition (
  seq INTEGER PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  bridge_id TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  online INTEGER NOT NULL CHECK (online IN (0, 1))
);
CREATE INDEX IF NOT EXISTS bridge_uptime_history
  ON bridge_uptime_transition(owner_user_id, bridge_id, at_ms, seq);
CREATE TRIGGER IF NOT EXISTS bridge_uptime_status
AFTER UPDATE OF status ON bridges
WHEN (OLD.status = 'online') <> (NEW.status = 'online') BEGIN
  INSERT INTO bridge_uptime_transition(owner_user_id, bridge_id, at_ms, online)
  VALUES (NEW.owner_user_id, NEW.bridge_id, CAST(unixepoch('subsec') * 1000 AS INTEGER), NEW.status = 'online');
END;
CREATE TRIGGER IF NOT EXISTS bridge_uptime_initial
AFTER INSERT ON bridges
WHEN NEW.status = 'online' BEGIN
  INSERT INTO bridge_uptime_transition(owner_user_id, bridge_id, at_ms, online)
  VALUES (NEW.owner_user_id, NEW.bridge_id, CAST(unixepoch('subsec') * 1000 AS INTEGER), 1);
END;
INSERT INTO bridge_uptime_transition(owner_user_id, bridge_id, at_ms, online)
SELECT owner_user_id, bridge_id, CAST(unixepoch('subsec') * 1000 AS INTEGER), 1
FROM bridges b WHERE status = 'online'
  AND NOT EXISTS (SELECT 1 FROM bridge_uptime_transition t WHERE t.bridge_id=b.bridge_id);

COMMIT;
