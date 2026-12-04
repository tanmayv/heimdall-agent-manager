-- Keep revoked history out of the pending-enrollment sweep's lookup.
CREATE INDEX IF NOT EXISTS bridge_tokens_live_scope ON bridge_tokens(scope) WHERE revoked_at = '';
