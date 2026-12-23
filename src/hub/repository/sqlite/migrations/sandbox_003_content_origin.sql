-- Sandboxed agents (docs/specs/sandboxed-agents.md, M1.9): provenance of content
-- an agent wrote. The hub stamps 'sandbox' when the writing instance's CURRENT
-- generation was launched sandboxed (agent_instance_launch_modes); '' means
-- written on the host or by a person, and is what every existing row reads as.
-- (chat_messages.origin, migration 271, is the unrelated inbound channel.)
ALTER TABLE chat_messages ADD COLUMN content_origin TEXT NOT NULL DEFAULT '' CHECK(content_origin IN ('', 'sandbox'));
ALTER TABLE task_comments ADD COLUMN content_origin TEXT NOT NULL DEFAULT '' CHECK(content_origin IN ('', 'sandbox'));
ALTER TABLE task_events ADD COLUMN content_origin TEXT NOT NULL DEFAULT '' CHECK(content_origin IN ('', 'sandbox'));
