-- Consumption and cost totals per instance (chain "Token usage accuracy review
-- vs t3code", REQ-USE-3/7). Added by the same exactly-once conditional UPDATE
-- as migration 197's totals (keyed by token_totals_last_run), so a replayed
-- final or a promoted stale snapshot counts once.
--
-- token_total_input_uncached .. token_total_reasoning: sums of each counted
--   run's `consumption` channels (reasoning is a subset of consumed output).
-- token_total_cost_usd_micros: sum of each counted run's cost (micro-USD).
-- token_cost_reported: bit set OR-ed over counted runs: 1 = estimated cost,
--   2 = provider-reported cost, 4 = some tokens could not be priced.
-- token_consumption_runs: counted runs that carried consumption.
-- token_total_legacy_tokens: context + output of counted runs WITHOUT
--   consumption (older bridges). No backfill of consumption: runs counted before
--   this migration become legacy runs here, so their old figure stays visible
--   and totals that include them are marked partial.
ALTER TABLE agent_instances ADD COLUMN token_total_input_uncached INTEGER;
ALTER TABLE agent_instances ADD COLUMN token_total_cache_read INTEGER;
ALTER TABLE agent_instances ADD COLUMN token_total_cache_write INTEGER;
ALTER TABLE agent_instances ADD COLUMN token_total_consumed_output INTEGER;
ALTER TABLE agent_instances ADD COLUMN token_total_reasoning INTEGER;
ALTER TABLE agent_instances ADD COLUMN token_total_cost_usd_micros INTEGER;
ALTER TABLE agent_instances ADD COLUMN token_cost_reported INTEGER;
ALTER TABLE agent_instances ADD COLUMN token_consumption_runs INTEGER;
ALTER TABLE agent_instances ADD COLUMN token_total_legacy_tokens INTEGER;
UPDATE agent_instances
SET token_total_legacy_tokens = COALESCE(token_total_context_tokens, 0) + COALESCE(token_total_output_tokens, 0)
WHERE token_totals_last_run IS NOT NULL;
