package sqlite

import "core:fmt"
import "core:strconv"
import "core:strings"
import bootcache "odin_test:hub/bootcache"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

Agent_Repo_SQLite :: struct {
	conn: ^Conn,
}

new_agent_repository :: proc(impl: ^Agent_Repo_SQLite, conn: ^Conn) -> iface.Agent_Repository {
	impl.conn = conn
	return iface.Agent_Repository{ctx = rawptr(impl), list_instances_filtered=agent_list_instances_filtered_sqlite, list_action_instances=agent_list_action_instances_sqlite, runtime_busy=agent_runtime_busy_sqlite, list_agent_refs=agent_catalog_agents, list_instance_refs=agent_catalog_instances, reconfiguration_begin = instance_reconfiguration_begin_sqlite, reconfiguration_get = instance_reconfiguration_get_sqlite, reconfiguration_advance = instance_reconfiguration_advance_sqlite, reconfiguration_list = instance_reconfiguration_list_sqlite, reconfiguration_list_waiting = instance_reconfiguration_list_waiting_sqlite, reconfiguration_begin_superseding = instance_reconfiguration_begin_superseding_sqlite, save = agent_save_sqlite, get = agent_get_sqlite, list_by_owner = agent_list_by_owner_sqlite, save_support = agent_save_support_sqlite, get_support = agent_get_support_sqlite, list_support = agent_list_support_sqlite, delete_support = agent_delete_support_sqlite, save_instance = agent_save_instance_sqlite, save_instance_guarded = agent_save_instance_guarded_sqlite, get_instance = agent_get_instance_sqlite, delete_instance = agent_delete_instance_sqlite, list_instances_by_owner = agent_list_instances_by_owner_sqlite, list_instances_by_bridge = agent_list_instances_by_bridge_sqlite, list_instances_by_chain = agent_list_instances_by_chain_sqlite, list_tool_instances_by_chain = agent_list_tool_instances_by_chain_sqlite, get_tool_instance = agent_get_tool_instance_sqlite, list_active_runtime_instances = agent_list_active_runtime_instances_sqlite, next_title_counter = agent_next_title_counter_sqlite, update_token_usage = agent_update_token_usage_sqlite, add_token_totals = agent_add_token_totals_sqlite, apply_token_frame = agent_apply_token_frame_sqlite, list_task_token_buckets_by_task = task_token_buckets_by_task_sqlite, list_task_token_buckets_by_chain = task_token_buckets_by_chain_sqlite, list_token_reset_excess_by_chain = token_reset_excess_by_chain_sqlite, touch_user_activity = agent_touch_user_activity_sqlite, get_user_activity = agent_get_user_activity_sqlite, set_stop_reason = agent_set_stop_reason_sqlite, set_provider_group = agent_set_provider_group_sqlite, set_launch_mode=agent_set_launch_mode_sqlite, get_launch_mode=agent_get_launch_mode_sqlite, pending_start_set = agent_pending_start_set_sqlite, pending_start_get = agent_pending_start_get_sqlite, pending_start_take = agent_pending_start_take_sqlite, pending_start_clear = agent_pending_start_clear_sqlite, pending_start_list = agent_pending_start_list_sqlite, pending_start_clear_chain = agent_pending_start_clear_chain_sqlite, set_sleep = agent_set_sleep_sqlite, clear_sleep_if = agent_clear_sleep_if_sqlite, get_sleep = agent_get_sleep_sqlite, list_sleep_due = agent_list_sleep_due_sqlite}
}

agent_delete_instance_sqlite :: proc(ctx: rawptr, instance_id: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "DELETE FROM agent_instances WHERE agent_instance_id = ? AND kind = 'provider_test';"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, domain.domain_error(.Internal_Error, "failed to prepare provider-test cleanup")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id)
	if sqlite3_step(stmt) != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "provider-test instance could not be removed")
	return true, {}
}

// agent_next_title_counter_sqlite atomically bumps the per-agent title counter and
// returns the new value. The UPSERT persists across daemon restarts so per-run
// default titles keep incrementing globally per agent.
agent_next_title_counter_sqlite :: proc(ctx: rawptr, agent_id: string, owner_user_id: domain.User_ID, now: string) -> (int, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	if strings.trim_space(agent_id) == "" do return 0, false, domain.domain_error(.Validation_Failed, "agent_id is required for title counter")
	up: sqlite3_stmt = nil
	uq := "INSERT INTO agent_title_counters (agent_id, owner_user_id, counter, updated_at) VALUES (?, ?, 1, ?) ON CONFLICT(agent_id) DO UPDATE SET counter=counter+1, updated_at=excluded.updated_at;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(uq)), -1, &up, nil) != SQLITE_OK do return 0, false, domain.domain_error(.Internal_Error, "failed to prepare title counter bump")
	bind_text(up, 1, agent_id); bind_text(up, 2, string(owner_user_id)); bind_text(up, 3, now)
	if sqlite3_step(up) != SQLITE_DONE { sqlite3_finalize(up); return 0, false, domain.domain_error(.Conflict, "title counter could not be updated") }
	sqlite3_finalize(up)
	sel: sqlite3_stmt = nil
	sq := "SELECT counter FROM agent_title_counters WHERE agent_id = ?;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(sq)), -1, &sel, nil) != SQLITE_OK do return 0, false, domain.domain_error(.Internal_Error, "failed to prepare title counter read")
	defer sqlite3_finalize(sel)
	bind_text(sel, 1, agent_id)
	if sqlite3_step(sel) != SQLITE_ROW do return 0, false, domain.domain_error(.Internal_Error, "title counter row missing after bump")
	return string_to_i32(column_text_unowned(sel, 0)), true, domain.Domain_Error{}
}

agent_save_sqlite :: proc(ctx: rawptr, agent: domain.Agent) -> (domain.Agent, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "INSERT INTO agents (agent_id, owner_user_id, name, slug, template_id, instructions, state, created_at, updated_at, permission_mode, memory_budget_bytes) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(agent_id) DO UPDATE SET name=excluded.name, slug=excluded.slug, template_id=excluded.template_id, instructions=excluded.instructions, state=excluded.state, updated_at=excluded.updated_at, permission_mode=excluded.permission_mode, memory_budget_bytes=excluded.memory_budget_bytes;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return domain.Agent{}, false, domain.domain_error(.Internal_Error, "failed to prepare agent save")
	defer sqlite3_finalize(stmt)
	bind_agent(stmt, agent)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.Agent{}, false, domain.domain_error(.Conflict, "agent slug already exists or could not be saved")
	// An agent write can change its identity fragment (instructions/name) which is
	// part of the rendered bootstrap manifest; invalidate the manifest cache.
	bootcache.bump_content_epoch()
	return agent, true, domain.Domain_Error{}
}

agent_get_sqlite :: proc(ctx: rawptr, agent_id: string) -> (domain.Agent, bool, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_id, owner_user_id, name, slug, template_id, instructions, state, created_at, updated_at, permission_mode, memory_budget_bytes FROM agents WHERE agent_id = ?;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return domain.Agent{}, false, domain.domain_error(.Internal_Error, "failed to prepare agent lookup")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, agent_id)
	if sqlite3_step(stmt) != SQLITE_ROW do return domain.Agent{}, false, domain.domain_error(.Not_Found, "agent not found")
	return agent_from_stmt(stmt), true, domain.Domain_Error{}
}

