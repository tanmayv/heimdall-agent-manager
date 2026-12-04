CREATE TABLE IF NOT EXISTS knowledge_topics (
    topic_id TEXT NOT NULL PRIMARY KEY,
    owner_user_id TEXT NOT NULL,
    project_id TEXT NOT NULL DEFAULT '',
    template_id TEXT NOT NULL DEFAULT '',
    revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
    header TEXT NOT NULL,
    sections_json TEXT NOT NULL DEFAULT '[]'
);
CREATE INDEX IF NOT EXISTS knowledge_topics_owner_page
    ON knowledge_topics(owner_user_id, topic_id);
CREATE INDEX IF NOT EXISTS knowledge_topics_namespace
    ON knowledge_topics(owner_user_id, project_id, template_id);
