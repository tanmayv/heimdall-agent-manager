package sqlite

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// T3r: latest token snapshot + lifetime totals on agent_instances (migration 197),
// plus consumption/cost totals (migration 353).

@(private = "file")
tok_repo_setup :: proc(t: ^testing.T, conn: ^Conn, impl: ^Agent_Repo_SQLite) -> (iface.Agent_Repository, bool) {
	opened, ok := tmpl_clone_migrated(t)
	conn^ = opened
	if !ok do return {}, false
	repo := new_agent_repository(impl, conn)
	_, stored, err := iface.agent_save_instance(&repo, domain.Agent_Instance{agent_instance_id = "inst_tok", owner_user_id = "owner", agent_id = "agent", bridge_id = "brg_tok", provider = "claude", model = "opus", runtime_status = "running", run_count = 2, created_at = "2026-11-02T10:00:00Z", updated_at = "2026-11-02T10:00:00Z"})
	testing.expect(t, stored, err.message)
	return repo, stored
}

@(private = "file")
tok_repo_get :: proc(t: ^testing.T, repo: ^iface.Agent_Repository) -> domain.Agent_Instance {
	inst, found, err := iface.agent_get_instance(repo, "inst_tok")
	testing.expect(t, found, err.message)
	return inst
}

@(test)
test_token_usage_snapshot_persist_absent_and_bridge_scoped :: proc(t: ^testing.T) {
	conn: Conn; impl: Agent_Repo_SQLite
	repo, ok := tok_repo_setup(t, &conn, &impl)
	defer close(&conn)
	if !ok do return

	inst := tok_repo_get(t, &repo)
	testing.expect_value(t, inst.token_usage_json, "")
	testing.expect(t, !inst.has_token_totals, "no totals before any run is counted")
	domain.agent_instance_destroy(&inst)

	snap := `{"tool_calls":3,"est_tokens_total":900,"context_tokens":50000,"context_window":200000,"window_source":"config","context_pct":25,"run_count":2,"compactions":0,"updated_at_ms":1}`
	saved, err := iface.agent_update_token_usage(&repo, "inst_tok", "brg_other", snap, "2026-11-02T10:01:00Z")
	testing.expect(t, !saved && err.code == .None, "another bridge cannot write the snapshot")
	saved, err = iface.agent_update_token_usage(&repo, "inst_tok", "brg_tok", snap, "2026-11-02T10:01:00Z")
	testing.expect(t, saved, err.message)
	saved, _ = iface.agent_update_token_usage(&repo, "inst_tok", "brg_tok", snap, "2026-11-02T10:02:00Z")
	testing.expect(t, !saved, "an unchanged snapshot is not rewritten")

	inst = tok_repo_get(t, &repo)
	testing.expect_value(t, inst.token_usage_json, snap)
	testing.expect_value(t, inst.token_usage_updated_at, "2026-11-02T10:01:00Z")
	// A normal instance save never clobbers the token columns.
	delete(inst.runtime_status); inst.runtime_status = strings.clone("idle")
	_, stored, serr := iface.agent_save_instance(&repo, inst)
	testing.expect(t, stored, serr.message)
	domain.agent_instance_destroy(&inst)
	inst = tok_repo_get(t, &repo)
	testing.expect_value(t, inst.token_usage_json, snap)
	testing.expect_value(t, inst.runtime_status, "idle")
	domain.agent_instance_destroy(&inst)
}