agent_list_by_owner_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, limit: int, cursor: string) -> ([]domain.Agent, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	effective_limit := limit; if effective_limit <= 0 do effective_limit = 50
	query := "SELECT agent_id, owner_user_id, name, slug, template_id, instructions, state, created_at, updated_at, permission_mode, memory_budget_bytes FROM agents WHERE owner_user_id = ? ORDER BY created_at DESC, agent_id DESC LIMIT ?;"
	if cursor != "" do query = "SELECT agent_id, owner_user_id, name, slug, template_id, instructions, state, created_at, updated_at, permission_mode, memory_budget_bytes FROM agents WHERE owner_user_id = ? AND created_at < ? ORDER BY created_at DESC, agent_id DESC LIMIT ?;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare agent list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner_user_id))
	if cursor != "" {
		bind_text(stmt, 2, cursor)
		bind_text(stmt, 3, i32_to_string(effective_limit))
	} else {
		bind_text(stmt, 2, i32_to_string(effective_limit))
	}
	out := make([dynamic]domain.Agent)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, agent_from_stmt(stmt))
	return out[:], domain.Domain_Error{}
}

agent_save_support_sqlite :: proc(ctx: rawptr, support: domain.Agent_Bridge_Support) -> (domain.Agent_Bridge_Support, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "INSERT INTO agent_bridge_support (agent_id, bridge_id, owner_user_id, enabled, priority, max_instances, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(agent_id, bridge_id) DO UPDATE SET enabled=excluded.enabled, priority=excluded.priority, max_instances=excluded.max_instances, updated_at=excluded.updated_at;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return domain.Agent_Bridge_Support{}, false, domain.domain_error(.Internal_Error, "failed to prepare support save")
	defer sqlite3_finalize(stmt)
	bind_support(stmt, support)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.Agent_Bridge_Support{}, false, domain.domain_error(.Conflict, "support could not be saved")
	return support, true, domain.Domain_Error{}
}

agent_get_support_sqlite :: proc(ctx: rawptr, agent_id, bridge_id: string) -> (domain.Agent_Bridge_Support, bool, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_id, bridge_id, owner_user_id, enabled, priority, max_instances, created_at, updated_at FROM agent_bridge_support WHERE agent_id = ? AND bridge_id = ?;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return domain.Agent_Bridge_Support{}, false, domain.domain_error(.Internal_Error, "failed to prepare support lookup")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, agent_id); bind_text(stmt, 2, bridge_id)
	if sqlite3_step(stmt) != SQLITE_ROW do return domain.Agent_Bridge_Support{}, false, domain.domain_error(.Not_Found, "support not found")
	return support_from_stmt(stmt), true, domain.Domain_Error{}
}

agent_list_support_sqlite :: proc(ctx: rawptr, agent_id: string, owner_user_id: domain.User_ID) -> ([]domain.Agent_Bridge_Support, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_id, bridge_id, owner_user_id, enabled, priority, max_instances, created_at, updated_at FROM agent_bridge_support WHERE agent_id = ? AND owner_user_id = ? ORDER BY priority ASC, updated_at DESC;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare support list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, agent_id); bind_text(stmt, 2, string(owner_user_id))
	out := make([dynamic]domain.Agent_Bridge_Support)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, support_from_stmt(stmt))
	return out[:], domain.Domain_Error{}
}

agent_delete_support_sqlite :: proc(ctx: rawptr, agent_id, bridge_id: string, owner_user_id: domain.User_ID) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "DELETE FROM agent_bridge_support WHERE agent_id = ? AND bridge_id = ? AND owner_user_id = ?;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, domain.domain_error(.Internal_Error, "failed to prepare support delete")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, agent_id); bind_text(stmt, 2, bridge_id); bind_text(stmt, 3, string(owner_user_id))
	if sqlite3_step(stmt) != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "support could not be deleted")
	return true, domain.Domain_Error{}
}

// A delayed status/ready save must not restore a superseded startup generation.
@(private = "file")
AGENT_INSTANCE_SAVE_SQL :: "INSERT INTO agent_instances (agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message, last_applied_seq, run_count, current_task_id, current_task_role, created_at, updated_at, started_at, stopped_at, last_seen_at, kind, configuration_revision, launch_epoch, last_error_json, idle_since, stopped_by, permission_mode, provider_profile, runtime_transport, start_ref, provider_group_id, provider_group_strategy) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?39, ?40) ON CONFLICT(agent_instance_id) DO UPDATE SET configuration_revision=agent_instances.configuration_revision + CASE WHEN agent_instances.provider_profile != excluded.provider_profile OR agent_instances.provider != excluded.provider OR agent_instances.model != excluded.model OR agent_instances.project_id != excluded.project_id OR agent_instances.project_path != excluded.project_path THEN 1 ELSE 0 END, start_ref=excluded.start_ref, display_name=excluded.display_name, provider_profile=excluded.provider_profile, provider=excluded.provider, model=excluded.model, project_id=excluded.project_id, project_path=excluded.project_path, runtime_status=excluded.runtime_status, startup_status=excluded.startup_status, activity_status=excluded.activity_status, status_message=excluded.status_message, last_error_json=excluded.last_error_json, last_applied_seq=excluded.last_applied_seq, run_count=excluded.run_count, current_task_id=excluded.current_task_id, current_task_role=excluded.current_task_role, updated_at=excluded.updated_at, started_at=excluded.started_at, stopped_at=excluded.stopped_at, last_seen_at=excluded.last_seen_at, idle_since=excluded.idle_since, stopped_by=excluded.stopped_by, kind=excluded.kind, launch_epoch=CASE WHEN excluded.run_count>agent_instances.run_count THEN excluded.launch_epoch ELSE agent_instances.launch_epoch END, runtime_transport=CASE WHEN excluded.run_count>agent_instances.run_count THEN excluded.runtime_transport ELSE agent_instances.runtime_transport END, stop_reason=CASE WHEN excluded.run_count>agent_instances.run_count THEN '' ELSE agent_instances.stop_reason END WHERE agent_instances.configuration_revision=excluded.configuration_revision AND (agent_instances.launch_epoch=excluded.launch_epoch OR agent_instances.run_count<excluded.run_count) AND agent_instances.run_count<=excluded.run_count RETURNING configuration_revision, runtime_transport;"

