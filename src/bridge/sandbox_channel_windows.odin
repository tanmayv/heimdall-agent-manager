#+build windows
package main

import local_socket "odin_test:lib/local_socket"

// Sandboxed agents run only on Linux bridges in M1 (docs/specs/sandboxed-agents.md);
// no channel ever exists on Windows, so any channel caller is refused.
bridge_sandbox_channel_admit :: proc(conn: ^Caller_Conn, method, params: string) -> (out_params: string, refused: bool, message: string) {
	return "", true, "sandboxed agents are not supported on this platform"
}

bridge_sandbox_request_is_channel :: proc() -> bool { return false }

bridge_sandbox_detect :: proc() {}
bridge_sandbox_prepare_launch :: proc(instance_id, command_json, agent_token, run_dir: string) -> bool { return false }
bridge_sandbox_spawn_argv :: proc(instance_id: string, agent_argv: []string, allocator := context.allocator) -> (argv: []string, sandboxed: bool) { return nil, false }
bridge_sandbox_try_attach :: proc(line: string, caller: ^Caller_Conn, client: local_socket.Socket) -> bool { return false }