@(test)
test_token_totals_added_once_per_run :: proc(t: ^testing.T) {
	conn: Conn; impl: Agent_Repo_SQLite
	repo, ok := tok_repo_setup(t, &conn, &impl)
	defer close(&conn)
	if !ok do return

	added, err := iface.agent_add_token_totals(&repo, "inst_tok", "brg_tok", 1, domain.Agent_Token_Run_Totals{context_tokens = 120_000, est_tool_tokens = 3_000, output_tokens = 800, tool_calls = 42})
	testing.expect(t, added, err.message)
	// The bridge repeats the final on later frames / a stop retry: no double count.
	added, _ = iface.agent_add_token_totals(&repo, "inst_tok", "brg_tok", 1, domain.Agent_Token_Run_Totals{context_tokens = 120_000, est_tool_tokens = 3_000, output_tokens = 800, tool_calls = 42})
	testing.expect(t, !added, "a retried final for a counted run is a no-op")
	added, _ = iface.agent_add_token_totals(&repo, "inst_tok", "brg_other", 2, domain.Agent_Token_Run_Totals{context_tokens = 1, est_tool_tokens = 1, output_tokens = 1})
	testing.expect(t, !added, "another bridge cannot add totals")
	added, _ = iface.agent_add_token_totals(&repo, "inst_tok", "brg_tok", 3, domain.Agent_Token_Run_Totals{context_tokens = 1, est_tool_tokens = 1, output_tokens = 1})
	testing.expect(t, !added, "a run beyond the instance's run_count is refused")
	added, _ = iface.agent_add_token_totals(&repo, "inst_tok", "brg_tok", 0, domain.Agent_Token_Run_Totals{context_tokens = 1, est_tool_tokens = 1, output_tokens = 1})
	testing.expect(t, !added, "run 0 (unknown generation) is never counted")

	inst := tok_repo_get(t, &repo)
	testing.expect(t, inst.has_token_totals)
	testing.expect_value(t, inst.token_runs_counted, 1)
	testing.expect_value(t, inst.token_totals_last_run, 1)
	domain.agent_instance_destroy(&inst)

	added, err = iface.agent_add_token_totals(&repo, "inst_tok", "brg_tok", 2, domain.Agent_Token_Run_Totals{context_tokens = 30_000, est_tool_tokens = 500, output_tokens = 200, tool_calls = 8})
	testing.expect(t, added, err.message)
	added, _ = iface.agent_add_token_totals(&repo, "inst_tok", "brg_tok", 1, domain.Agent_Token_Run_Totals{context_tokens = 999, est_tool_tokens = 999, output_tokens = 999, tool_calls = 999})
	testing.expect(t, !added, "an older run arriving late is a no-op")

	inst = tok_repo_get(t, &repo)
	testing.expect_value(t, inst.token_total_context_tokens, 150_000)
	testing.expect_value(t, inst.token_total_est_tool_tokens, 3_500)
	testing.expect_value(t, inst.token_total_output_tokens, 1_000)
	testing.expect_value(t, inst.token_total_tool_calls, i64(50))
	testing.expect_value(t, inst.token_runs_counted, 2)
	testing.expect_value(t, inst.token_totals_last_run, 2)
	testing.expect_value(t, domain.chain_token_instance_from(inst).counted.tool_calls, i64(50))
	totals := domain.agent_token_totals_json(inst, context.temp_allocator)
	testing.expect_value(t, totals, `{"total_context_tokens":150000,"total_est_tool_tokens":3500,"total_output_tokens":1000,"total_tool_calls":50,"runs_counted":2,"last_run_counted":2}`)
	domain.agent_instance_destroy(&inst)
}