@(private = "file")
AGENT_INSTANCE_SAVE_GUARDED_SQL :: "INSERT INTO agent_instances (agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message, last_applied_seq, run_count, current_task_id, current_task_role, created_at, updated_at, started_at, stopped_at, last_seen_at, kind, configuration_revision, launch_epoch, last_error_json, idle_since, stopped_by, permission_mode, provider_profile, runtime_transport, start_ref, provider_group_id, provider_group_strategy) SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?39, ?40 WHERE EXISTS (SELECT 1 FROM agent_instances WHERE agent_instance_id=?35 AND run_count=?36 AND launch_epoch=?37 AND configuration_revision=?38) ON CONFLICT(agent_instance_id) DO UPDATE SET configuration_revision=agent_instances.configuration_revision + CASE WHEN agent_instances.provider_profile != excluded.provider_profile OR agent_instances.provider != excluded.provider OR agent_instances.model != excluded.model OR agent_instances.project_id != excluded.project_id OR agent_instances.project_path != excluded.project_path THEN 1 ELSE 0 END, start_ref=excluded.start_ref, display_name=excluded.display_name, provider_profile=excluded.provider_profile, provider=excluded.provider, model=excluded.model, project_id=excluded.project_id, project_path=excluded.project_path, runtime_status=excluded.runtime_status, startup_status=excluded.startup_status, activity_status=excluded.activity_status, status_message=excluded.status_message, last_error_json=excluded.last_error_json, last_applied_seq=excluded.last_applied_seq, run_count=excluded.run_count, current_task_id=excluded.current_task_id, current_task_role=excluded.current_task_role, updated_at=excluded.updated_at, started_at=excluded.started_at, stopped_at=excluded.stopped_at, last_seen_at=excluded.last_seen_at, idle_since=excluded.idle_since, stopped_by=excluded.stopped_by, kind=excluded.kind, launch_epoch=CASE WHEN excluded.run_count>agent_instances.run_count THEN excluded.launch_epoch ELSE agent_instances.launch_epoch END, runtime_transport=CASE WHEN excluded.run_count>agent_instances.run_count THEN excluded.runtime_transport ELSE agent_instances.runtime_transport END, stop_reason=CASE WHEN excluded.run_count>agent_instances.run_count THEN '' ELSE agent_instances.stop_reason END WHERE agent_instances.configuration_revision=excluded.configuration_revision  RETURNING configuration_revision, runtime_transport;"

agent_save_instance_sqlite :: proc(ctx: rawptr, instance: domain.Agent_Instance) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
 return agent_save_instance_sqlite_impl(ctx, instance)
}

agent_save_instance_guarded_sqlite :: proc(ctx: rawptr, instance: domain.Agent_Instance, expect_run_count: int, expect_launch_epoch: string, expect_configuration_revision: int) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
 return agent_save_instance_sqlite_impl(ctx, instance, true, expect_run_count, expect_launch_epoch, expect_configuration_revision)
}

agent_save_instance_sqlite_impl :: proc(ctx: rawptr, instance: domain.Agent_Instance, guarded := false, expect_run_count := 0, expect_launch_epoch := "", expect_configuration_revision := 0) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	// Runtime callers snapshot under state_mutex and persist after unlocking.
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	// RETURNING keeps a write statement active at SQLITE_ROW. Keep step, column
	// copies and finalization together so another thread cannot BEGIN/COMMIT
	// between them on the shared handle. Finalize runs before mutex_leave.
	mutex := sqlite3_db_mutex(impl.conn.db)
	sqlite3_mutex_enter(mutex)
	defer sqlite3_mutex_leave(mutex)
	stmt: sqlite3_stmt = nil
 query := AGENT_INSTANCE_SAVE_SQL
 // Guard the source as well as the update, so missing rows cannot be recreated.
 if guarded do query = AGENT_INSTANCE_SAVE_GUARDED_SQL
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return domain.Agent_Instance{}, false, domain.domain_error(.Internal_Error, "failed to prepare instance save")
	defer sqlite3_finalize(stmt)
	bind_instance(stmt, instance)
 if guarded {
  bind_text(stmt,35,instance.agent_instance_id)
  bind_text(stmt,36,i32_to_string(expect_run_count))
  bind_text(stmt,37,expect_launch_epoch)
  bind_text(stmt,38,i32_to_string(expect_configuration_revision))
 }
	// Heartbeats/status updates take the DO UPDATE branch, firing the
	// agent_instances_fts AFTER UPDATE trigger which can hit SQLITE_CORRUPT on fts
	// index drift (see fts_repair.odin) — that is what froze last_seen while the
	// runtime looked "running". Self-heal + retry once, else report accurately.
	rc := step_write_healing(impl.conn, stmt)
	if rc != SQLITE_ROW {
		if rc == SQLITE_CORRUPT do return domain.Agent_Instance{}, false, domain.domain_error(.Internal_Error, "agent instance save failed: search index drift (SQLITE_CORRUPT) — run the FTS reconcile/repair")
		if rc == SQLITE_DONE {
   if guarded do return {},false,{}
   return {},false,domain.domain_error(.Conflict, "agent instance generation changed")
  }
        if rc & 0xff == SQLITE_BUSY || rc & 0xff == SQLITE_LOCKED {
            busy := domain.domain_error(.Bridge_Busy, "agent instance database busy")
            busy.details_json = `{"retry_after_ms":1000}`
            return {}, false, busy
        }
        if rc & 0xff == SQLITE_CONSTRAINT do return {}, false, domain.domain_error(.Validation_Failed, "agent instance constraint rejected")
        return domain.Agent_Instance{}, false, domain.domain_error(.Internal_Error, "agent instance save failed")
	}
	// Inputs are borrowed and the result otherwise aliases them. Never free the
	// caller's runtime_transport here: it can be a literal or remain live in the
	// caller. On snapshot correction ONLY the returned replacement is owned;
	// callers retain/free the original separately (see tracking regression).
	saved := instance
	saved.configuration_revision = string_to_i32(column_text_unowned(stmt, 0))
	if saved.runtime_transport!=column_text_unowned(stmt,1) do saved.runtime_transport=column_text(stmt,1)
	return saved, true, domain.Domain_Error{}
}

agent_get_instance_sqlite :: proc(ctx: rawptr, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	// This lookup feeds authorization or runtime mutation decisions.
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)

	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message, last_applied_seq, run_count, current_task_id, current_task_role, created_at, updated_at, started_at, stopped_at, last_seen_at, kind, configuration_revision, launch_epoch, last_error_json, idle_since, stopped_by, provider_session_id, provider_transcript_path, extension_provider, extension_version, extension_capabilities, extension_last_seen_at, permission_mode, (SELECT a.permission_mode FROM agents a WHERE a.agent_id = agent_instances.agent_id), provider_profile, token_usage_json, token_usage_updated_at, token_total_context_tokens, token_total_est_tool_tokens, token_total_output_tokens, token_runs_counted, COALESCE(token_totals_last_run, -1), runtime_transport, stop_reason, start_ref, runtime_transport_override, provider_group_id, provider_group_strategy, COALESCE(token_total_input_uncached, 0), COALESCE(token_total_cache_read, 0), COALESCE(token_total_cache_write, 0), COALESCE(token_total_consumed_output, 0), COALESCE(token_total_reasoning, 0), COALESCE(token_total_cost_usd_micros, 0), COALESCE(token_cost_reported, 0), COALESCE(token_consumption_runs, 0), COALESCE(token_total_legacy_tokens, 0), COALESCE(token_total_tool_calls, 0) FROM agent_instances WHERE agent_instance_id = ?;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return domain.Agent_Instance{}, false, domain.domain_error(.Internal_Error, "failed to prepare instance lookup")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, domain.domain_error(.Not_Found, "agent instance not found")
	if rc != SQLITE_ROW do return {}, false, domain.domain_error(.Internal_Error, "failed to read agent instance")
	return instance_from_stmt(stmt), true, domain.Domain_Error{}
}

