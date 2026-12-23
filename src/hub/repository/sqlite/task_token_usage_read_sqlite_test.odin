package sqlite

// REQ-TTU-3: task token usage reads (task_token_usage_read_sqlite.odin).

import "core:fmt"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
ttr_bucket :: proc(t: ^testing.T, conn: ^Conn, owner, chain, task: string, attempt: int, role, instance: string, input: i64) {
	sql := fmt.tprintf("INSERT INTO task_token_usage (owner_user_id, chain_id, task_id, attempt_no, role, agent_instance_id, agent_id, input_uncached, cache_read, cost_usd_micros, cost_flags, tool_calls, first_at, last_at) VALUES ('%s', '%s', '%s', %d, '%s', '%s', 'agt_%s', %d, 7, 11, 2, 3, '2026-12-23T10:00:00Z', '2026-12-23T10:05:00Z');",
		owner, chain, task, attempt, role, instance, instance, input)
	testing.expect(t, exec(conn, sql), sql)
}

@(private = "file")
ttr_instance :: proc(t: ^testing.T, repo: ^iface.Agent_Repository, id, owner, chain: string) {
	_, stored, err := iface.agent_save_instance(repo, domain.Agent_Instance{agent_instance_id = id, owner_user_id = domain.User_ID(owner), agent_id = fmt.tprintf("agt_%s", id), bridge_id = "brg_ttr",
		chain_id = chain, runtime_status = "running", run_count = 3, created_at = "2026-12-23T10:00:00Z", updated_at = "2026-12-23T10:00:00Z"})
	testing.expect(t, stored, err.message)
}

@(test)
test_task_token_buckets_read_by_task_and_chain_owner_scoped :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: Agent_Repo_SQLite
	repo := new_agent_repository(&impl, &conn)
	ttr_bucket(t, &conn, "owner", "chain_a", "task_1", 2, "review", "inst_r", 40)
	ttr_bucket(t, &conn, "owner", "chain_a", "task_1", 1, "work", "inst_w", 100)
	ttr_bucket(t, &conn, "owner", "chain_a", "task_2", 1, "work", "inst_w", 5)
	// The same task paid by another chain's instance: listed by task, not by chain_a.
	ttr_bucket(t, &conn, "owner", "chain_b", "task_1", 1, "work", "inst_x", 9)
	// Another owner's rows are never returned.
	ttr_bucket(t, &conn, "intruder", "chain_a", "task_1", 1, "work", "inst_i", 1000)

	by_task, err := iface.agent_list_task_token_buckets_by_task(&repo, "owner", "task_1")
	testing.expect_value(t, err.code, domain.Error_Code.None)
	if !testing.expect_value(t, len(by_task), 3) do return
	// Ordered by the primary key: attempt 1 (inst_w, inst_x), then attempt 2.
	testing.expect_value(t, by_task[0].agent_instance_id, "inst_w")
	testing.expect_value(t, by_task[1].agent_instance_id, "inst_x")
	testing.expect_value(t, by_task[1].chain_id, "chain_b")
	testing.expect_value(t, by_task[2].role, "review")
	testing.expect_value(t, by_task[2].attempt_no, 2)
	b := by_task[0]
	testing.expect_value(t, b.owner_user_id, "owner")
	testing.expect_value(t, b.agent_id, "agt_inst_w")
	testing.expect_value(t, b.figures, domain.Task_Token_Figures{consumed_input = 100, consumed_cache_read = 7, cost_usd_micros = 11, cost_flags = 2, tool_calls = 3})
	testing.expect_value(t, b.first_at, "2026-12-23T10:00:00Z")
	testing.expect_value(t, b.last_at, "2026-12-23T10:05:00Z")

	by_chain, cerr := iface.agent_list_task_token_buckets_by_chain(&repo, "owner", "chain_a")
	testing.expect_value(t, cerr.code, domain.Error_Code.None)
	testing.expect_value(t, len(by_chain), 3)
	for row in by_chain do testing.expect(t, row.chain_id == "chain_a" && row.owner_user_id == "owner")

	none, _ := iface.agent_list_task_token_buckets_by_task(&repo, "nobody", "task_1")
	testing.expect_value(t, len(none), 0)
}

@(test)
test_token_reset_excess_by_chain_sums_instance_and_open_readings :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: Agent_Repo_SQLite
	repo := new_agent_repository(&impl, &conn)
	ttr_instance(t, &repo, "inst_a", "owner", "chain_r")
	ttr_instance(t, &repo, "inst_b", "owner", "chain_r") // no excess: left out
	ttr_instance(t, &repo, "inst_c", "owner", "chain_other")
	ttr_instance(t, &repo, "inst_d", "intruder", "chain_r")
	testing.expect(t, exec(&conn, "UPDATE agent_instances SET token_reset_excess_input_uncached = 10, token_reset_excess_cost_usd_micros = 4 WHERE agent_instance_id IN ('inst_a', 'inst_c', 'inst_d');"))
	// Two open readings of inst_a with reset excess, one of inst_b without.
	testing.expect(t, exec(&conn, "INSERT INTO agent_token_readings (agent_instance_id, run_count, reset_input_uncached, reset_cache_read, reset_tool_calls, updated_at) VALUES ('inst_a', 2, 5, 1, 1, 'x'), ('inst_a', 3, 2, 0, 0, 'x'), ('inst_b', 3, 0, 0, 0, 'x');"))

	excess, err := iface.agent_list_token_reset_excess_by_chain(&repo, "owner", "chain_r")
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, len(excess), 1)
	testing.expect_value(t, excess["inst_a"], domain.Task_Token_Meter{input_uncached = 17, cache_read = 1, cost_usd_micros = 4, tool_calls = 1})
	_, has_b := excess["inst_b"]
	testing.expect(t, !has_b, "an instance without excess is not listed")
}
