-- Per-owner storage totals (design Q0 section 8.5). One row per user and storage
-- resource holds the bytes that user stores. Triggers on every counted table keep
-- the row exact in the same statement as the write, so no writer can skip it; the
-- hourly reconcile job recomputes the totals, repairs drift and counts it.
--
-- A missing row means "not yet counted": triggers only change existing rows. The
-- first artifact write of a user computes the total once (content_save_artifact_
-- counted) and the first reconcile pass fills in everyone else.
--
-- No foreign key to users: counting must never make a write fail. Rows of users
-- that no longer exist are harmless and never read.
--
-- Sizes are stored sizes (most user text arrives encrypted, about 4/3 of the
-- plaintext). The expressions here must match USAGE_*_SIZE in usage_repo_sqlite.odin;
-- test_account_usage_triggers_match_reconcile fails when they disagree, and
-- test_account_usage_every_counted_table_has_triggers fails when a table rebuild
-- drops them.
--
-- Counted: storage.artifacts = artifacts.size_bytes. storage.content = message,
-- channel message, task comment, memory, issue, issue comment and template text.
BEGIN IMMEDIATE;
CREATE TABLE account_usage (
    user_id       TEXT NOT NULL,
    resource      TEXT NOT NULL CHECK (resource IN ('storage.artifacts', 'storage.content')),
    used          INTEGER NOT NULL DEFAULT 0,
    reconciled_at TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (user_id, resource)
) WITHOUT ROWID;

-- storage.artifacts
CREATE TRIGGER account_usage_artifacts_ai AFTER INSERT ON artifacts BEGIN
    UPDATE account_usage SET used = used + NEW.size_bytes
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.artifacts';
END;
CREATE TRIGGER account_usage_artifacts_ad AFTER DELETE ON artifacts BEGIN
    UPDATE account_usage SET used = used - OLD.size_bytes
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.artifacts';
END;
CREATE TRIGGER account_usage_artifacts_au AFTER UPDATE OF owner_user_id, size_bytes ON artifacts
WHEN OLD.owner_user_id IS NOT NEW.owner_user_id OR OLD.size_bytes IS NOT NEW.size_bytes BEGIN
    UPDATE account_usage SET used = used - OLD.size_bytes
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.artifacts';
    UPDATE account_usage SET used = used + NEW.size_bytes
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.artifacts';
END;