agent_list_instances_by_owner_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, limit: int, cursor: string) -> ([]domain.Agent_Instance, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	effective_limit := limit; if effective_limit <= 0 do effective_limit = 50
	query := "SELECT agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message, last_applied_seq, run_count, current_task_id, current_task_role, created_at, updated_at, started_at, stopped_at, last_seen_at, kind, configuration_revision, launch_epoch, last_error_json, idle_since, stopped_by, provider_session_id, provider_transcript_path, extension_provider, extension_version, extension_capabilities, extension_last_seen_at, permission_mode, (SELECT a.permission_mode FROM agents a WHERE a.agent_id = agent_instances.agent_id), provider_profile, token_usage_json, token_usage_updated_at, token_total_context_tokens, token_total_est_tool_tokens, token_total_output_tokens, token_runs_counted, COALESCE(token_totals_last_run, -1), runtime_transport, stop_reason, start_ref, runtime_transport_override, provider_group_id, provider_group_strategy, COALESCE(token_total_input_uncached, 0), COALESCE(token_total_cache_read, 0), COALESCE(token_total_cache_write, 0), COALESCE(token_total_consumed_output, 0), COALESCE(token_total_reasoning, 0), COALESCE(token_total_cost_usd_micros, 0), COALESCE(token_cost_reported, 0), COALESCE(token_consumption_runs, 0), COALESCE(token_total_legacy_tokens, 0), COALESCE(token_total_tool_calls, 0) FROM agent_instances WHERE kind = 'agent' AND owner_user_id = ? ORDER BY created_at DESC, agent_instance_id DESC LIMIT ?;"
	if cursor != "" do query = "SELECT agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message, last_applied_seq, run_count, current_task_id, current_task_role, created_at, updated_at, started_at, stopped_at, last_seen_at, kind, configuration_revision, launch_epoch, last_error_json, idle_since, stopped_by, provider_session_id, provider_transcript_path, extension_provider, extension_version, extension_capabilities, extension_last_seen_at, permission_mode, (SELECT a.permission_mode FROM agents a WHERE a.agent_id = agent_instances.agent_id), provider_profile, token_usage_json, token_usage_updated_at, token_total_context_tokens, token_total_est_tool_tokens, token_total_output_tokens, token_runs_counted, COALESCE(token_totals_last_run, -1), runtime_transport, stop_reason, start_ref, runtime_transport_override, provider_group_id, provider_group_strategy, COALESCE(token_total_input_uncached, 0), COALESCE(token_total_cache_read, 0), COALESCE(token_total_cache_write, 0), COALESCE(token_total_consumed_output, 0), COALESCE(token_total_reasoning, 0), COALESCE(token_total_cost_usd_micros, 0), COALESCE(token_cost_reported, 0), COALESCE(token_consumption_runs, 0), COALESCE(token_total_legacy_tokens, 0), COALESCE(token_total_tool_calls, 0) FROM agent_instances WHERE kind = 'agent' AND owner_user_id = ? AND created_at < ? ORDER BY created_at DESC, agent_instance_id DESC LIMIT ?;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare instance list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner_user_id))
	if cursor != "" {
		bind_text(stmt, 2, cursor)
		bind_text(stmt, 3, i32_to_string(effective_limit))
	} else {
		bind_text(stmt, 2, i32_to_string(effective_limit))
	}
	out := make([dynamic]domain.Agent_Instance)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, instance_from_stmt(stmt))
	return out[:], domain.Domain_Error{}
}

agent_list_instances_by_bridge_sqlite :: proc(ctx: rawptr, bridge_id: string) -> ([]domain.Agent_Instance, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message, last_applied_seq, run_count, current_task_id, current_task_role, created_at, updated_at, started_at, stopped_at, last_seen_at, kind, configuration_revision, launch_epoch, last_error_json, idle_since, stopped_by, provider_session_id, provider_transcript_path, extension_provider, extension_version, extension_capabilities, extension_last_seen_at, permission_mode, (SELECT a.permission_mode FROM agents a WHERE a.agent_id = agent_instances.agent_id), provider_profile, token_usage_json, token_usage_updated_at, token_total_context_tokens, token_total_est_tool_tokens, token_total_output_tokens, token_runs_counted, COALESCE(token_totals_last_run, -1), runtime_transport, stop_reason, start_ref, runtime_transport_override, provider_group_id, provider_group_strategy, COALESCE(token_total_input_uncached, 0), COALESCE(token_total_cache_read, 0), COALESCE(token_total_cache_write, 0), COALESCE(token_total_consumed_output, 0), COALESCE(token_total_reasoning, 0), COALESCE(token_total_cost_usd_micros, 0), COALESCE(token_cost_reported, 0), COALESCE(token_consumption_runs, 0), COALESCE(token_total_legacy_tokens, 0), COALESCE(token_total_tool_calls, 0) FROM agent_instances WHERE kind = 'agent' AND bridge_id = ? ORDER BY updated_at DESC;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare bridge instance list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, bridge_id)
	out := make([dynamic]domain.Agent_Instance)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, instance_from_stmt(stmt))
	return out[:], domain.Domain_Error{}
}

agent_list_instances_by_chain_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, chain_id: string) -> ([]domain.Agent_Instance, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message, last_applied_seq, run_count, current_task_id, current_task_role, created_at, updated_at, started_at, stopped_at, last_seen_at, kind, configuration_revision, launch_epoch, last_error_json, idle_since, stopped_by, provider_session_id, provider_transcript_path, extension_provider, extension_version, extension_capabilities, extension_last_seen_at, permission_mode, (SELECT a.permission_mode FROM agents a WHERE a.agent_id = agent_instances.agent_id), provider_profile, token_usage_json, token_usage_updated_at, token_total_context_tokens, token_total_est_tool_tokens, token_total_output_tokens, token_runs_counted, COALESCE(token_totals_last_run, -1), runtime_transport, stop_reason, start_ref, runtime_transport_override, provider_group_id, provider_group_strategy, COALESCE(token_total_input_uncached, 0), COALESCE(token_total_cache_read, 0), COALESCE(token_total_cache_write, 0), COALESCE(token_total_consumed_output, 0), COALESCE(token_total_reasoning, 0), COALESCE(token_total_cost_usd_micros, 0), COALESCE(token_cost_reported, 0), COALESCE(token_consumption_runs, 0), COALESCE(token_total_legacy_tokens, 0), COALESCE(token_total_tool_calls, 0) FROM agent_instances WHERE kind = 'agent' AND owner_user_id = ? AND chain_id = ? ORDER BY created_at DESC, agent_instance_id DESC;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare chain instance list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner_user_id))
	bind_text(stmt, 2, chain_id)
	out := make([dynamic]domain.Agent_Instance)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, instance_from_stmt(stmt))
	return out[:], domain.Domain_Error{}
}

