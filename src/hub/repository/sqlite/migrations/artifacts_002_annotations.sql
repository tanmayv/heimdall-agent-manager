-- artifacts_002_annotations: anchored comment threads, replies and @mentions
-- on versioned artifacts (REQ-ART-C1..C4, docs/plans/artifact-versioning-annotations.md).
--
-- Vault boundary: artifact_comments.body and the quote fields inside
-- anchor_json (text_quote / prefix / suffix) are vault-sealed by the client and
-- opaque to the Hub. anchor_kind, numeric coordinates, page_path, selector,
-- version numbers, status and the mention routing ids are plaintext.
--
-- Every row carries owner_user_id; every repository read filters on it, so a
-- thread is never visible across owners even if an id leaks.
BEGIN IMMEDIATE;

CREATE TABLE artifact_comment_threads (
    thread_id              TEXT PRIMARY KEY,                -- ath_...
    artifact_id            TEXT NOT NULL,
    owner_user_id          TEXT NOT NULL,
    artifact_version       INTEGER NOT NULL CHECK (artifact_version >= 1),
    status                 TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved')),
    anchor_kind            TEXT NOT NULL DEFAULT 'general'
                           CHECK (anchor_kind IN ('general', 'text', 'image_bbox', 'video_bbox', 'html_node')),
    anchor_json            TEXT NOT NULL DEFAULT '{}',
    resolved_in_version    INTEGER NOT NULL DEFAULT 0,
    resolved_by            TEXT NOT NULL DEFAULT '',
    resolved_at            TEXT NOT NULL DEFAULT '',
    created_by_kind        TEXT NOT NULL DEFAULT '',
    created_by_id          TEXT NOT NULL DEFAULT '',
    created_by_instance_id TEXT NOT NULL DEFAULT '',
    batch_id               TEXT NOT NULL DEFAULT '',        -- review batch (arb_...) or ''
    created_at             TEXT NOT NULL,
    updated_at             TEXT NOT NULL
);
CREATE INDEX artifact_comment_threads_artifact_status_version
    ON artifact_comment_threads (artifact_id, status, artifact_version);
CREATE INDEX artifact_comment_threads_owner
    ON artifact_comment_threads (owner_user_id, artifact_id, created_at);

CREATE TABLE artifact_comments (
    comment_id         TEXT PRIMARY KEY,                    -- acmt_...
    thread_id          TEXT NOT NULL REFERENCES artifact_comment_threads (thread_id) ON DELETE CASCADE,
    artifact_id        TEXT NOT NULL,
    owner_user_id      TEXT NOT NULL,
    artifact_version   INTEGER NOT NULL CHECK (artifact_version >= 1),
    body               TEXT NOT NULL DEFAULT '',            -- vault-sealed by the client
    author_kind        TEXT NOT NULL DEFAULT '',
    author_id          TEXT NOT NULL DEFAULT '',
    author_instance_id TEXT NOT NULL DEFAULT '',
    batch_id           TEXT NOT NULL DEFAULT '',
    created_at         TEXT NOT NULL,
    updated_at         TEXT NOT NULL
);
CREATE INDEX artifact_comments_thread ON artifact_comments (thread_id, created_at, comment_id);
CREATE INDEX artifact_comments_artifact_version ON artifact_comments (artifact_id, artifact_version);

CREATE TABLE artifact_comment_mentions (
    comment_id    TEXT NOT NULL REFERENCES artifact_comments (comment_id) ON DELETE CASCADE,
    thread_id     TEXT NOT NULL,
    artifact_id   TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    mention_kind  TEXT NOT NULL CHECK (mention_kind IN ('instance', 'agent', 'user')),
    mention_id    TEXT NOT NULL,
    created_at    TEXT NOT NULL,
    PRIMARY KEY (comment_id, mention_kind, mention_id)
);
CREATE INDEX artifact_comment_mentions_target
    ON artifact_comment_mentions (owner_user_id, mention_kind, mention_id, created_at);

-- A hard-deleted artifact takes its threads with it (comments and mentions
-- cascade). Soft-deleted artifacts keep them; every read requires a live artifact.
CREATE TRIGGER artifact_comment_threads_artifact_gone AFTER DELETE ON artifacts BEGIN
    DELETE FROM artifact_comment_threads WHERE artifact_id = OLD.artifact_id;
END;

COMMIT;
