-- Automation delivery alerts (kind 'automation', F3) join the revision fence
-- of the other persisted attention cards, so a page cursor and the changes
-- feed see an alert that opens or resolves mid-traversal.
DROP TRIGGER cards_attention_revision_insert;
DROP TRIGGER cards_attention_revision_update;

CREATE TRIGGER cards_attention_revision_insert
AFTER INSERT ON cards
WHEN NEW.kind IN ('task', 'message', 'memory', 'approval', 'automation')
BEGIN
    INSERT INTO attention_card_revisions (owner_user_id, revision) VALUES (NEW.owner_user_id, 1)
      ON CONFLICT(owner_user_id) DO UPDATE SET revision = revision + 1;
    UPDATE cards SET attention_revision = (SELECT revision FROM attention_card_revisions WHERE owner_user_id = NEW.owner_user_id)
      WHERE card_id = NEW.card_id;
END;

CREATE TRIGGER cards_attention_revision_update
AFTER UPDATE ON cards
WHEN NEW.kind IN ('task', 'message', 'memory', 'approval', 'automation') AND NEW.attention_revision = OLD.attention_revision
BEGIN
    INSERT INTO attention_card_revisions (owner_user_id, revision) VALUES (NEW.owner_user_id, 1)
      ON CONFLICT(owner_user_id) DO UPDATE SET revision = revision + 1;
    UPDATE cards SET attention_revision = (SELECT revision FROM attention_card_revisions WHERE owner_user_id = NEW.owner_user_id)
      WHERE card_id = NEW.card_id;
END;
