package sqlite

import domain "odin_test:hub/domain"
import "core:strings"

agent_runtime_busy_sqlite :: proc(ctx:rawptr,instance_id:string)->(bool,domain.Domain_Error) {
	impl:=(^Agent_Repo_SQLite)(ctx)
	query:=`SELECT EXISTS(SELECT 1 FROM instance_reconfigurations WHERE agent_instance_id=? AND blocks_input=1) OR EXISTS(SELECT 1 FROM mcp_mutation_receipts WHERE result_id=? AND tool IN ('instances.create','instances.start','instances.stop','instances.reconfigure') AND (CASE WHEN json_valid(result_json) THEN json_extract(result_json,'$.result.phase') END='prepared' OR CASE WHEN json_valid(result_json) THEN json_extract(result_json,'$.result.status') END='repair_required') AND (tool!='instances.reconfigure' OR NOT EXISTS(SELECT 1 FROM instance_reconfigurations op WHERE op.agent_instance_id=mcp_mutation_receipts.result_id AND op.idempotency_key=CASE WHEN json_valid(result_json) THEN json_extract(result_json,'$.native_key') END)));`
	stmt:sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db,strings.clone_to_cstring(query,context.temp_allocator),-1,&stmt,nil)!=SQLITE_OK do return true,domain.domain_error(.Internal_Error,"cannot check pending runtime action")
	defer sqlite3_finalize(stmt)
	bind_text(stmt,1,instance_id);bind_text(stmt,2,instance_id)
	if sqlite3_step(stmt)!=SQLITE_ROW do return true,domain.domain_error(.Internal_Error,"cannot read pending runtime action")
	return column_text_unowned(stmt,0)=="1",{}
}

agent_set_launch_mode_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, instance_id, mode: string, run_count: int, now: string) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	query := "INSERT INTO agent_instance_launch_modes (agent_instance_id, owner_user_id, execution_mode, run_count, updated_at) VALUES (?, ?, ?, ?, ?) ON CONFLICT(agent_instance_id) DO UPDATE SET execution_mode=excluded.execution_mode, run_count=excluded.run_count, updated_at=excluded.updated_at;"
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return domain.domain_error(.Internal_Error, "cannot prepare launch mode write")
	defer sqlite3_finalize(stmt)
	m := domain.EXECUTION_MODE_SANDBOX if mode == domain.EXECUTION_MODE_SANDBOX else domain.EXECUTION_MODE_HOST
	bind_text(stmt, 1, instance_id); bind_text(stmt, 2, string(owner)); bind_text(stmt, 3, m); sqlite3_bind_int64(stmt, 4, i64(run_count)); bind_text(stmt, 5, now)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Internal_Error, "cannot record launch mode")
	return {}
}

agent_get_launch_mode_sqlite :: proc(ctx: rawptr, instance_id: string) -> (string, int, bool, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	query := "SELECT execution_mode, run_count FROM agent_instance_launch_modes WHERE agent_instance_id = ?;"
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return "", 0, false, domain.domain_error(.Internal_Error, "cannot prepare launch mode read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id)
	if sqlite3_step(stmt) != SQLITE_ROW do return "", 0, false, {}
	mode := domain.EXECUTION_MODE_SANDBOX if column_text_unowned(stmt, 0) == domain.EXECUTION_MODE_SANDBOX else domain.EXECUTION_MODE_HOST
	return mode, int(sqlite3_column_int64(stmt, 1)), true, {}
}
