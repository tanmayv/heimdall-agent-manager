CREATE TABLE IF NOT EXISTS knowledge_topics (
    topic_id TEXT NOT NULL PRIMARY KEY,
    owner_user_id TEXT NOT NULL,
    project_id TEXT NOT NULL DEFAULT '',
    template_id TEXT NOT NULL DEFAULT '',
    revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    key_tag TEXT NOT NULL,
    sealed_key TEXT NOT NULL,
    header TEXT NOT NULL,
    freshness TEXT NOT NULL DEFAULT '',
    sections_json TEXT NOT NULL DEFAULT '[]'
);
CREATE INDEX IF NOT EXISTS knowledge_topics_owner_page
    ON knowledge_topics(owner_user_id, topic_id);
CREATE UNIQUE INDEX IF NOT EXISTS knowledge_topics_namespace_key
    ON knowledge_topics(owner_user_id, project_id, template_id, key_tag);