agent_list_active_runtime_instances_sqlite :: proc(ctx: rawptr) -> ([]domain.Agent_Instance, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message, last_applied_seq, run_count, current_task_id, current_task_role, created_at, updated_at, started_at, stopped_at, last_seen_at, kind, configuration_revision, launch_epoch, last_error_json, idle_since, stopped_by, provider_session_id, provider_transcript_path, extension_provider, extension_version, extension_capabilities, extension_last_seen_at, permission_mode, (SELECT a.permission_mode FROM agents a WHERE a.agent_id = agent_instances.agent_id), provider_profile, token_usage_json, token_usage_updated_at, token_total_context_tokens, token_total_est_tool_tokens, token_total_output_tokens, token_runs_counted, COALESCE(token_totals_last_run, -1), runtime_transport, stop_reason, start_ref, runtime_transport_override, provider_group_id, provider_group_strategy, COALESCE(token_total_input_uncached, 0), COALESCE(token_total_cache_read, 0), COALESCE(token_total_cache_write, 0), COALESCE(token_total_consumed_output, 0), COALESCE(token_total_reasoning, 0), COALESCE(token_total_cost_usd_micros, 0), COALESCE(token_cost_reported, 0), COALESCE(token_consumption_runs, 0), COALESCE(token_total_legacy_tokens, 0), COALESCE(token_total_tool_calls, 0) FROM agent_instances WHERE kind = 'agent' AND runtime_status IN ('running','idle','busy','launching','starting','stopping','blocked') ORDER BY last_seen_at ASC;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare active runtime instance list")
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Agent_Instance)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, instance_from_stmt(stmt))
	return out[:], domain.Domain_Error{}
}

bind_agent :: proc(stmt: sqlite3_stmt, agent: domain.Agent) {
	bind_text(stmt, 1, agent.agent_id); bind_text(stmt, 2, string(agent.owner_user_id)); bind_text(stmt, 3, agent.name); bind_text(stmt, 4, agent.slug); bind_text(stmt, 5, agent.template_id); bind_text(stmt, 6, agent.instructions); bind_text(stmt, 7, domain.agent_state_string(agent.state)); bind_text(stmt, 8, agent.created_at); bind_text(stmt, 9, agent.updated_at); bind_text(stmt, 10, domain.agent_permission_mode_normalize(agent.permission_mode)); sqlite3_bind_int64(stmt, 11, i64(agent.memory_budget_bytes))
}

bind_support :: proc(stmt: sqlite3_stmt, s: domain.Agent_Bridge_Support) {
	bind_text(stmt, 1, s.agent_id); bind_text(stmt, 2, s.bridge_id); bind_text(stmt, 3, string(s.owner_user_id)); bind_text(stmt, 4, "1" if s.enabled else "0"); bind_text(stmt, 5, i32_to_string(s.priority)); bind_text(stmt, 6, i32_to_string(s.max_instances)); bind_text(stmt, 7, s.created_at); bind_text(stmt, 8, s.updated_at)
}

agent_from_stmt :: proc(stmt: sqlite3_stmt) -> domain.Agent {
	return domain.Agent{agent_id = column_text(stmt, 0), owner_user_id = domain.User_ID(column_text(stmt, 1)), name = column_text(stmt, 2), slug = column_text(stmt, 3), template_id = column_text(stmt, 4), instructions = column_text(stmt, 5), state = agent_state_from_string(column_text_unowned(stmt, 6)), created_at = column_text(stmt, 7), updated_at = column_text(stmt, 8), permission_mode = domain.agent_permission_mode_normalize(column_text_unowned(stmt, 9)), memory_budget_bytes = int(sqlite3_column_int64(stmt, 10))}
}

support_from_stmt :: proc(stmt: sqlite3_stmt) -> domain.Agent_Bridge_Support {
	return domain.Agent_Bridge_Support{agent_id = column_text(stmt, 0), bridge_id = column_text(stmt, 1), owner_user_id = domain.User_ID(column_text(stmt, 2)), enabled = column_text_unowned(stmt, 3) == "1", priority = string_to_i32(column_text_unowned(stmt, 4)), max_instances = string_to_i32(column_text_unowned(stmt, 5)), created_at = column_text(stmt, 6), updated_at = column_text(stmt, 7)}
}

bind_instance :: proc(stmt: sqlite3_stmt, inst: domain.Agent_Instance) {
	bind_text(stmt, 1, inst.agent_instance_id); bind_text(stmt, 2, string(inst.owner_user_id)); bind_text(stmt, 3, inst.agent_id); bind_text(stmt, 4, inst.bridge_id); bind_text(stmt, 5, inst.display_name); bind_text(stmt, 6, inst.provider); bind_text(stmt, 7, inst.model); bind_text(stmt, 8, string(inst.project_id)); bind_text(stmt, 9, inst.project_path); bind_text(stmt, 10, inst.chain_id); bind_text(stmt, 11, inst.conversation_id); bind_text(stmt, 12, inst.runtime_status); bind_text(stmt, 13, inst.startup_status); bind_text(stmt, 14, inst.activity_status); bind_text(stmt, 15, inst.status_message); bind_text(stmt, 16, i32_to_string(inst.last_applied_seq)); bind_text(stmt, 17, i32_to_string(inst.run_count)); bind_text(stmt, 18, inst.current_task_id); bind_text(stmt, 19, domain.current_task_role_string(inst.current_task_role)); bind_text(stmt, 20, inst.created_at); bind_text(stmt, 21, inst.updated_at); bind_text(stmt, 22, inst.started_at); bind_text(stmt, 23, inst.stopped_at); bind_text(stmt, 24, inst.last_seen_at); bind_text(stmt, 25, "agent" if inst.kind == "" else inst.kind); bind_text(stmt, 26, i32_to_string(inst.configuration_revision)); bind_text(stmt, 27, inst.launch_epoch); bind_text(stmt, 28, inst.last_error_json); bind_text(stmt, 29, inst.idle_since); bind_text(stmt, 30, inst.stopped_by); bind_text(stmt, 31, domain.agent_instance_permission_mode_normalize(inst.permission_mode))
	bind_text(stmt,32,domain.profile_effective_id(inst.provider,inst.provider_profile))
	bind_text(stmt,33,inst.runtime_transport if inst.runtime_transport!="" else "pty")
	bind_text(stmt,34,inst.start_ref)
	// The group columns are written on insert only (?39/?40 leave ?35..?38 to the
	// guarded save's fence); later changes go through
	// agent_set_instance_provider_group, so a stale row cannot undo one.
	bind_text(stmt,39,inst.provider_group_id)
	bind_text(stmt,40,domain.provider_group_strategy_normalize(inst.provider_group_strategy))
}

