package sqlite

import "core:c"
import "core:encoding/json"
import "core:fmt"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

// Chain knowledge-check queue (REQ-TOPQ-2). Triggers in migration 341 return a
// row to unchecked; these procs move it forward and reject stale generations.

// Literal because Odin cannot splice an integer constant into a string
// constant; the assert keeps it equal to the contract.
KNOWLEDGE_CHECK_STALE :: `(k.state='needs_action' AND k.checked_at<>''
	AND k.checked_at<strftime('%Y-%m-%dT%H:%M:%SZ','now','-7 days'))`
#assert(contracts.Knowledge_Check_Stale_Days == 7)

knowledge_check_pending_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, after: i64, limit: int) -> ([]contracts.Knowledge_Check_Source, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	sql :: `SELECT k.chain_id,c.work_project_id,k.generation,k.queue_seq,k.watermark
	FROM chain_knowledge_checks k JOIN task_chains c ON c.chain_id=k.chain_id AND c.owner_user_id=k.owner_user_id
	WHERE k.owner_user_id=? AND k.state='unchecked' AND c.status='completed' AND k.queue_seq>?
	ORDER BY k.queue_seq LIMIT ?;`
	if sqlite3_prepare_v2(impl.conn.db, sql, -1, &stmt, nil) != SQLITE_OK do return nil, knowledge_check_sql_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	sqlite3_bind_int64(stmt, 2, after)
	sqlite3_bind_int(stmt, 3, c.int(clamp(limit, 1, contracts.Knowledge_Check_Batch)))
	out := make([dynamic]contracts.Knowledge_Check_Source, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, knowledge_check_sql_error()
		append(&out, contracts.Knowledge_Check_Source{
			chain_id = recall_completion_text(stmt, 0), project_id = recall_completion_text(stmt, 1),
			generation = sqlite3_column_int64(stmt, 2), queue_seq = sqlite3_column_int64(stmt, 3),
			watermark = recall_completion_text(stmt, 4),
		})
	}
	for &source in out {
		if !knowledge_check_tasks(impl.conn.db, owner, &source) do return nil, knowledge_check_sql_error()
	}
	return out[:], {}
}

// Newest first so a truncated list keeps the latest work; through is the
// newest updated_at, which the recorded result stores as the watermark.
@(private = "file")
knowledge_check_tasks :: proc(db: sqlite3, owner: domain.User_ID, source: ^contracts.Knowledge_Check_Source) -> bool {
	stmt: sqlite3_stmt
	sql :: `SELECT task_id,updated_at FROM tasks
	WHERE owner_user_id=? AND chain_id=? AND state<>'cancelled' AND updated_at>=?
	ORDER BY updated_at DESC,task_id LIMIT ?;`
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, source.chain_id)
	bind_text(stmt, 3, source.watermark)
	sqlite3_bind_int(stmt, 4, contracts.Knowledge_Check_Max_Tasks)
	ids := make([dynamic]string, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return false
		append(&ids, recall_completion_text(stmt, 0))
		if source.through == "" do source.through = recall_completion_text(stmt, 1)
	}
	source.task_ids = ids[:]
	return true
}

// The Bridge records its result for the generation it read. A chain that
// changed since then has a new generation and must be checked again.
// matches_json is a JSON array of "<topic_id>:<task_id>" ids.
knowledge_check_record_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, chain_id: string, generation: i64, needs_action: bool, through, matches_json: string) -> domain.Domain_Error {
	state := "needs_action" if needs_action else "no_action"
	matches := matches_json if needs_action && matches_json != "" else "[]"
	sql :: `UPDATE chain_knowledge_checks SET state=?1,
		watermark=CASE WHEN ?2>watermark THEN ?2 ELSE watermark END,
		matches=?3, note='', outcome='', handled_at='',
		checked_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
	WHERE owner_user_id=?4 AND chain_id=?5 AND generation=?6 AND state='unchecked'
	  AND EXISTS (SELECT 1 FROM task_chains c WHERE c.chain_id=chain_knowledge_checks.chain_id AND c.status='completed')
	RETURNING chain_id;`
	return knowledge_check_move(ctx, owner, chain_id, generation, state, "", sql, {state, through, matches})
}

