package sqlite

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"

// Match the latest immutable completion for the currently closed lifetime.
// Reopening hides the old digest without deleting its audit record.
RECALL_CURRENT_COMPLETION :: `SELECT completion_id FROM work_chain_completions w
	WHERE w.chain_id=c.chain_id AND w.owner_user_id=c.owner_user_id
	  AND w.completed_at=c.completed_at ORDER BY completion_id DESC LIMIT 1`

recall_completion_pending_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> ([]contracts.Recall_Completion_Source, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	sql :: `SELECT w.completion_id,c.chain_id,c.work_project_id,w.summary,
		COALESCE((SELECT MAX(revision) FROM recall_search_changes WHERE owner_user_id=c.owner_user_id),0),
		` + RECALL_COMPLETION_MEMORY_REV + `
	FROM task_chains c JOIN work_chain_completions w ON w.completion_id=(` + RECALL_CURRENT_COMPLETION + `)
	LEFT JOIN recall_chain_digests d ON d.completion_id=w.completion_id
	WHERE c.owner_user_id=? AND c.status IN ('completed','archived') AND d.completion_id IS NULL
	ORDER BY w.completion_id LIMIT ?;`
	if sqlite3_prepare_v2(impl.conn.db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return nil, recall_completion_sql_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	sqlite3_bind_int(stmt, 2, contracts.Recall_Completion_Batch)
	out := make([dynamic]contracts.Recall_Completion_Source, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, recall_completion_sql_error()
		source := contracts.Recall_Completion_Source{
			completion_id = sqlite3_column_int64(stmt,0),
			chain_id = recall_completion_text(stmt,1), project_id = recall_completion_text(stmt,2),
			recall_revision = sqlite3_column_int64(stmt,4),
			memory_revision = sqlite3_column_int64(stmt,5),
		}
		malformed := false
		source.outcome = recall_feed_envelope(column_text_unowned(stmt,3), &malformed)
		refs, refs_ok := recall_completion_refs(impl.conn.db, owner, source.chain_id, bridge_id)
		if !refs_ok do return nil, recall_completion_sql_error()
		source.commits = refs
		if source.project_id != "" {
			candidates, found := recall_completion_memories(impl.conn.db, owner, source.project_id)
			if !found do return nil, recall_completion_sql_error()
			source.memories = candidates
		}
		append(&out, source)
	}
	return out[:], {}
}

// VCS heads and bases are structural identifiers, not handoff prose. Only
// use directories pinned to the calling Bridge for local Git inspection.
recall_completion_refs :: proc(db: sqlite3, owner: domain.User_ID, chain_id, bridge_id: string) -> ([]contracts.Recall_Completion_Commit, bool) {
	stmt: sqlite3_stmt
	sql :: `SELECT f.body_json, COALESCE(d.path,'') FROM task_attempt_facets f
	JOIN tasks t ON t.task_id=f.task_id AND t.owner_user_id=f.owner_user_id AND t.attempt_no=f.attempt_no
	LEFT JOIN task_chain_directories d ON d.chain_id=f.chain_id AND d.owner_user_id=f.owner_user_id
	 AND d.bridge_id=? AND d.directory_id=CASE WHEN json_valid(f.body_json) THEN json_extract(f.body_json,'$.directory_id') END
	WHERE f.owner_user_id=? AND f.chain_id=? AND f.kind='vcs' AND t.state='done'
	ORDER BY t.updated_at DESC,t.task_id LIMIT 24;`
	if sqlite3_prepare_v2(db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return nil, false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, bridge_id)
	bind_text(stmt, 2, string(owner))
	bind_text(stmt, 3, chain_id)
	out := make([dynamic]contracts.Recall_Completion_Commit, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do return out[:], true
		if rc != SQLITE_ROW do return nil, false
		raw := column_text_unowned(stmt, 0)
		head := jsonx.extract_string(raw, "head", "", true, context.temp_allocator)
		if !contracts.recall_completion_git_oid(head) do continue
		base := jsonx.extract_string(raw, "base", "", true, context.temp_allocator)
		if !contracts.recall_completion_git_oid(base) do base = ""
		append(&out, contracts.Recall_Completion_Commit{head, base, recall_completion_text(stmt,1)})
	}
}

recall_completion_insert_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, id: i64, digest: string, memory_revision: i64) -> (bool, string, string, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	sql :: `SELECT c.chain_id,c.work_project_id,d.completion_id IS NOT NULL, ` + RECALL_COMPLETION_MEMORY_REV + ` FROM task_chains c
	JOIN work_chain_completions w ON w.completion_id=(` + RECALL_CURRENT_COMPLETION + `)
	LEFT JOIN recall_chain_digests d ON d.completion_id=w.completion_id
	WHERE c.owner_user_id=? AND c.status IN ('completed','archived') AND w.completion_id=?;`
	if sqlite3_prepare_v2(impl.conn.db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return false,"","",recall_completion_sql_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	sqlite3_bind_int64(stmt, 2, id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return false,"","",domain.domain_error(.Not_Found, "current chain completion not found")
	if rc != SQLITE_ROW do return false,"","",recall_completion_sql_error()
	if sqlite3_column_int64(stmt, 2) != 0 do return false,"","",{}
	if memory_revision >= 0 && sqlite3_column_int64(stmt,3) != memory_revision {
		return false,"","",domain.domain_error(.Conflict, "memory proposals changed; refresh completion inputs")
	}
	chain, project := recall_completion_text(stmt,0), recall_completion_text(stmt,1)
	insert: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, "INSERT INTO recall_chain_digests(completion_id,digest) VALUES (?,?);", -1, &insert, nil) != SQLITE_OK do return false,"","",recall_completion_sql_error()
	defer sqlite3_finalize(insert)
	sqlite3_bind_int64(insert, 1, id)
	bind_text(insert, 2, digest)
	if sqlite3_step(insert) != SQLITE_DONE do return false,"","",recall_completion_sql_error()
	return true,chain,project,{}
}

recall_completion_digest_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, chain_id: string) -> (string, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	sql :: `SELECT d.digest FROM task_chains c JOIN recall_chain_digests d ON d.completion_id=(` + RECALL_CURRENT_COMPLETION + `)
	WHERE c.owner_user_id=? AND c.chain_id=? AND c.status IN ('completed','archived');`
	if sqlite3_prepare_v2(impl.conn.db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return "",recall_completion_sql_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, chain_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return "",{}
	if rc != SQLITE_ROW do return "",recall_completion_sql_error()
	return strings.clone(column_text_unowned(stmt,0),context.temp_allocator),{}
}

recall_completion_sql_error :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "could not access chain recall completion")
}

