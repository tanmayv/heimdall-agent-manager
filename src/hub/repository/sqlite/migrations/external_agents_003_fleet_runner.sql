-- Fleet runner (docs/plans/external-agents.md 12.7 R1). runner 'external'
-- marks an agent that works in this chain only as an external agent: the
-- matcher never launches or wakes a Bridge instance for the row, and only an
-- external instance may take its work. 'bridge' keeps today's behaviour.
ALTER TABLE task_chain_fleets ADD COLUMN runner TEXT NOT NULL DEFAULT 'bridge' CHECK (runner IN ('bridge', 'external'));
