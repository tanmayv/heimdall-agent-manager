-- Per-owner budgets (design Q0 section 8.2): quotas are rows, not columns. A new
-- resource needs no migration; it is live with its built-in default and differs by
-- plan or account once rows name it. value_json per kind: rate {"rate","burst"},
-- concurrency and stock {"max"}, feature {"enabled"}; -1 = unlimited, 0 = none;
-- {"mode": "off|observe|enforce"} only in a '*' row. A row that names an undeclared
-- resource is ignored and counted (heimdall_budget_unknown_quota_total).
-- The six fixed entitlement columns move here in a later release (section 8.4, M1).
BEGIN IMMEDIATE;
-- What each plan includes. plan_id is a billing_plans.plan_id, or '*' for every
-- account on this Hub (also on a Hub without plan enforcement).
CREATE TABLE plan_quotas (
    plan_id    TEXT NOT NULL,
    resource   TEXT NOT NULL,
    value_json TEXT NOT NULL CHECK (json_valid(value_json) AND json_type(value_json) = 'object'),
    PRIMARY KEY (plan_id, resource)
);
-- An operator's agreement with one account. No row means "inherit from the plan".
CREATE TABLE account_quota_overrides (
    user_id    TEXT NOT NULL REFERENCES account_billing(user_id),
    resource   TEXT NOT NULL,
    value_json TEXT NOT NULL CHECK (json_valid(value_json) AND json_type(value_json) = 'object'),
    reason     TEXT NOT NULL DEFAULT '',
    updated_by TEXT NOT NULL DEFAULT '',
    updated_at TEXT NOT NULL,
    PRIMARY KEY (user_id, resource)
);
-- Proposed Free values (section 8.1, accepted 2026-12-02). Hobbyist equals the
-- built-in default and needs no rows. Rate resources ship in observe mode.
INSERT INTO plan_quotas (plan_id, resource, value_json) VALUES
    ('free', 'http.user.read',  '{"rate":20,"burst":100}'),
    ('free', 'http.user.write', '{"rate":10,"burst":30}'),
    ('free', 'http.agent',      '{"rate":30,"burst":100}'),
    ('free', 'http.bridge',     '{"rate":25,"burst":100}'),
    ('free', 'http.heavy',      '{"rate":1,"burst":5}'),
    ('free', 'http.inflight',   '{"max":16}'),
    ('free', 'http.tunnel',     '{"rate":50,"burst":200}'),
    ('free', 'ws.user',         '{"max":4}'),
    ('free', 'ws.tool',         '{"max":2}'),
    ('free', 'ws.lsp',          '{"max":4}'),
    ('free', 'ws.stream_view',  '{"max":4}'),
    ('free', 'ws.tunnel',       '{"max":16}'),
    ('free', 'relay.bytes',     '{"rate":8388608,"burst":16777216}'),
    ('free', 'tunnel.bytes',    '{"rate":4194304,"burst":8388608}');
COMMIT;
