-- Append-only audit of MCP grant revocations: one row per revoked grant
-- (Settings disconnect, or a superseded same-client grant after its
-- replacement's first token exchange). Public metadata only, the same shape as
-- mcp_records; no credentials, consent or wraps. Independent of grant mode, so
-- hosted and device grants are audited identically.
CREATE TABLE mcp_grant_revocations (
    kind TEXT NOT NULL CHECK (kind = 'revocation'),
    id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    metadata_json TEXT NOT NULL,
    PRIMARY KEY (kind, id)
);
CREATE INDEX mcp_grant_revocations_owner ON mcp_grant_revocations(kind, owner_user_id);
