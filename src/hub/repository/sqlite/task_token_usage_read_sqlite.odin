package sqlite

// Task token usage reads (chain "Task-level token usage", REQ-TTU-3; plan
// sections 5.2-5.3). Read-only and owner-scoped: every query binds the owner,
// so another owner's buckets or instances are never returned. Rows and their
// strings are allocated with context.allocator (the handlers pass the request
// temp arena).

import "core:c"
import "core:strings"
import domain "odin_test:hub/domain"

@(private = "file")
TTU_BUCKET_COLUMNS :: "owner_user_id, chain_id, task_id, attempt_no, role, agent_instance_id, agent_id, input_uncached, cache_read, cache_write, consumed_output, reasoning, cost_usd_micros, cost_flags, legacy_tokens, tool_calls, first_at, last_at"

// The primary key (task_id, attempt_no, role, agent_instance_id) gives a stable
// order for both reads.
@(private = "file")
TTU_BUCKET_ORDER :: " ORDER BY task_id, attempt_no, role, agent_instance_id;"

@(private = "file")
ttu_list_buckets :: proc(ctx: rawptr, query: string, owner_user_id: domain.User_ID, id: string) -> ([]domain.Task_Token_Bucket, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), c.int(len(query)), &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare task token usage read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner_user_id)); bind_text(stmt, 2, id)
	out := make([dynamic]domain.Task_Token_Bucket)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, domain.domain_error(.Internal_Error, "task token usage read failed")
		i64_at :: proc(stmt: sqlite3_stmt, i: int) -> i64 { return sqlite3_column_int64(stmt, c.int(i)) }
		text :: proc(stmt: sqlite3_stmt, i: int) -> string { return strings.clone(column_text_unowned(stmt, i)) }
		append(&out, domain.Task_Token_Bucket{
			owner_user_id = text(stmt, 0), chain_id = text(stmt, 1), task_id = text(stmt, 2),
			attempt_no = int(i64_at(stmt, 3)), role = text(stmt, 4), agent_instance_id = text(stmt, 5), agent_id = text(stmt, 6),
			figures = domain.Task_Token_Figures{
				consumed_input = i64_at(stmt, 7), consumed_cache_read = i64_at(stmt, 8), consumed_cache_write = i64_at(stmt, 9),
				consumed_output = i64_at(stmt, 10), consumed_reasoning = i64_at(stmt, 11), cost_usd_micros = i64_at(stmt, 12),
				cost_flags = int(i64_at(stmt, 13)), legacy_tokens = i64_at(stmt, 14), tool_calls = i64_at(stmt, 15),
			},
			first_at = text(stmt, 16), last_at = text(stmt, 17),
		})
	}
	return out[:], {}
}

// task_token_buckets_by_task_sqlite: every bucket of the task (any paying chain).
task_token_buckets_by_task_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, task_id: string) -> ([]domain.Task_Token_Bucket, domain.Domain_Error) {
	return ttu_list_buckets(ctx, "SELECT " + TTU_BUCKET_COLUMNS + " FROM task_token_usage WHERE owner_user_id = ?1 AND task_id = ?2" + TTU_BUCKET_ORDER, owner_user_id, task_id)
}

// task_token_buckets_by_chain_sqlite: every bucket paid by the chain's
// instances (chain_id is the instance's chain; idx_task_token_usage_chain).
task_token_buckets_by_chain_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, chain_id: string) -> ([]domain.Task_Token_Bucket, domain.Domain_Error) {
	return ttu_list_buckets(ctx, "SELECT " + TTU_BUCKET_COLUMNS + " FROM task_token_usage WHERE owner_user_id = ?1 AND chain_id = ?2" + TTU_BUCKET_ORDER, owner_user_id, chain_id)
}

// token_reset_excess_by_chain_sqlite: per instance of the chain, the reset
// excess of its counted runs (agent_instances.token_reset_excess_*) plus that of
// its open readings (agent_token_readings.reset_*). Instances without any are
// left out of the map.
token_reset_excess_by_chain_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, chain_id: string) -> (map[string]domain.Task_Token_Meter, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT ai.agent_instance_id, " +
		"ai.token_reset_excess_input_uncached + COALESCE(r.input_uncached, 0), ai.token_reset_excess_cache_read + COALESCE(r.cache_read, 0), " +
		"ai.token_reset_excess_cache_write + COALESCE(r.cache_write, 0), ai.token_reset_excess_consumed_output + COALESCE(r.consumed_output, 0), " +
		"ai.token_reset_excess_reasoning + COALESCE(r.reasoning, 0), ai.token_reset_excess_cost_usd_micros + COALESCE(r.cost_usd_micros, 0), " +
		"ai.token_reset_excess_tool_calls + COALESCE(r.tool_calls, 0) " +
		"FROM agent_instances ai LEFT JOIN (SELECT agent_instance_id, SUM(reset_input_uncached) AS input_uncached, SUM(reset_cache_read) AS cache_read, SUM(reset_cache_write) AS cache_write, " +
		"SUM(reset_consumed_output) AS consumed_output, SUM(reset_reasoning) AS reasoning, SUM(reset_cost_usd_micros) AS cost_usd_micros, SUM(reset_tool_calls) AS tool_calls " +
		"FROM agent_token_readings GROUP BY agent_instance_id) r ON r.agent_instance_id = ai.agent_instance_id " +
		"WHERE ai.kind = 'agent' AND ai.owner_user_id = ?1 AND ai.chain_id = ?2;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), c.int(len(query)), &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare token reset excess read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner_user_id)); bind_text(stmt, 2, chain_id)
	out := make(map[string]domain.Task_Token_Meter)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, domain.domain_error(.Internal_Error, "token reset excess read failed")
		i64_at :: proc(stmt: sqlite3_stmt, i: int) -> i64 { return sqlite3_column_int64(stmt, c.int(i)) }
		m := domain.Task_Token_Meter{i64_at(stmt, 1), i64_at(stmt, 2), i64_at(stmt, 3), i64_at(stmt, 4), i64_at(stmt, 5), i64_at(stmt, 6), i64_at(stmt, 7)}
		if m == (domain.Task_Token_Meter{}) do continue
		out[strings.clone(column_text_unowned(stmt, 0))] = m
	}
	return out, {}
}