instance_from_stmt :: proc(stmt: sqlite3_stmt) -> domain.Agent_Instance {
	inst := domain.Agent_Instance{start_ref=column_text(stmt,48),runtime_transport=column_text(stmt,46),stop_reason=column_text(stmt,47),provider_profile=column_text(stmt,38),agent_instance_id = column_text(stmt, 0), owner_user_id = domain.User_ID(column_text(stmt, 1)), agent_id = column_text(stmt, 2), bridge_id = column_text(stmt, 3), display_name = column_text(stmt, 4), provider = column_text(stmt, 5), model = column_text(stmt, 6), project_id = domain.Project_ID(column_text(stmt, 7)), project_path = column_text(stmt, 8), chain_id = column_text(stmt, 9), conversation_id = column_text(stmt, 10), runtime_status = column_text(stmt, 11), startup_status = column_text(stmt, 12), activity_status = column_text(stmt, 13), status_message = column_text(stmt, 14), last_applied_seq = string_to_i32(column_text_unowned(stmt, 15)), run_count = string_to_i32(column_text_unowned(stmt, 16)), current_task_id = column_text(stmt, 17), current_task_role = domain.current_task_role_from_string(column_text_unowned(stmt, 18)), created_at = column_text(stmt, 19), updated_at = column_text(stmt, 20), started_at = column_text(stmt, 21), stopped_at = column_text(stmt, 22), last_seen_at = column_text(stmt, 23), kind = column_text(stmt, 24), configuration_revision = string_to_i32(column_text_unowned(stmt, 25)), launch_epoch = column_text(stmt, 26), last_error_json = column_text(stmt, 27), idle_since = column_text(stmt, 28), stopped_by = column_text(stmt, 29), provider_session_id = column_text(stmt, 30), provider_transcript_path = column_text(stmt, 31), extension_provider = column_text(stmt, 32), extension_version = column_text(stmt, 33), extension_capabilities = column_text(stmt, 34), extension_last_seen_at = column_text(stmt, 35), permission_mode = domain.agent_instance_permission_mode_normalize(column_text_unowned(stmt, 36)), agent_permission_mode = domain.agent_permission_mode_normalize(column_text_unowned(stmt, 37))}
	instance_token_columns_from_stmt(&inst, stmt, 39)
	inst.runtime_transport_override = domain.runtime_transport_override_normalize(column_text_unowned(stmt, 49))
	inst.provider_group_id = column_text(stmt, 50)
	inst.provider_group_strategy = domain.provider_group_strategy_normalize(column_text_unowned(stmt, 51))
	instance_consumption_columns_from_stmt(&inst, stmt, 52)
	return inst
}

// instance_token_columns_from_stmt reads the T3r token columns starting at col:
// token_usage_json, token_usage_updated_at, then the five nullable totals
// (token_totals_last_run selected as COALESCE(…, -1)).
instance_token_columns_from_stmt :: proc(inst: ^domain.Agent_Instance, stmt: sqlite3_stmt, col: i32) {
	inst.token_usage_json = column_text(stmt, int(col))
	inst.token_usage_updated_at = column_text(stmt, int(col) + 1)
	// The SELECT maps a NULL token_totals_last_run (nothing counted yet) to -1.
	last_run := sqlite3_column_int64(stmt, col + 6)
	inst.has_token_totals = last_run >= 0
	if !inst.has_token_totals do return
	inst.token_total_context_tokens = sqlite3_column_int64(stmt, col + 2)
	inst.token_total_est_tool_tokens = sqlite3_column_int64(stmt, col + 3)
	inst.token_total_output_tokens = sqlite3_column_int64(stmt, col + 4)
	inst.token_runs_counted = int(sqlite3_column_int64(stmt, col + 5))
	inst.token_totals_last_run = int(last_run)
}

// instance_consumption_columns_from_stmt reads the migration-353 consumption
// totals and the migration-357 tool-call total starting at col (each selected
// as COALESCE(…, 0)).
instance_consumption_columns_from_stmt :: proc(inst: ^domain.Agent_Instance, stmt: sqlite3_stmt, col: i32) {
	inst.token_total_input_uncached = sqlite3_column_int64(stmt, col)
	inst.token_total_cache_read = sqlite3_column_int64(stmt, col + 1)
	inst.token_total_cache_write = sqlite3_column_int64(stmt, col + 2)
	inst.token_total_consumed_output = sqlite3_column_int64(stmt, col + 3)
	inst.token_total_reasoning = sqlite3_column_int64(stmt, col + 4)
	inst.token_total_cost_usd_micros = sqlite3_column_int64(stmt, col + 5)
	inst.token_cost_reported = int(sqlite3_column_int64(stmt, col + 6))
	inst.token_consumption_runs = int(sqlite3_column_int64(stmt, col + 7))
	inst.token_total_legacy_tokens = sqlite3_column_int64(stmt, col + 8)
	inst.token_total_tool_calls = sqlite3_column_int64(stmt, col + 9)
}

// agent_touch_user_activity_sqlite: monotonic (RFC 3339 UTC stamps compare
// lexically), so a late writer with an older stamp never moves it back.
agent_touch_user_activity_sqlite :: proc(ctx: rawptr, instance_id, at: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	if instance_id == "" || at == "" do return false, {}
	stmt: sqlite3_stmt = nil
	query := "UPDATE agent_instances SET user_activity_at = ?1 WHERE agent_instance_id = ?2 AND user_activity_at < ?1;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, domain.domain_error(.Internal_Error, "failed to prepare user activity update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, at); bind_text(stmt, 2, instance_id)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "user activity could not be saved")
	return changes > 0, {}
}

// agent_set_stop_reason_sqlite records why the Hub stopped the instance. The
// upsert clears it when the next run starts (run_count increases).
agent_set_stop_reason_sqlite :: proc(ctx: rawptr, instance_id, reason: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "UPDATE agent_instances SET stop_reason = ?1 WHERE agent_instance_id = ?2;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, domain.domain_error(.Internal_Error, "failed to prepare stop reason update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, reason); bind_text(stmt, 2, instance_id)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "stop reason could not be saved")
	return changes > 0, {}
}

agent_set_provider_group_sqlite :: proc(ctx: rawptr, instance_id, provider_group_id, strategy: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "UPDATE agent_instances SET provider_group_id = ?1, provider_group_strategy = ?2 WHERE agent_instance_id = ?3;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, domain.domain_error(.Internal_Error, "failed to prepare provider group update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, provider_group_id); bind_text(stmt, 2, domain.provider_group_strategy_normalize(strategy)); bind_text(stmt, 3, instance_id)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "provider group could not be saved")
	return changes > 0, {}
}

agent_get_user_activity_sqlite :: proc(ctx: rawptr, instance_id: string) -> (string, bool, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT user_activity_at FROM agent_instances WHERE agent_instance_id = ?;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return "", false, domain.domain_error(.Internal_Error, "failed to prepare user activity lookup")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id)
	if sqlite3_step(stmt) != SQLITE_ROW do return "", false, {}
	return column_text(stmt, 0), true, {}
}

agent_update_token_usage_sqlite :: proc(ctx: rawptr, instance_id, bridge_id, usage_json, updated_at: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	return agent_update_token_usage_on(impl.conn.db, instance_id, bridge_id, usage_json, updated_at)
}

