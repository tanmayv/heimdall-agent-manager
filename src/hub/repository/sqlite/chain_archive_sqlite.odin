package sqlite

import "core:c"
import "core:encoding/json"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

recall_completion_link_proposal_sqlite :: proc(ctx: rawptr, completion_id: i64, memory_id: string) -> domain.Domain_Error {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, "INSERT INTO recall_chain_digest_proposals VALUES (?,?);", -1, &stmt, nil) != SQLITE_OK do return recall_completion_sql_error()
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, completion_id)
	bind_text(stmt, 2, memory_id)
	if sqlite3_step(stmt) != SQLITE_DONE do return recall_completion_sql_error()
	return {}
}

recall_completion_index_receipt_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, ids: []i64) -> domain.Domain_Error {
	encoded, err := json.marshal(ids, allocator=context.temp_allocator)
	if err != nil do return recall_completion_sql_error()
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	sql :: `UPDATE recall_chain_digests SET indexed=1
	         WHERE indexed=0 AND completion_id IN (
	           SELECT w.completion_id FROM json_each(?) j JOIN work_chain_completions w ON w.completion_id=j.value
	           WHERE w.owner_user_id=?
	         );`
	if sqlite3_prepare_v2(impl.conn.db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return recall_completion_sql_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(encoded))
	bind_text(stmt, 2, string(owner))
	if sqlite3_step(stmt) != SQLITE_DONE do return recall_completion_sql_error()
	return {}
}

chain_archive_facts_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, id: string) -> (iface.Chain_Archive_Facts, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	// Digests that predate tracking have only the chain-scoped provenance.
	// Conservatively wait for its pending proposals, even if they expired.
	sql :: `SELECT d.completion_id,d.indexed,d.auto_archived_at,
	  CASE WHEN d.tracks_proposals=1 THEN EXISTS (
	    SELECT 1 FROM recall_chain_digest_proposals p JOIN memories m ON m.memory_id=p.memory_id
	    WHERE p.completion_id=d.completion_id AND m.owner_user_id=c.owner_user_id AND m.status='pending'
	  ) ELSE EXISTS (
	    SELECT 1 FROM memories m WHERE m.owner_user_id=c.owner_user_id AND m.proposed_in_chain_id=c.chain_id AND m.status='pending'
	  ) END,
	  COALESCE((SELECT x.updated_at FROM task_comments x WHERE x.owner_user_id=c.owner_user_id AND x.chain_id=c.chain_id
	    ORDER BY x.updated_at DESC LIMIT 1),'')
	  FROM task_chains c LEFT JOIN recall_chain_digests d ON d.completion_id=(` + RECALL_CURRENT_COMPLETION + `)
	  WHERE c.owner_user_id=? AND c.chain_id=?;`
	if sqlite3_prepare_v2(impl.conn.db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return {},recall_completion_sql_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {},domain.domain_error(.Not_Found, "task chain not found")
	if rc != SQLITE_ROW do return {},recall_completion_sql_error()
	return {
		completion_id=sqlite3_column_int64(stmt,0), indexed=sqlite3_column_int64(stmt,1)==1,
		auto_archived_at=recall_completion_text(stmt,2), proposals_pending=sqlite3_column_int64(stmt,3)!=0,
		latest_comment_at=recall_completion_text(stmt,4),
	},{}
}

chain_archive_candidates_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, after, cutoff: string, limit: int) -> ([]iface.Chain_Archive_Candidate, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	sweep :: `SELECT c.owner_user_id,c.chain_id FROM task_chains c
	    WHERE c.chain_id>? AND c.status='completed' AND c.updated_at<=? AND EXISTS (
	      SELECT 1 FROM recall_chain_digests d WHERE d.completion_id=(` + RECALL_CURRENT_COMPLETION + `) AND d.indexed=1
	    ) ORDER BY c.chain_id LIMIT ?;`
	report :: `SELECT c.owner_user_id,c.chain_id FROM task_chains c
	    WHERE c.chain_id>? AND c.status IN ('completed','archived') AND c.owner_user_id=?
	    AND (c.status='completed' OR EXISTS (
	      SELECT 1 FROM recall_chain_digests d WHERE d.completion_id=(` + RECALL_CURRENT_COMPLETION + `) AND d.auto_archived_at<>''
	    )) ORDER BY c.chain_id LIMIT ?;`
	query: cstring = sweep if owner == "" else report
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK do return nil,recall_completion_sql_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, after)
	bind_text(stmt, 2, cutoff if owner == "" else string(owner))
	sqlite3_bind_int(stmt, 3, c.int(limit))
	rows := make([dynamic]iface.Chain_Archive_Candidate, 0, limit, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do return rows[:],{}
		if rc != SQLITE_ROW do return nil,recall_completion_sql_error()
		append(&rows, iface.Chain_Archive_Candidate{domain.User_ID(recall_completion_text(stmt,0)),domain.Task_Chain_ID(recall_completion_text(stmt,1))})
	}
}

chain_archive_record_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, completion_id: i64, now: string) -> domain.Domain_Error {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	sql :: `UPDATE recall_chain_digests SET auto_archived_at=? WHERE completion_id=? AND indexed=1 AND auto_archived_at=''
	  AND EXISTS (SELECT 1 FROM work_chain_completions w WHERE w.completion_id=recall_chain_digests.completion_id AND w.owner_user_id=?);`
	if sqlite3_prepare_v2(impl.conn.db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return recall_completion_sql_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, now)
	sqlite3_bind_int64(stmt, 2, completion_id)
	bind_text(stmt, 3, string(owner))
	if sqlite3_step(stmt) != SQLITE_DONE || sqlite3_changes(impl.conn.db) != 1 do return recall_completion_sql_error()
	return {}
}
