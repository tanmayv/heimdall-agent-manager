-- A cursor freezes which revisions can enter the ordered list. A card changed
-- (including snoozed) within the same clock second cannot move after a cursor
-- and appear a second time. Existing cards all belong to revision zero.
ALTER TABLE cards ADD COLUMN attention_revision INTEGER NOT NULL DEFAULT 0;

CREATE TABLE attention_card_revisions (
    owner_user_id TEXT PRIMARY KEY,
    revision INTEGER NOT NULL
);

CREATE TRIGGER cards_attention_revision_insert
AFTER INSERT ON cards
WHEN NEW.kind IN ('task', 'message', 'memory')
BEGIN
    INSERT INTO attention_card_revisions (owner_user_id, revision) VALUES (NEW.owner_user_id, 1)
      ON CONFLICT(owner_user_id) DO UPDATE SET revision = revision + 1;
    UPDATE cards SET attention_revision = (SELECT revision FROM attention_card_revisions WHERE owner_user_id = NEW.owner_user_id)
      WHERE card_id = NEW.card_id;
END;

CREATE TRIGGER cards_attention_revision_update
AFTER UPDATE ON cards
WHEN NEW.kind IN ('task', 'message', 'memory') AND NEW.attention_revision = OLD.attention_revision
BEGIN
    INSERT INTO attention_card_revisions (owner_user_id, revision) VALUES (NEW.owner_user_id, 1)
      ON CONFLICT(owner_user_id) DO UPDATE SET revision = revision + 1;
    UPDATE cards SET attention_revision = (SELECT revision FROM attention_card_revisions WHERE owner_user_id = NEW.owner_user_id)
      WHERE card_id = NEW.card_id;
END;
