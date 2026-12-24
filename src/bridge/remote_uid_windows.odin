#+build windows
// Agent uid separation (C3.4) is a Linux container feature; on Windows the gate
// (bridge_remote_uid_active) is never on and these keep the shared code compiling.
package main

import "core:os"
import "core:strings"
import "core:time"

bridge_remote_git_run :: proc(argv: []string, timeout: time.Duration, input: string, exact := false, join_stderr := false) -> (string, int) {
	return "agent uid separation is not available on Windows", -1
}

bridge_remote_vcs_run :: proc(args: []string, timeout: time.Duration) -> (out: string, err_out: string, ok: bool) {
	return "", strings.clone("agent uid separation is not available on Windows"), false
}

bridge_remote_git_direct_allowed :: proc(dir: string) -> bool {return true}

delivery_make_dirs :: proc(path: string) -> bool {
	err := bridge_make_directory_all(path)
	return err == nil
}

remote_uid_marker_path :: proc(workdir, name: string) -> (string, bool) {return "", false}

delivery_marker_read :: proc(path: string) -> (string, bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return string(data), err == nil
}

delivery_marker_write :: proc(path, data: string) -> bool {
	return os.write_entire_file(path, transmute([]byte)data) == nil
}

bridge_remote_uid_pty_ensure :: proc(socket: string) -> bool {return false}

bridge_remote_uid_quiesce :: proc(pids: []int, grace_ms: int) -> (stopped, survivors: int, ok: bool) {return 0, 0, false}

bridge_remote_uid_secure_files :: proc() {}

bridge_remote_uid_share_socket :: proc(path: string) -> bool {return false}

bridge_remote_uid_claude_home :: proc(roots: []string) -> bool {return false}

bridge_provider_cli_run :: proc(argv: []string, timeout: time.Duration, env: []string = nil) -> (stdout, stderr: string, exit_code: int, ok, timed_out: bool) {
	return bridge_process_run_capture_status_env(argv, timeout, env)
}

bridge_uid_helper_command :: proc(args: []string) -> int {return 2}

bridge_remote_uid_start :: proc() {}

remote_git_mirror_for :: proc(clone: string) -> (string, bool) {return "", false}

remote_git_mirror_url :: proc(mirror: string) -> string {return ""}

remote_git_shared_run :: proc(argv: []string, timeout: time.Duration) -> (out: string, code: int, handled: bool) {return "", 0, false}

remote_git_note_work :: proc(repo_id, clone_url: string) {}

// Named by delivery_workspace.odin; a Windows bridge is never remote.
REMOTE_GIT_NO_WORK :: "a cloud bridge can reach this repo only while it has work for it"
