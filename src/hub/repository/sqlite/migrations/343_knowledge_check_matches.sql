-- REQ-TOPQ-4b: what a knowledge check found and how it was closed. matches is
-- a JSON array of "<topic_id>:<task_id>" ids; note is a sealed vault token.
ALTER TABLE chain_knowledge_checks ADD COLUMN matches TEXT NOT NULL DEFAULT '[]';
ALTER TABLE chain_knowledge_checks ADD COLUMN note TEXT NOT NULL DEFAULT '';
