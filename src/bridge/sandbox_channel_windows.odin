#+build windows
package main

import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"

// Sandboxed agents run only on Linux bridges in M1 (docs/specs/sandboxed-agents.md);
// no channel ever exists on Windows, so any channel caller is refused.
bridge_sandbox_channel_admit :: proc(conn: ^Caller_Conn, method, params: string) -> (out_params: string, refused: bool, message: string) {
	return "", true, "sandboxed agents are not supported on this platform"
}

bridge_sandbox_request_is_channel :: proc() -> bool { return false }

bridge_sandbox_detect :: proc() {}
bridge_sandbox_prepare_launch :: proc(instance_id, command_json, agent_token, run_dir, provider: string) -> bool { return false }
bridge_sandbox_spawn_argv :: proc(instance_id: string, agent_argv: []string, env: []string = nil, allocator := context.allocator) -> (argv: []string, outcome: Sandbox_Spawn_Outcome) { return nil, .Host }
bridge_sandbox_try_attach :: proc(line: string, caller: ^Caller_Conn, client: local_socket.Socket) -> Sandbox_Attach_Outcome {
	method := bridge_local_extract_json_string(line, "method", "")
	defer bridge_local_free_extracted(method)
	return .Refused if method == contracts.SANDBOX_ATTACH_METHOD || method == contracts.SANDBOX_PRE_STOP_METHOD else .Not_Attach
}
bridge_sandbox_forget_launch :: proc(instance_id: string) {}
bridge_sandbox_load_project_policy :: proc(instance_id, project_path: string) -> (bool, string) { return false, "sandboxed agents are not supported on this platform" }
bridge_sandbox_launch_active :: proc(instance_id: string) -> bool { return false }
bridge_sandbox_on_stop :: proc(instance_id: string) {}
bridge_sandbox_reap_orphans_async :: proc() {}
Sandbox_Pending_Advance :: struct { repo, task_id, start, head: string }
bridge_sandbox_enrich_lease_params :: proc(method, params, instance_id: string) -> (out: string, refused: string, advance: Sandbox_Pending_Advance) { return "", "sandboxed agents are not supported on this platform", {} }
bridge_sandbox_after_submit :: proc(a: Sandbox_Pending_Advance) -> (bool, string) { return true, "" }
bridge_sandbox_box_pack :: proc(pack_json: string) -> (string, bool) { return pack_json, false }
bridge_sandbox_lease_pack_for_box :: proc(instance_id, body: string) -> (out: string, reason: string) { return "", "sandboxed agents are not supported on this platform" }
bridge_sandbox_set_repo :: proc(instance_id, project_path: string) {}
bridge_sandbox_on_box_exit :: proc(instance_id: string) {}
bridge_sandbox_access_handle_revoked :: proc(text: string) -> bool { return false }
