-- Hobbyist includes three bridges (2027-01-02), up from two (103_plan_enforcement.sql).
-- Data only: raise the plan row, then the stored max_bridges snapshot of accounts
-- whose EFFECTIVE plan is Hobbyist, using the same formula (and the same 'now'
-- format) as cloud_bridge_001_hobbyist.sql and billing_refresh_parameters: active,
-- trialing or custom status, or past_due inside grace. Accounts with an
-- override_max_bridges keep it; Free, other plans and lapsed accounts are untouched.
-- Reads derive the limit from billing_plans, so the snapshot only mirrors them.
-- Bridges the old limit turned off come back through the startup/reaper plan sweep.
-- Idempotent: a re-run after a crash before the ledger row writes the same values.
BEGIN IMMEDIATE;
UPDATE billing_plans SET max_bridges = 3 WHERE plan_id = 'hobbyist';
UPDATE account_entitlements SET max_bridges = (SELECT p.max_bridges FROM billing_plans p WHERE p.plan_id = 'hobbyist')
WHERE override_max_bridges IS NULL AND user_id IN (
    SELECT b.user_id FROM account_billing b
    WHERE b.plan_id = 'hobbyist'
        AND (b.status IN ('active', 'trialing', 'custom')
            OR (b.status = 'past_due' AND b.grace_until > strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))));
COMMIT;