-- storage.content: chat messages (body and metadata)
CREATE TRIGGER account_usage_chat_messages_ai AFTER INSERT ON chat_messages BEGIN
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.body AS BLOB)), 0) + COALESCE(length(CAST(NEW.metadata_json AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_chat_messages_ad AFTER DELETE ON chat_messages BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.body AS BLOB)), 0) - COALESCE(length(CAST(OLD.metadata_json AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_chat_messages_au AFTER UPDATE OF owner_user_id, body, metadata_json ON chat_messages BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.body AS BLOB)), 0) - COALESCE(length(CAST(OLD.metadata_json AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.body AS BLOB)), 0) + COALESCE(length(CAST(NEW.metadata_json AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;

-- storage.content: bot channel messages (the 30-day purge empties the body and
-- so lowers the total)
CREATE TRIGGER account_usage_channel_messages_ai AFTER INSERT ON channel_messages BEGIN
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.body AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_channel_messages_ad AFTER DELETE ON channel_messages BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.body AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_channel_messages_au AFTER UPDATE OF owner_user_id, body ON channel_messages BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.body AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.body AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;

-- storage.content: task comments
CREATE TRIGGER account_usage_task_comments_ai AFTER INSERT ON task_comments BEGIN
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.body AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_task_comments_ad AFTER DELETE ON task_comments BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.body AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_task_comments_au AFTER UPDATE OF owner_user_id, body ON task_comments BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.body AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.body AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;

-- storage.content: memories and skills
CREATE TRIGGER account_usage_memories_ai AFTER INSERT ON memories BEGIN
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.title AS BLOB)), 0) + COALESCE(length(CAST(NEW.description AS BLOB)), 0) + COALESCE(length(CAST(NEW.body AS BLOB)), 0) + COALESCE(length(CAST(NEW.evidence AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_memories_ad AFTER DELETE ON memories BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.title AS BLOB)), 0) - COALESCE(length(CAST(OLD.description AS BLOB)), 0) - COALESCE(length(CAST(OLD.body AS BLOB)), 0) - COALESCE(length(CAST(OLD.evidence AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_memories_au AFTER UPDATE OF owner_user_id, title, description, body, evidence ON memories BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.title AS BLOB)), 0) - COALESCE(length(CAST(OLD.description AS BLOB)), 0) - COALESCE(length(CAST(OLD.body AS BLOB)), 0) - COALESCE(length(CAST(OLD.evidence AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.title AS BLOB)), 0) + COALESCE(length(CAST(NEW.description AS BLOB)), 0) + COALESCE(length(CAST(NEW.body AS BLOB)), 0) + COALESCE(length(CAST(NEW.evidence AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;

-- storage.content: issues
CREATE TRIGGER account_usage_issues_ai AFTER INSERT ON issues BEGIN
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.title AS BLOB)), 0) + COALESCE(length(CAST(NEW.description AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_issues_ad AFTER DELETE ON issues BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.title AS BLOB)), 0) - COALESCE(length(CAST(OLD.description AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_issues_au AFTER UPDATE OF owner_user_id, title, description ON issues BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.title AS BLOB)), 0) - COALESCE(length(CAST(OLD.description AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.title AS BLOB)), 0) + COALESCE(length(CAST(NEW.description AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;

-- storage.content: issue comments
CREATE TRIGGER account_usage_issue_comments_ai AFTER INSERT ON issue_comments BEGIN
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.body AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_issue_comments_ad AFTER DELETE ON issue_comments BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.body AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_issue_comments_au AFTER UPDATE OF owner_user_id, body ON issue_comments BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.body AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.body AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;

-- storage.content: templates
CREATE TRIGGER account_usage_templates_ai AFTER INSERT ON templates BEGIN
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.name AS BLOB)), 0) + COALESCE(length(CAST(NEW.description AS BLOB)), 0) + COALESCE(length(CAST(NEW.persona AS BLOB)), 0) + COALESCE(length(CAST(NEW.instructions AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_templates_ad AFTER DELETE ON templates BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.name AS BLOB)), 0) - COALESCE(length(CAST(OLD.description AS BLOB)), 0) - COALESCE(length(CAST(OLD.persona AS BLOB)), 0) - COALESCE(length(CAST(OLD.instructions AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
END;
CREATE TRIGGER account_usage_templates_au AFTER UPDATE OF owner_user_id, name, description, persona, instructions ON templates BEGIN
    UPDATE account_usage SET used = used - COALESCE(length(CAST(OLD.name AS BLOB)), 0) - COALESCE(length(CAST(OLD.description AS BLOB)), 0) - COALESCE(length(CAST(OLD.persona AS BLOB)), 0) - COALESCE(length(CAST(OLD.instructions AS BLOB)), 0)
        WHERE user_id = OLD.owner_user_id AND resource = 'storage.content';
    UPDATE account_usage SET used = used + COALESCE(length(CAST(NEW.name AS BLOB)), 0) + COALESCE(length(CAST(NEW.description AS BLOB)), 0) + COALESCE(length(CAST(NEW.persona AS BLOB)), 0) + COALESCE(length(CAST(NEW.instructions AS BLOB)), 0)
        WHERE user_id = NEW.owner_user_id AND resource = 'storage.content';
END;

-- Proposed storage values (section 8.5). The built-in values (5 GiB artifacts,
-- 1 GiB content) apply to a Hub without plan limits; Hobbyist differs from them
-- here, so it has rows too. Both resources ship in observe mode (decision 12);
-- an operator enforces storage.artifacts after reading the first reconcile totals.
INSERT INTO plan_quotas (plan_id, resource, value_json) VALUES
    ('free',     'storage.artifacts', '{"max":1073741824}'),
    ('free',     'storage.content',   '{"max":262144000}'),
    ('hobbyist', 'storage.artifacts', '{"max":10737418240}'),
    ('hobbyist', 'storage.content',   '{"max":2147483648}');
COMMIT;
