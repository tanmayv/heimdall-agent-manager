-- A project's own coordinator, named by its home chain: the chain whose
-- conversation is the project's main chat. The coordinator instance is read from
-- that chain, so a handover of the chain's coordinator needs no write here.
ALTER TABLE projects ADD COLUMN coordinator_chain_id TEXT NOT NULL DEFAULT '';
