package main

// Shared bridge-side shell-session state and output helpers.
//
// What lives here: the process-wide session map shared by every session kind
// (shell, server, app), the expanded data dir, output truncation and paging
// (bridge_shell_tail / _page), where a session's captured stdout lives
// (bridge_shell_output_dir / _path, under REQ-SHELL-8's retention window), and the
// bridge_shell_test_* seams used across the bridge shell suites.
//
// Agent one-shot runs (`ham-ctl shell run`) are NOT sessions any more: they are
// bridge-owned agent_run records (agent_run.odin). The Hub kind=run path, its
// agent.shell.wait block (shell_run_wait.odin) and the run-only response shape
// were removed once agent_run took over every run.

import "core:strings"
import "core:time"

// Output truncation: > THRESHOLD lines -> keep only the last KEEP lines.
BRIDGE_SHELL_TAIL_THRESHOLD :: 200
BRIDGE_SHELL_TAIL_KEEP :: 100

// Package-level session map. EVERY kind registers here — shell, server and app
// alike — and it is the bridge's only in-memory session state.
bridge_shell_session_map: Bridge_Shell_Session_Map

// bridge_shell_data_dir resolves the expanded data dir, defaulting as everywhere
// else in the bridge. The returned string is always owned by the caller (unlike
// bridge_expand_home, which aliases its input when there is no "~" to expand) so
// callers get one unconditional delete instead of a guarded one.
bridge_shell_data_dir :: proc() -> string {
	raw_dir := strings.trim_space(bridge_config.data_dir)
	if raw_dir == "" do raw_dir = "~/.local/share/heimdall"
	expanded := bridge_expand_home(raw_dir)
	if raw_data(expanded) != raw_data(raw_dir) do return expanded
	return strings.clone(expanded)
}

// bridge_shell_test_kill_pid terminates a process a test spawned, so a `sleep`
// left behind by a reconcile test does not outlive the suite. It kills the
// child's PROCESS GROUP only when that group is provably the child's own — the
// child called setsid, so getpgid(pid) == pid — and never a group that is also
// ours. kill(-pid) on anything else is either a no-op (ESRCH) or, if `pid` ever
// names the test runner's own group (a pid reused after the child was reaped,
// or a spawn that never reached setsid on a platform without it), a SIGKILL of
// the whole `odin test` process tree. That is the 137 the full src/bridge suite
// used to die with; the group kill now cannot reach anything but the child.
bridge_shell_test_kill_pid :: proc(pid: int) {
	if pid <= 0 do return
	bridge_os_test_kill_pid(pid)
}

// bridge_shell_test_wait_for_own_session blocks (up to `deadline`) until the
// spawned child has become its own session/process-group leader, i.e. `setsid`
// has run. Returns false if the child died first or never got there (Darwin
// spawns without setsid). Tests that will later group-kill the child wait on
// this so the kill can never precede the setsid.
bridge_shell_test_wait_for_own_session :: proc(pid: int, deadline := 2 * time.Second) -> bool {
	if pid <= 0 do return false
	start := time.tick_now()
	for time.tick_since(start) < deadline {
		leader, found := bridge_os_test_is_own_group_leader(pid)
		if !found do return false // gone (or not ours to query)
		if leader do return true
		time.sleep(2 * time.Millisecond)
	}
	return false
}

// bridge_shell_test_session_str clones a string from THE SESSION MAP'S allocator, for
// a test that builds a Bridge_Shell_Session by hand and hands it to
// bridge_shell_session_register.
//
// It exists because the map frees what it is given (REQ-SHELL-11), and under
// `odin test` context.allocator is a PER-TEST TRACKING ALLOCATOR while the map's is
// the process heap — so a plain strings.clone here would be freed through an
// allocator it never came from, which the tracking allocator reports as a bad free.
bridge_shell_test_session_str :: proc(str: string) -> string {
	return strings.clone(str, bridge_shell_session_map_allocator(&bridge_shell_session_map))
}

