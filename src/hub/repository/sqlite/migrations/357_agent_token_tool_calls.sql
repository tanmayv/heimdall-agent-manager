-- Tool-call count per instance (chain "Token usage accuracy review vs t3code").
-- token_total_tool_calls sums each counted run's tool_calls (the bridge counts
-- one per tool.end) through the same exactly-once conditional UPDATE as the
-- other token_total_* columns (keyed by token_totals_last_run), so a replayed
-- final or a promoted stale snapshot counts once. No backfill: runs counted
-- before this migration add 0.
ALTER TABLE agent_instances ADD COLUMN token_total_tool_calls INTEGER;
