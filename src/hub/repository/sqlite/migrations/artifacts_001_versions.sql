-- artifacts_001_versions: immutable artifact versions under a stable art_ id
-- (REQ-ART-V1..V6, docs/plans/artifact-versioning-annotations.md).
--
-- Storage layout (content_repo_versions.odin):
--   * artifacts keeps the HEAD payload in artifacts.content exactly as before,
--     so every existing reader (show/content/download/MCP/search) is unchanged.
--     current_version / version_count describe the history; content_hash is the
--     server-computed SHA-256 of the stored head bytes ('' until first needed).
--   * artifact_versions holds one immutable metadata row per version (no
--     payload). A version is served from the head when it IS the current
--     version or its content_hash equals the head's; otherwise from
--     artifact_blobs.
--   * artifact_blobs is content-addressed per owner: (owner_user_id,
--     content_hash) is stored once however many versions (of any artifact)
--     reference it, and only while some version needs it outside the head.
--
-- Storage quota: storage.artifacts = SUM(artifacts.size_bytes) +
-- SUM(artifact_blobs.size_bytes) (USAGE_COUNTED_TABLES). The triggers below
-- keep account_usage exact for artifact_blobs like budgets_002 does for
-- artifacts. Backfill writes no blobs, so existing totals do not move.
BEGIN IMMEDIATE;

ALTER TABLE artifacts ADD COLUMN current_version INTEGER NOT NULL DEFAULT 1;
ALTER TABLE artifacts ADD COLUMN version_count INTEGER NOT NULL DEFAULT 1;
ALTER TABLE artifacts ADD COLUMN content_hash TEXT NOT NULL DEFAULT '';

CREATE TABLE artifact_versions (
    artifact_id        TEXT NOT NULL,
    version_no         INTEGER NOT NULL CHECK (version_no >= 1),
    owner_user_id      TEXT NOT NULL,
    size_bytes         INTEGER NOT NULL DEFAULT 0,
    sha256             TEXT NOT NULL DEFAULT '', -- client-declared digest (as artifacts.sha256)
    content_hash       TEXT NOT NULL DEFAULT '', -- server SHA-256 of the stored bytes
    mime               TEXT NOT NULL DEFAULT '',
    content_type       TEXT NOT NULL DEFAULT '',
    ext                TEXT NOT NULL DEFAULT '',
    change_summary     TEXT NOT NULL DEFAULT '', -- vault-sealed by the client
    author_kind        TEXT NOT NULL DEFAULT '',
    author_id          TEXT NOT NULL DEFAULT '',
    author_instance_id TEXT NOT NULL DEFAULT '',
    rollback_of        INTEGER NOT NULL DEFAULT 0, -- source version of a rollback, 0 otherwise
    created_at         TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (artifact_id, version_no)
) WITHOUT ROWID;
CREATE INDEX artifact_versions_owner_hash ON artifact_versions (owner_user_id, content_hash);

CREATE TABLE artifact_blobs (
    owner_user_id TEXT NOT NULL,
    content_hash  TEXT NOT NULL,
    size_bytes    INTEGER NOT NULL DEFAULT 0,
    content       TEXT NOT NULL DEFAULT '',
    created_at    TEXT NOT NULL DEFAULT ''
);

-- Backfill: every existing artifact is version 1, served from its head row.
INSERT OR IGNORE INTO artifact_versions (artifact_id, version_no, owner_user_id, size_bytes, sha256,
    content_hash, mime, content_type, ext, change_summary, author_kind, author_id, author_instance_id,
    rollback_of, created_at)
SELECT artifact_id, 1, owner_user_id, size_bytes, COALESCE(sha256, ''), '', COALESCE(mime, ''),
    COALESCE(content_type, ''), COALESCE(ext, ''), '',
    CASE WHEN COALESCE(agent_instance_id, '') <> '' THEN 'agent' ELSE 'user' END,
    CASE WHEN COALESCE(agent_id, '') <> '' THEN agent_id ELSE owner_user_id END,
    COALESCE(agent_instance_id, ''), 0, COALESCE(created_at, '')
FROM artifacts;

-- Every artifact created from now on (any writer) starts with version 1.
CREATE TRIGGER artifact_versions_seed AFTER INSERT ON artifacts BEGIN
    INSERT OR IGNORE INTO artifact_versions (artifact_id, version_no, owner_user_id, size_bytes, sha256,
        content_hash, mime, content_type, ext, change_summary, author_kind, author_id, author_instance_id,
        rollback_of, created_at)
    VALUES (NEW.artifact_id, 1, NEW.owner_user_id, NEW.size_bytes, COALESCE(NEW.sha256, ''),
        COALESCE(NEW.content_hash, ''), COALESCE(NEW.mime, ''), COALESCE(NEW.content_type, ''),
        COALESCE(NEW.ext, ''), '',
        CASE WHEN COALESCE(NEW.agent_instance_id, '') <> '' THEN 'agent' ELSE 'user' END,
        CASE WHEN COALESCE(NEW.agent_id, '') <> '' THEN NEW.agent_id ELSE NEW.owner_user_id END,
        COALESCE(NEW.agent_instance_id, ''), 0, NEW.created_at);
END;

-- A hard-deleted artifact takes its history with it.
CREATE TRIGGER artifact_versions_cascade AFTER DELETE ON artifacts BEGIN
    DELETE FROM artifact_versions WHERE artifact_id = OLD.artifact_id;
END;

-- A blob lives only while some version needs it outside its artifact's head.
CREATE TRIGGER artifact_blobs_gc AFTER DELETE ON artifact_versions WHEN OLD.content_hash <> '' BEGIN
    DELETE FROM artifact_blobs
     WHERE owner_user_id = OLD.owner_user_id AND content_hash = OLD.content_hash
       AND NOT EXISTS (
           SELECT 1 FROM artifact_versions v JOIN artifacts a ON a.artifact_id = v.artifact_id
            WHERE v.owner_user_id = OLD.owner_user_id AND v.content_hash = OLD.content_hash
              AND v.version_no <> a.current_version AND a.content_hash <> v.content_hash);
END;

-- storage.artifacts: artifact_blobs (same shape as budgets_002 for artifacts).
CREATE TRIGGER account_usage_artifact_blobs_ai AFTER INSERT ON artifact_blobs BEGIN
    UPDATE account_usage SET used = used + NEW.size_bytes
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.artifacts';
END;
CREATE TRIGGER account_usage_artifact_blobs_ad AFTER DELETE ON artifact_blobs BEGIN
    UPDATE account_usage SET used = used - OLD.size_bytes
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.artifacts';
END;
CREATE TRIGGER account_usage_artifact_blobs_au AFTER UPDATE OF owner_user_id, size_bytes ON artifact_blobs
WHEN OLD.owner_user_id IS NOT NEW.owner_user_id OR OLD.size_bytes IS NOT NEW.size_bytes BEGIN
    UPDATE account_usage SET used = used - OLD.size_bytes
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.artifacts';
    UPDATE account_usage SET used = used + NEW.size_bytes
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.artifacts';
END;

-- Last statement: its presence proves the migration committed (crash repair
-- in run_migrations).
CREATE UNIQUE INDEX artifact_blobs_owner_hash ON artifact_blobs (owner_user_id, content_hash);
COMMIT;