// bridge_shell_test_reset clears the session map (for tests).
bridge_shell_test_reset :: proc() {
	bridge_shell_session_map_reset(&bridge_shell_session_map)
	// REQ-SHELL-3: the pending kill-intent set is process-global too, so a test that
	// records one must not leak it into the next test's spawn path — where it would be
	// consumed and turn a healthy start into an immediate kill.
	bridge_shell_kill_intent_reset()
}

// ---- helpers -------------------------------------------------------------

// bridge_shell_tail returns the last `keep` lines of output when it exceeds
// `threshold` lines (truncated=true); otherwise it returns output unchanged
// (truncated=false). The returned string is a slice into `output` (no copy).
bridge_shell_tail :: proc(output: string, threshold, keep: int) -> (string, bool) {
	if keep <= 0 do return output, false
	total := 0
	for i in 0 ..< len(output) {
		if output[i] == '\n' do total += 1
	}
	if len(output) > 0 && output[len(output) - 1] != '\n' do total += 1
	if total <= threshold do return output, false

	// Walk backward, ignoring a single trailing newline, until we have passed
	// `keep` line boundaries; the content after that boundary is the last `keep`
	// lines.
	j := len(output) - 1
	if j >= 0 && output[j] == '\n' do j -= 1
	needed := keep
	for ; j >= 0; j -= 1 {
		if output[j] == '\n' {
			needed -= 1
			if needed == 0 do return output[j + 1:], true
		}
	}
	return output, true
}

// bridge_shell_page produces the output slice for `ham-ctl shell log` when any of the
// paging flags are set (REQ-25): it skips the first `offset` lines of the file,
// optionally keeps only lines containing `grep` (each prefixed with its original
// 1-based line number, grep -n style), and returns at most `limit` lines. A `limit`
// of <= 0 means "no cap". truncated is true when lines were skipped by the offset
// or candidate lines remain beyond the returned slice. The returned string is
// heap-allocated and owned by the caller. A single trailing newline is treated as a
// line terminator (not an extra empty line), matching bridge_shell_tail's counting.
bridge_shell_page :: proc(output: string, offset, limit: int, grep: string) -> (string, bool) {
	off := offset
	if off < 0 do off = 0
	no_limit := limit <= 0

	b := strings.builder_make()
	idx := 0 // index among candidate (post-grep) lines
	emitted := 0
	line_no := 0
	start := 0
	total := len(output)
	for i := 0; i <= total; i += 1 {
		at_end := i == total
		if !at_end && output[i] != '\n' do continue
		// A line spans [start, i). Skip the empty tail produced by a final newline.
		if !(at_end && start == i) {
			line := output[start:i]
			line_no += 1
			if grep == "" || strings.contains(line, grep) {
				if idx >= off && (no_limit || emitted < limit) {
					if grep != "" {
						strings.write_int(&b, line_no)
						strings.write_byte(&b, ':')
					}
					strings.write_string(&b, line)
					strings.write_byte(&b, '\n')
					emitted += 1
				}
				idx += 1
			}
		}
		start = i + 1
	}
	truncated := off > 0 || idx > off + emitted
	return strings.to_string(b), truncated
}

// bridge_shell_output_dir is where a session's captured output lives. It is the
// SAME directory REQ-SHELL-2 already owns for spawn specs — <data_dir>/shell_sessions
// — so one session's two on-disk artifacts (<id>.json and <id>.out) sit together
// under one name, and the retired "shell_jobs" concept is gone from the bridge's
// filesystem layout as well as from its code (REQ-SHELL-7 removes the name
// elsewhere). The two coexist safely: load_specs matches *.json and the retention
// sweep matches *.out, so neither can ever see the other's files.
//
// Sharing bridge_shell_session_spec_dir rather than re-deriving the path is what
// keeps that true — moving the spec directory now moves the output with it instead
// of silently splitting the pair across two locations.
bridge_shell_output_dir :: proc() -> string {
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	return bridge_shell_session_spec_dir(data_dir)
}

bridge_shell_output_path :: proc(session_id: string) -> string {
	dir := bridge_shell_output_dir()
	defer delete(dir)
	return strings.concatenate({dir, "/", session_id, BRIDGE_SHELL_OUTPUT_SUFFIX})
}