// The consuming agent closes a needs_action row as acted or discarded, with
// an optional sealed note.
knowledge_check_handle_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, chain_id: string, generation: i64, outcome, note: string) -> domain.Domain_Error {
	if outcome != "acted" && outcome != "discarded" do return domain.domain_error(.Validation_Failed, "outcome must be acted or discarded")
	sql :: `UPDATE chain_knowledge_checks SET state='handled',outcome=?1,note=?2,
		handled_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
	WHERE owner_user_id=?4 AND chain_id=?5 AND generation=?6 AND state='needs_action'
	RETURNING chain_id;`
	return knowledge_check_move(ctx, owner, chain_id, generation, "handled", outcome, sql, {outcome, note, ""})
}

// binds fill ?1..?3; ?4..?6 are owner, chain and generation.
@(private = "file")
knowledge_check_move :: proc(ctx: rawptr, owner: domain.User_ID, chain_id: string, generation: i64, state, outcome, sql: string, binds: [3]string) -> domain.Domain_Error {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(sql)), c.int(len(sql)), &stmt, nil) != SQLITE_OK do return knowledge_check_sql_error()
	defer sqlite3_finalize(stmt)
	for value, i in binds do if i < 2 || state != "handled" do bind_text(stmt, i+1, value)
	bind_text(stmt, 4, string(owner)); bind_text(stmt, 5, chain_id); sqlite3_bind_int64(stmt, 6, generation)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW do return {}
	if rc != SQLITE_DONE do return knowledge_check_sql_error()
	// Nothing moved: a retry of the same result succeeds, anything else is
	// missing or stale.
	current, found, err := knowledge_check_get_sqlite(ctx, owner, chain_id)
	if err.code != .None do return err
	if !found do return domain.domain_error(.Not_Found, "chain knowledge check not found")
	if current.generation == generation && current.state == state && current.outcome == outcome do return {}
	return domain.domain_error(.Conflict, fmt.tprintf("knowledge check is %s at generation %d", current.state, current.generation))
}

knowledge_check_get_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, chain_id: string) -> (contracts.Knowledge_Check, bool, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	sql :: `SELECT k.state,k.generation,k.outcome,k.watermark,k.unchecked_at,k.checked_at,k.handled_at,` + KNOWLEDGE_CHECK_STALE + `,
		k.matches,k.note
	FROM chain_knowledge_checks k WHERE k.owner_user_id=? AND k.chain_id=?;`
	if sqlite3_prepare_v2(impl.conn.db, sql, -1, &stmt, nil) != SQLITE_OK do return {}, false, knowledge_check_sql_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, chain_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, knowledge_check_sql_error()
	check := contracts.Knowledge_Check{
		check_id = fmt.tprintf("%s:%d", chain_id, sqlite3_column_int64(stmt, 1)),
		state = recall_completion_text(stmt, 0), generation = sqlite3_column_int64(stmt, 1),
		outcome = recall_completion_text(stmt, 2), watermark = recall_completion_text(stmt, 3),
		unchecked_at = recall_completion_text(stmt, 4), checked_at = recall_completion_text(stmt, 5),
		handled_at = recall_completion_text(stmt, 6), stale = sqlite3_column_int64(stmt, 7) != 0,
		note = recall_completion_text(stmt, 9),
	}
	matches: []string
	if json.unmarshal_string(recall_completion_text(stmt, 8), &matches, allocator = context.temp_allocator) != nil do return {}, false, knowledge_check_sql_error()
	check.topics = contracts.knowledge_check_topics(matches)
	return check, true, {}
}

knowledge_check_sql_error :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "could not access chain knowledge check")
}