recall_completion_text :: proc(stmt: sqlite3_stmt, col: int) -> string {
	return strings.clone(column_text_unowned(stmt,col),context.temp_allocator)
}

RECALL_COMPLETION_MEMORY_REV :: `COALESCE((SELECT MAX(revision) FROM recall_search_changes WHERE owner_user_id=c.owner_user_id AND kind='memory'),0)`

// Candidates are exact project scope, including pending proposals from
// other chains. Only complete envelopes reach the Bridge.
recall_completion_memories :: proc(db: sqlite3, owner: domain.User_ID, project: string) -> ([]contracts.Recall_Completion_Memory, bool) {
	stmt: sqlite3_stmt
	sql :: `SELECT memory_id,body,status FROM memories
	WHERE owner_user_id=? AND status IN ('active','pending')
	  AND agent_ids='[]' AND bridge_ids='[]' AND template_ids='[]'
	  AND length(body) <= 1800 AND json_array_length(project_ids)=1 AND json_extract(project_ids,'$[0]')=?
	ORDER BY status DESC,updated_at DESC,memory_id LIMIT 64;`
	if sqlite3_prepare_v2(db,cstring(sql),-1,&stmt,nil) != SQLITE_OK do return nil,false
	defer sqlite3_finalize(stmt)
	bind_text(stmt,1,string(owner))
	bind_text(stmt,2,project)
	out := make([dynamic]contracts.Recall_Completion_Memory,context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do return out[:],true
		if rc != SQLITE_ROW do return nil,false
		raw := column_text_unowned(stmt,1)
		malformed := false
		body := recall_feed_envelope(raw,&malformed)
		if body == "" do continue
		append(&out,contracts.Recall_Completion_Memory{
			id=recall_completion_text(stmt,0),body=body,active=column_text_unowned(stmt,2)=="active",
		})
	}
}
