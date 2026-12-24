-- The cloud (remote) bridge is a Hobbyist feature (2026-12-23): every plan but
-- free includes it; an operator can grant or deny it per account with
-- override_cloud_bridge_enabled (NULL = plan value, 0/1 = explicit).
-- Atomic before its ledger row; the last column proves completion on restart.
BEGIN IMMEDIATE;
ALTER TABLE billing_plans ADD COLUMN cloud_bridge_enabled INTEGER NOT NULL DEFAULT 0 CHECK (cloud_bridge_enabled IN (0, 1));
UPDATE billing_plans SET cloud_bridge_enabled = 1 WHERE plan_id != 'free';
ALTER TABLE account_entitlements ADD COLUMN cloud_bridge_enabled INTEGER NOT NULL DEFAULT 0 CHECK (cloud_bridge_enabled IN (0, 1));
UPDATE account_entitlements SET cloud_bridge_enabled = COALESCE((SELECT p.cloud_bridge_enabled FROM account_billing b JOIN billing_plans p ON p.plan_id = CASE WHEN b.status IN ('active', 'trialing', 'custom') OR (b.status = 'past_due' AND b.grace_until > strftime('%Y-%m-%dT%H:%M:%fZ', 'now')) THEN b.plan_id ELSE 'free' END WHERE b.user_id = account_entitlements.user_id), 0);
DROP TRIGGER users_billing_defaults;
CREATE TRIGGER users_billing_defaults AFTER INSERT ON users BEGIN
    INSERT INTO account_billing (user_id, created_at, updated_at)
        VALUES (NEW.user_id, NEW.created_at, NEW.updated_at);
    INSERT INTO account_entitlements (user_id, max_bridges, terminal_streaming_enabled, terminal_input_enabled, max_concurrent_streams, shells_enabled, whatsapp_enabled, cloud_bridge_enabled, updated_at)
        SELECT NEW.user_id, max_bridges, terminal_streaming_enabled, terminal_input_enabled, max_concurrent_streams, shells_enabled, whatsapp_enabled, cloud_bridge_enabled, NEW.updated_at
        FROM billing_plans WHERE plan_id = 'free';
END;
ALTER TABLE account_entitlements ADD COLUMN override_cloud_bridge_enabled INTEGER CHECK (override_cloud_bridge_enabled IN (0, 1));
COMMIT;
