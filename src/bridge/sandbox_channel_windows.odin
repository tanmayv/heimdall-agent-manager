#+build windows
package main

// Sandboxed agents run only on Linux bridges in M1 (docs/specs/sandboxed-agents.md);
// no channel ever exists on Windows, so any channel caller is refused.
bridge_sandbox_channel_admit :: proc(conn: ^Caller_Conn, method, params: string) -> (out_params: string, refused: bool, message: string) {
	return "", true, "sandboxed agents are not supported on this platform"
}

bridge_sandbox_request_is_channel :: proc() -> bool { return false }