// agent_update_token_usage_on is the snapshot UPDATE, shared with
// agent_apply_token_frame_sqlite (which runs it inside its transaction).
agent_update_token_usage_on :: proc(db: sqlite3, instance_id, bridge_id, usage_json, updated_at: string) -> (bool, domain.Domain_Error) {
	stmt: sqlite3_stmt = nil
	// An unchanged snapshot (status frames repeat it) is not rewritten, so
	// changes=0 also tells the caller there is nothing to announce.
	query := "UPDATE agent_instances SET token_usage_json = ?1, token_usage_updated_at = ?2 WHERE agent_instance_id = ?3 AND bridge_id = ?4 AND kind = 'agent' AND COALESCE(token_usage_json, '') != ?1;"
	if sqlite3_prepare_v2(db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, domain.domain_error(.Internal_Error, "failed to prepare token usage update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, usage_json); bind_text(stmt, 2, updated_at); bind_text(stmt, 3, instance_id); bind_text(stmt, 4, bridge_id)
	rc, changes := step_changes(db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "token usage could not be saved")
	return changes > 0, {}
}

// agent_add_token_totals_sqlite: one conditional UPDATE is the exactly-once
// guard, so a replayed or retried final for an already-counted run is a no-op
// and a run the hub never launched (beyond run_count) is refused. The run's
// consumption and cost (when it carried any) ride on the same UPDATE, else its
// context + output is added to the legacy figure, so either way it counts once.
agent_add_token_totals_sqlite :: proc(ctx: rawptr, instance_id, bridge_id: string, run_count: int, totals: domain.Agent_Token_Run_Totals) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	return agent_add_token_totals_on(impl.conn.db, instance_id, bridge_id, run_count, totals)
}

// agent_add_token_totals_on is the guarded totals UPDATE, shared with
// agent_apply_token_frame_sqlite: its result is the lifetime guard that bucket
// writes of a final or promotion follow (plan 4.1.1).
agent_add_token_totals_on :: proc(db: sqlite3, instance_id, bridge_id: string, run_count: int, totals: domain.Agent_Token_Run_Totals) -> (bool, domain.Domain_Error) {
	if run_count <= 0 do return false, {}
	stmt: sqlite3_stmt = nil
	query := "UPDATE agent_instances SET token_total_context_tokens = COALESCE(token_total_context_tokens, 0) + ?1, token_total_est_tool_tokens = COALESCE(token_total_est_tool_tokens, 0) + ?2, token_total_output_tokens = COALESCE(token_total_output_tokens, 0) + ?3, token_runs_counted = COALESCE(token_runs_counted, 0) + 1, token_totals_last_run = ?4, " +
		"token_total_input_uncached = COALESCE(token_total_input_uncached, 0) + ?7, token_total_cache_read = COALESCE(token_total_cache_read, 0) + ?8, token_total_cache_write = COALESCE(token_total_cache_write, 0) + ?9, token_total_consumed_output = COALESCE(token_total_consumed_output, 0) + ?10, token_total_reasoning = COALESCE(token_total_reasoning, 0) + ?11, token_total_cost_usd_micros = COALESCE(token_total_cost_usd_micros, 0) + ?12, token_cost_reported = COALESCE(token_cost_reported, 0) | ?13, token_consumption_runs = COALESCE(token_consumption_runs, 0) + ?14, token_total_legacy_tokens = COALESCE(token_total_legacy_tokens, 0) + ?15, token_total_tool_calls = COALESCE(token_total_tool_calls, 0) + ?16 " +
		"WHERE agent_instance_id = ?5 AND bridge_id = ?6 AND kind = 'agent' AND COALESCE(token_totals_last_run, 0) < ?4 AND ?4 <= run_count;"
	if sqlite3_prepare_v2(db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, domain.domain_error(.Internal_Error, "failed to prepare token totals update")
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, max(totals.context_tokens, 0)); sqlite3_bind_int64(stmt, 2, max(totals.est_tool_tokens, 0)); sqlite3_bind_int64(stmt, 3, max(totals.output_tokens, 0)); sqlite3_bind_int64(stmt, 4, i64(run_count))
	bind_text(stmt, 5, instance_id); bind_text(stmt, 6, bridge_id)
	c: domain.Agent_Token_Consumption
	consumption_runs, cost_flags, legacy: i64
	if totals.has_consumption {
		c = totals.consumption
		consumption_runs, cost_flags = 1, i64(domain.agent_token_cost_flags(c))
	} else {
		legacy = max(domain.agent_token_run_legacy_tokens(totals), 0)
	}
	sqlite3_bind_int64(stmt, 7, max(c.input, 0)); sqlite3_bind_int64(stmt, 8, max(c.cache_read, 0)); sqlite3_bind_int64(stmt, 9, max(c.cache_write, 0))
	sqlite3_bind_int64(stmt, 10, max(c.output, 0)); sqlite3_bind_int64(stmt, 11, max(c.reasoning, 0)); sqlite3_bind_int64(stmt, 12, max(c.cost_usd_micros, 0))
	sqlite3_bind_int64(stmt, 13, cost_flags); sqlite3_bind_int64(stmt, 14, consumption_runs); sqlite3_bind_int64(stmt, 15, legacy)
	sqlite3_bind_int64(stmt, 16, max(totals.tool_calls, 0))
	rc, changes := step_changes(db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "token totals could not be saved")
	return changes > 0, {}
}

agent_state_from_string :: proc(state: string) -> domain.Agent_State { if state == "archived" do return .Archived; return .Active }
i32_to_string :: proc(v: int) -> string { return fmt.tprintf("%d", v) }
string_to_i32 :: proc(v: string) -> int { parsed, ok := strconv.parse_int(v); if !ok do return 0; return int(parsed) }

// Tool relay identity reads deliberately project only bounded routing metadata.
agent_tool_instance_from_stmt :: proc(stmt: sqlite3_stmt) -> domain.Agent_Instance {
    return domain.Agent_Instance{agent_instance_id = column_text(stmt,0), owner_user_id = domain.User_ID(column_text(stmt,1)),
        agent_id = column_text(stmt,2), bridge_id = column_text(stmt,3), display_name = column_text(stmt,4),
        chain_id = column_text(stmt,5), runtime_status = column_text(stmt,6), run_count = string_to_i32(column_text_unowned(stmt,7))}
}
agent_get_tool_instance_sqlite :: proc(ctx: rawptr, id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
    impl := (^Agent_Repo_SQLite)(ctx)
    stmt: sqlite3_stmt
    query := "SELECT CASE WHEN length(cast(agent_instance_id AS BLOB))<=64 THEN agent_instance_id ELSE '' END,CASE WHEN length(cast(owner_user_id AS BLOB))<=512 THEN owner_user_id ELSE '' END,CASE WHEN length(cast(agent_id AS BLOB))<=64 THEN agent_id ELSE '' END,CASE WHEN length(cast(bridge_id AS BLOB))<=64 THEN bridge_id ELSE '' END,substr(display_name,1,128),CASE WHEN length(cast(chain_id AS BLOB))<=64 THEN chain_id ELSE '' END,runtime_status,run_count FROM agent_instances WHERE agent_instance_id=? LIMIT 1;"
    if sqlite3_prepare_v2(impl.conn.db,cstring(raw_data(query)),-1,&stmt,nil) != SQLITE_OK do return {},false,domain.domain_error(.Internal_Error,"tool routing query failed")
    defer sqlite3_finalize(stmt)
    bind_text(stmt,1,id)
    if sqlite3_step(stmt) != SQLITE_ROW do return {},false,{}
    return agent_tool_instance_from_stmt(stmt),true,{}
}
agent_list_tool_instances_by_chain_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, chain: string) -> ([]domain.Agent_Instance, domain.Domain_Error) {
    impl := (^Agent_Repo_SQLite)(ctx)
    stmt: sqlite3_stmt
    query := "SELECT CASE WHEN length(cast(agent_instance_id AS BLOB))<=64 THEN agent_instance_id ELSE '' END,CASE WHEN length(cast(owner_user_id AS BLOB))<=512 THEN owner_user_id ELSE '' END,CASE WHEN length(cast(agent_id AS BLOB))<=64 THEN agent_id ELSE '' END,CASE WHEN length(cast(bridge_id AS BLOB))<=64 THEN bridge_id ELSE '' END,substr(display_name,1,128),CASE WHEN length(cast(chain_id AS BLOB))<=64 THEN chain_id ELSE '' END,runtime_status,run_count FROM agent_instances WHERE kind='agent' AND owner_user_id=? AND chain_id=? ORDER BY agent_instance_id LIMIT 257;"
    if sqlite3_prepare_v2(impl.conn.db,cstring(raw_data(query)),-1,&stmt,nil) != SQLITE_OK do return nil,domain.domain_error(.Internal_Error,"tool roster query failed")
    defer sqlite3_finalize(stmt)
    bind_text(stmt,1,string(owner)); bind_text(stmt,2,chain)
    out := make([dynamic]domain.Agent_Instance)
    for sqlite3_step(stmt) == SQLITE_ROW do append(&out,agent_tool_instance_from_stmt(stmt))
    return out[:],{}
}

