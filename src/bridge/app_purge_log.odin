package main

import "core:encoding/json"
import "core:os"
import "core:sync"
import ws "odin_test:lib/ws"

App_Purge_Log_Wire :: struct {
	command_id, app_id, env_id, session_id: string,
}

bridge_hub_handle_app_purge_log :: proc(conn: ^ws.Connection, text: string) {
	body: App_Purge_Log_Wire
	code := "invalid_payload"
	if json.unmarshal(transmute([]byte)text, &body, .JSON, context.temp_allocator) == nil {
		code = app_sessions_known()
		if code == "" {
			dir := bridge_shell_output_dir()
			defer delete(dir)
			code = app_purge_log(&bridge_shell_session_map, dir, body)
		}
	}
	app_reply(conn, struct {type, command_id: string, ok: bool, error: Bridge_Result_Error}{
		"app_purge_log_result", body.command_id, code == "", app_error(code),
	})
}

app_purge_log :: proc(m: ^Bridge_Shell_Session_Map, dir: string, body: App_Purge_Log_Wire) -> string {
	if !bridge_app_id_valid(body.app_id) || !bridge_app_id_valid(body.env_id) || !bridge_app_id_valid(body.session_id) do return "invalid_payload"
	// The Hub supplies an owner-scoped app process id. A terminal session may have
	// only its output file left across restarts. When present, also check its identity.
	sync.mutex_guard(&m.mu)
	if s, known := m.sessions[body.session_id]; known {
		if s.kind != .App || s.app.app_id != body.app_id || s.app.env_id != body.env_id do return "app_session_mismatch"
		if !bridge_shell_session_status_is_terminal(s.status) do return "app_volume_in_use"
	}
	spec := bridge_app_join(dir, "/", body.session_id, ".json")
	// A spec can mean that a still-running process hasn't arrived in the in-memory inventory yet.
	_, stat_err := os.stat(spec, context.temp_allocator)
	if stat_err == nil do return "app_volume_in_use"
	if stat_err != .Not_Exist do return "app_log_delete_failed"
	path := bridge_app_join(dir, "/", body.session_id, BRIDGE_SHELL_OUTPUT_SUFFIX)
	if err := os.remove(path); err != nil && err != .Not_Exist do return "app_log_delete_failed"
	tomb := bridge_app_join(dir, "/", body.session_id, BRIDGE_SHELL_TOMBSTONE_SUFFIX)
	if err := os.remove(tomb); err != nil && err != .Not_Exist do return "app_log_delete_failed"
	return ""
}