// Migration 353: a run's consumption and cost ride on the same exactly-once
// UPDATE; a run without consumption adds its context + output to the legacy
// figure instead. Replays add nothing.
@(test)
test_token_consumption_totals_added_once_per_run :: proc(t: ^testing.T) {
	conn: Conn; impl: Agent_Repo_SQLite
	repo, ok := tok_repo_setup(t, &conn, &impl)
	defer close(&conn)
	if !ok do return

	inst := tok_repo_get(t, &repo)
	testing.expect_value(t, inst.token_consumption_runs, 0)
	testing.expect_value(t, inst.token_total_legacy_tokens, i64(0))
	domain.agent_instance_destroy(&inst)

	// Run 1: older bridge, no consumption -> legacy context + output.
	added, err := iface.agent_add_token_totals(&repo, "inst_tok", "brg_tok", 1, domain.Agent_Token_Run_Totals{context_tokens = 40_000, est_tool_tokens = 10, output_tokens = 600})
	testing.expect(t, added, err.message)
	// Run 2: consumption with an estimated, partly unpriced cost.
	run2 := domain.Agent_Token_Run_Totals{context_tokens = 50_000, output_tokens = 900, has_consumption = true,
		consumption = domain.Agent_Token_Consumption{input = 1_000, cache_read = 45_000, cache_write = 4_000, output = 900, reasoning = 300, requests = 6, cost_usd_micros = 77_000, cost_source = "estimate", priced_all = false}}
	added, err = iface.agent_add_token_totals(&repo, "inst_tok", "brg_tok", 2, run2)
	testing.expect(t, added, err.message)
	added, _ = iface.agent_add_token_totals(&repo, "inst_tok", "brg_tok", 2, run2)
	testing.expect(t, !added, "a replayed final with consumption counts once")

	inst = tok_repo_get(t, &repo)
	testing.expect_value(t, inst.token_runs_counted, 2)
	testing.expect_value(t, inst.token_consumption_runs, 1)
	testing.expect_value(t, inst.token_total_legacy_tokens, i64(40_600))
	testing.expect_value(t, inst.token_total_input_uncached, i64(1_000))
	testing.expect_value(t, inst.token_total_cache_read, i64(45_000))
	testing.expect_value(t, inst.token_total_cache_write, i64(4_000))
	testing.expect_value(t, inst.token_total_consumed_output, i64(900))
	testing.expect_value(t, inst.token_total_reasoning, i64(300))
	testing.expect_value(t, inst.token_total_cost_usd_micros, i64(77_000))
	testing.expect_value(t, inst.token_cost_reported, domain.AGENT_TOKEN_COST_ESTIMATE | domain.AGENT_TOKEN_COST_UNPRICED)
	// The old columns keep their meaning for every run.
	testing.expect_value(t, inst.token_total_context_tokens, i64(90_000))
	testing.expect_value(t, inst.token_total_output_tokens, i64(1_500))
	figures := domain.chain_token_instance_from(inst).counted
	testing.expect_value(t, domain.chain_token_figures_total(figures), i64(40_600 + 50_900))
	testing.expect(t, domain.chain_token_figures_partial(figures))
	domain.agent_instance_destroy(&inst)
}

// Rows counted before migration 353 become legacy: the migration copies their
// context + output into token_total_legacy_tokens, so the chain total keeps
// showing their old figure (partial) instead of dropping to zero.
@(test)
test_token_consumption_migration_marks_old_totals_legacy :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, merr := run_migrations(&conn, stop_before = "353_agent_token_consumption.sql")
	if !testing.expect(t, migrated, merr.message) do return
	seed := "INSERT INTO agent_instances (agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, runtime_status, run_count, created_at, updated_at, kind, token_total_context_tokens, token_total_est_tool_tokens, token_total_output_tokens, token_runs_counted, token_totals_last_run) VALUES ('inst_old', 'owner', 'agent', 'brg', 'old', 'claude', 'opus', 'stopped', 3, '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', 'agent', 100000, 50, 2000, 3, 3), ('inst_none', 'owner', 'agent', 'brg', 'none', 'claude', 'opus', 'stopped', 1, '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', 'agent', NULL, NULL, NULL, NULL, NULL);"
	testing.expect(t, exec(&conn, seed), "seed pre-353 rows")
	migrated, merr = run_migrations(&conn)
	if !testing.expect(t, migrated, merr.message) do return
	embedded := migration_sql("353_agent_token_consumption.sql", "")
	disk := migration_sql("353_agent_token_consumption.sql", "src/hub/repository/sqlite/migrations")
	defer delete(embedded)
	defer delete(disk)
	testing.expect_value(t, embedded, disk)
	impl: Agent_Repo_SQLite
	repo := new_agent_repository(&impl, &conn)
	inst, found, err := iface.agent_get_instance(&repo, "inst_old")
	testing.expect(t, found, err.message)
	testing.expect_value(t, inst.token_total_legacy_tokens, i64(102_000))
	testing.expect_value(t, inst.token_consumption_runs, 0)
	figures := domain.chain_token_instance_from(inst).counted
	testing.expect_value(t, figures.legacy_runs, 3)
	testing.expect_value(t, domain.chain_token_figures_total(figures), i64(102_000))
	domain.agent_instance_destroy(&inst)
	inst, found, _ = iface.agent_get_instance(&repo, "inst_none")
	testing.expect(t, found)
	testing.expect(t, !inst.has_token_totals)
	testing.expect_value(t, inst.token_total_legacy_tokens, i64(0))
	domain.agent_instance_destroy(&inst)
}
