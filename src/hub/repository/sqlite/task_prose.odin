package sqlite

import "core:encoding/json"
import "core:fmt"
import "core:crypto/sha2"
import "core:strings"
import "odin_test:contracts"
import domain "odin_test:hub/domain"
import taskseal "odin_test:lib/taskseal"
import vault "odin_test:lib/vault"

@(private="file")
Task_Prose_Storage :: struct {
	table, column, identity, eligible: string,
}

@(private="file")
TASK_PROSE_MANUAL :: `workflow_run_id='' AND CASE WHEN json_valid(generated_by_json)
	THEN coalesce(json_extract(generated_by_json,'$.kind'),'') ELSE '' END
	NOT IN ('attention_recommendation','recovery')`

@(private="file")
task_prose_storage :: proc(kind: taskseal.Kind) -> Task_Prose_Storage {
	switch kind {
	case .Brief:
		return {"tasks", "brief_json", "task_id", TASK_PROSE_MANUAL}
	case .Handoff:
		return {"task_attempt_facets", "body_json", "task_id || ':' || attempt_no", "kind='handoff'"}
	case .Proposal:
		return {"task_chains", "defaults_json", "chain_id",
			"CASE WHEN json_valid(defaults_json) THEN json_array_length(defaults_json,'$.proposal.tasks') ELSE 0 END > 0"}
	case .Task_Event:
		return {"task_events", "payload_json", "CAST(event_id AS TEXT)",
			`((kind IN ('claim_released','handoff') AND json_type(payload_json,'$.summary')='text')
			OR (kind IN ('requirements_changed','submitted','created','published') AND EXISTS (
				SELECT 1 FROM tasks WHERE tasks.task_id=task_events.task_id
				AND tasks.owner_user_id=task_events.owner_user_id AND ` + TASK_PROSE_MANUAL + ")))"}
	}
	return {}
}

@(private="file")
task_prose_prepare :: proc(conn: ^Conn, query: string) -> (stmt: sqlite3_stmt, ok: bool) {
	rc := sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil)
	return stmt, rc == SQLITE_OK
}

@(private="file")
task_prose_err :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "task prose maintenance could not read or update a row")
}

task_prose_page :: proc(conn: ^Conn, owner: string, kind: taskseal.Kind, after: i64) -> (rows: []contracts.Task_Prose_Row, next: i64, err: domain.Domain_Error) {
	storage := task_prose_storage(kind)
	stmt, ok := task_prose_prepare(conn, fmt.tprintf("SELECT rowid,%s,(%s) FROM %s WHERE owner_user_id=? AND (%s) AND rowid>? ORDER BY rowid LIMIT 20",
		storage.column, storage.identity, storage.table, storage.eligible))
	if !ok do return nil, 0, task_prose_err()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner)
	sqlite3_bind_int64(stmt, 2, after)
	out := make([dynamic]contracts.Task_Prose_Row, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, 0, task_prose_err()
		next = sqlite3_column_int64(stmt, 0)
		raw := column_text_unowned(stmt, 1)
		obj, parsed := taskseal.object(raw)
		if !parsed do return nil, 0, task_prose_err()
		fields, encoded := json.marshal(taskseal.project(obj, kind), allocator=context.temp_allocator)
		if encoded != nil do return nil, 0, task_prose_err()
		append(&out, contracts.Task_Prose_Row{next, task_prose_digest(column_text_unowned(stmt, 2), raw), string(fields)})
	}
	return out[:], next, {}
}

task_prose_apply :: proc(conn: ^Conn, owner: string, kind: taskseal.Kind, patch: contracts.Task_Prose_Patch, affected_chain: ^domain.Task_Chain_ID = nil) -> (changed: bool, err: domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	storage := task_prose_storage(kind)
	stmt, ok := task_prose_prepare(conn, fmt.tprintf("SELECT %s,(%s) FROM %s WHERE owner_user_id=? AND (%s) AND rowid=?",
		storage.column, storage.identity, storage.table, storage.eligible))
	if !ok do return false, task_prose_err()
	bind_text(stmt, 1, owner)
	sqlite3_bind_int64(stmt, 2, patch.row)
	rc := sqlite3_step(stmt)
	raw, identity: string
	if rc == SQLITE_ROW {
		raw = strings.clone(column_text_unowned(stmt, 0), context.temp_allocator)
		identity = strings.clone(column_text_unowned(stmt, 1), context.temp_allocator)
	}
	sqlite3_finalize(stmt)
	if rc == SQLITE_DONE do return false, {}
	if rc != SQLITE_ROW do return false, task_prose_err()
	if task_prose_digest(identity, raw) != patch.version do return false, {}
	incoming, parsed := taskseal.object(patch.fields)
	if !parsed || len(incoming) == 0 do return false, domain.domain_error(.Validation_Failed, "invalid task prose patch")
	if _, valid := taskseal.transform(&incoming, kind, nil); !valid do return false, domain.domain_error(.Validation_Failed, "task prose patch must contain only vault envelopes")
	old, old_ok := taskseal.object(raw)
	if !old_ok do return false, task_prose_err()
	if !taskseal.replacement_ok(taskseal.project(old, kind), incoming) do return false, domain.domain_error(.Validation_Failed, "task prose patch cannot change sealed values or structure")
	// Compare the logical identity too. A rowid is a pagination cursor and may
	// point to a different record after deletes or a database rebuild.
	w, wrote := task_prose_prepare(conn, fmt.tprintf(
		"UPDATE %s SET %s=? WHERE owner_user_id=? AND rowid=? AND %s=? AND (%s)=? AND (%s) RETURNING %s",
		storage.table, storage.column, storage.column, storage.identity, storage.eligible, "chain_id" if kind == .Handoff else "rowid"))
	if !wrote do return false, task_prose_err()
	defer sqlite3_finalize(w)
	encoded, encode_err := json.marshal(taskseal.merge_projection(old, incoming), allocator=context.temp_allocator)
	if encode_err != nil do return false, task_prose_err()
	bind_text(w, 1, string(encoded))
	bind_text(w, 2, owner)
	sqlite3_bind_int64(w, 3, patch.row)
	bind_text(w, 4, raw)
	bind_text(w, 5, identity)
	switch sqlite3_step(w) {
	case SQLITE_ROW:
		if affected_chain != nil && kind == .Handoff do affected_chain^ = domain.Task_Chain_ID(strings.clone(column_text_unowned(w, 0), context.temp_allocator))
		if sqlite3_step(w) == SQLITE_DONE do return true, {}
	case SQLITE_DONE:
		return false, {}
	}
	return false, task_prose_err()
}

@(private="file")
task_prose_digest :: proc(identity, raw: string) -> string {
	hash: sha2.Context_256
	digest: [32]byte
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]byte)identity)
	sha2.update(&hash, {0})
	sha2.update(&hash, transmute([]byte)raw)
	sha2.final(&hash, digest[:])
	return vault.hex_encode_lower(digest[:], context.temp_allocator)
}