// Columns read by instance_from_stmt, shared by instance list queries.
AGENT_INSTANCE_SELECT_SQL :: "SELECT agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message, last_applied_seq, run_count, current_task_id, current_task_role, created_at, updated_at, started_at, stopped_at, last_seen_at, kind, configuration_revision, launch_epoch, last_error_json, idle_since, stopped_by, provider_session_id, provider_transcript_path, extension_provider, extension_version, extension_capabilities, extension_last_seen_at, permission_mode, (SELECT a.permission_mode FROM agents a WHERE a.agent_id = agent_instances.agent_id), provider_profile, token_usage_json, token_usage_updated_at, token_total_context_tokens, token_total_est_tool_tokens, token_total_output_tokens, token_runs_counted, COALESCE(token_totals_last_run, -1), runtime_transport, stop_reason, start_ref, runtime_transport_override, provider_group_id, provider_group_strategy, COALESCE(token_total_input_uncached, 0), COALESCE(token_total_cache_read, 0), COALESCE(token_total_cache_write, 0), COALESCE(token_total_consumed_output, 0), COALESCE(token_total_reasoning, 0), COALESCE(token_total_cost_usd_micros, 0), COALESCE(token_cost_reported, 0), COALESCE(token_consumption_runs, 0), COALESCE(token_total_legacy_tokens, 0), COALESCE(token_total_tool_calls, 0) FROM agent_instances"
ACTION_INSTANCE_LOOKUP_SQL :: AGENT_INSTANCE_SELECT_SQL + " WHERE kind = 'agent' AND owner_user_id = ? AND agent_id = ? AND bridge_id = ? ORDER BY created_at DESC, agent_instance_id DESC;"
// Every filter is a WHERE term, so pages are exact for any owner size.
// Owner plus agent_id/bridge_id seek action_instances_owner_agent_bridge;
// other shapes search its owner prefix rather than scanning the table.
agent_instances_filtered_sql :: proc(filter: iface.Agent_Instance_Filter, has_cursor: bool, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, AGENT_INSTANCE_SELECT_SQL)
	strings.write_string(&b, " WHERE kind = 'agent' AND owner_user_id = ?")
	if filter.agent_id != "" do strings.write_string(&b, " AND agent_id = ?")
	if filter.bridge_id != "" do strings.write_string(&b, " AND bridge_id = ?")
	if filter.project_id != "" do strings.write_string(&b, " AND project_id = ?")
	if filter.name != "" do strings.write_string(&b, " AND (display_name = ? COLLATE NOCASE OR agent_id IN (SELECT agent_id FROM agents WHERE owner_user_id = agent_instances.owner_user_id AND name = ? COLLATE NOCASE))")
	if len(filter.runtime_statuses) > 0 {
		strings.write_string(&b, " AND runtime_status IN (")
		for _, k in filter.runtime_statuses { if k > 0 do strings.write_byte(&b, ','); strings.write_byte(&b, '?') }
		strings.write_byte(&b, ')')
	}
	if has_cursor do strings.write_string(&b, " AND created_at < ?")
	strings.write_string(&b, " ORDER BY created_at DESC, agent_instance_id DESC LIMIT ?;")
	return strings.to_string(b)
}

agent_list_instances_filtered_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, filter: iface.Agent_Instance_Filter, limit: int, cursor: string) -> ([]domain.Agent_Instance, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	effective_limit := limit; if effective_limit <= 0 do effective_limit = 50
	query := agent_instances_filtered_sql(filter, cursor != "")
	if sqlite3_prepare_v2(impl.conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare filtered instance list")
	defer sqlite3_finalize(stmt)
	// Plain ? only, bound in the order agent_instances_filtered_sql writes them.
	n := 1
	bind_text(stmt, n, string(owner_user_id)); n += 1
	if filter.agent_id != "" { bind_text(stmt, n, filter.agent_id); n += 1 }
	if filter.bridge_id != "" { bind_text(stmt, n, filter.bridge_id); n += 1 }
	if filter.project_id != "" { bind_text(stmt, n, filter.project_id); n += 1 }
	if filter.name != "" { bind_text(stmt, n, filter.name); bind_text(stmt, n+1, filter.name); n += 2 }
	for status in filter.runtime_statuses { bind_text(stmt, n, status); n += 1 }
	if cursor != "" { bind_text(stmt, n, cursor); n += 1 }
	bind_text(stmt, n, i32_to_string(effective_limit))
	out := make([dynamic]domain.Agent_Instance)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {
			for &row in out do domain.agent_instance_destroy(&row)
			delete(out)
			return nil, domain.domain_error(.Internal_Error, "failed filtered instance list")
		}
		append(&out, instance_from_stmt(stmt))
	}
	return out[:], domain.Domain_Error{}
}

agent_list_action_instances_sqlite :: proc(ctx: rawptr, owner:domain.User_ID, agent_id, bridge_id: string) -> ([]domain.Agent_Instance, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := ACTION_INSTANCE_LOOKUP_SQL
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare bridge instance list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner)); bind_text(stmt, 2, agent_id); bind_text(stmt, 3, bridge_id)
	out := make([dynamic]domain.Agent_Instance)
	for {
  rc:=sqlite3_step(stmt)
  if rc==SQLITE_DONE do break
  if rc!=SQLITE_ROW {
   for &row in out do domain.agent_instance_destroy(&row)
   delete(out)
   return nil,domain.domain_error(.Internal_Error,"failed action instance lookup")
  }
  append(&out,instance_from_stmt(stmt))
 }
	return out[:], domain.Domain_Error{}
}
