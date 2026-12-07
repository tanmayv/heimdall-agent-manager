#+build !windows
package main

// Reconcile of persisted shell-session specs (bridge_shell_session_reconcile): legacy
// specs with unknown provenance, known direct-child specs, and retired-kind specs.
// Ported from shell_run_wait_test.odin when the kind=run path and its direct-child
// liveness rule were deleted; the reconcile branches they cover remain.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
reconcile_test_data_dir :: proc(name: string) -> string {
	return fmt.aprintf("/tmp/ham-reconcile-%s-%d", name, os.get_pid())
}


// The coordinator's question, answered as a test rather than as reasoning.
//
// A spec written BEFORE REQ-SHELL-2 has no pty_host key. If that loaded as a
// plain `false`, a genuinely pty-host-spawned session would take the direct-child
// path and the roster that correctly tracks it would never be consulted — and
// pid_is_plausible can legitimately fail for such a process (the recorded pid is
// the pty-host's child, and ps identifies it by a cmd basename that need not match
// the spec's). The safety net would then declare a LIVE session dead.
//
// THE PATH WAS REAL, just not where it was first expected: it is reached through
// the ORPHAN branch, not the in-map branch. After a restart the map is empty, so a
// legacy spec goes to "not in map" — which before this fix meant the roster was
// never consulted for it at all, a REGRESSION against the pre-REQ-SHELL-2
// behaviour, where every spec was matched against the roster first.
//
// Fix, as the coordinator specified: unknown provenance consults the ROSTER FIRST
// and falls back to the orphan path only on a miss. A roster hit is strictly
// more information than ps can produce, so trying it first costs nothing.
@(test)
bridge_shell2_a_legacy_spec_is_reclaimed_from_the_roster :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	bridge_shell_test_reset()
	defer bridge_shell_test_reset()
	saved := bridge_config.data_dir
	defer { bridge_config.data_dir = saved }
	dir := reconcile_test_data_dir("legacy")
	defer delete(dir)
	bridge_config.data_dir = dir

	// A spec with NO pty_host key, exactly as a pre-REQ-SHELL-2 bridge wrote it,
	// and an EMPTY map — which is the post-restart state where this actually bites.
	session_id := "shl_legacy_spec"
	spec_dir := strings.concatenate({dir, "/shell_sessions"})
	defer delete(spec_dir)
	_ = os.make_directory_all(spec_dir)
	spec_path := strings.concatenate({spec_dir, "/", session_id, ".json"})
	defer delete(spec_path)
	legacy := strings.concatenate({
		"{\"session_id\":\"", session_id, "\",\"kind\":\"server\",\"label\":\"\",\"cmd\":\"python3 -m http.server\",",
		"\"cwd\":\"\",\"bridge_id\":\"brg_1\",\"project_id\":\"\",\"chain_id\":\"chain_1\",",
		"\"agent_instance_id\":\"\",\"owner_user_id\":\"owner_a\",\"pid\":4242,\"server_port\":8111,",
		"\"status\":\"running\",\"exit_code\":0,\"exit_code_set\":false,",
		"\"started_at\":\"2026-09-28T09:00:00Z\",\"finished_at\":\"\",\"shell_id\":\"", session_id, "\"}",
	})
	defer delete(legacy)
	testing.expect(t, os.write_entire_file(spec_path, transmute([]byte)legacy) == nil, "legacy spec written")

	// The pty-host roster DOES know it, because it really was pty-host spawned.
	roster := []Pty_Host_Agent_Info{{instance_id = session_id, alive = true, pid = 4242}}
	bridge_shell_session_reconcile(&bridge_shell_session_map, roster, dir)

	sess, found := bridge_shell_session_scalars(&bridge_shell_session_map, session_id)
	testing.expect(t, found, "a legacy spec is reclaimed rather than reaped")
	testing.expect(t, sess.status == .Running, "and is correctly seen as still running")
	// Reclaiming it RECORDS the provenance, so it never takes the unknown path again.
	testing.expect(t, sess.pty_host, "provenance is recorded on reclaim")
	testing.expect(t, sess.pty_host_provenance_known, "and is no longer unknown")
	testing.expect(t, os.exists(spec_path), "its spec is kept while it is live")
}

// The other side of the same rule: a legacy spec the roster does NOT know still
// falls through to the orphan kill-and-report path, so an
// unknown-provenance spec is never simply skipped.
@(test)
bridge_shell2_a_legacy_spec_the_roster_does_not_know_is_still_resolved :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	bridge_shell_test_reset()
	defer bridge_shell_test_reset()
	saved := bridge_config.data_dir
	defer { bridge_config.data_dir = saved }
	dir := reconcile_test_data_dir("legacy-miss")
	defer delete(dir)
	bridge_config.data_dir = dir

	session_id := "shl_legacy_gone"
	spec_dir := strings.concatenate({dir, "/shell_sessions"})
	defer delete(spec_dir)
	_ = os.make_directory_all(spec_dir)
	spec_path := strings.concatenate({spec_dir, "/", session_id, ".json"})
	defer delete(spec_path)
	legacy := strings.concatenate({
		"{\"session_id\":\"", session_id, "\",\"kind\":\"server\",\"label\":\"\",\"cmd\":\"definitely-not-a-real-binary\",",
		"\"cwd\":\"\",\"bridge_id\":\"brg_1\",\"project_id\":\"\",\"chain_id\":\"\",",
		"\"agent_instance_id\":\"inst_a\",\"owner_user_id\":\"owner_a\",\"pid\":999999,\"server_port\":0,",
		"\"status\":\"running\",\"exit_code\":0,\"exit_code_set\":false,",
		"\"started_at\":\"2020-01-01T00:00:00Z\",\"finished_at\":\"\",\"shell_id\":\"", session_id, "\"}",
	})
	defer delete(legacy)
	testing.expect(t, os.write_entire_file(spec_path, transmute([]byte)legacy) == nil, "legacy spec written")

	bridge_shell_session_reconcile(&bridge_shell_session_map, nil, dir)

	sess, found := bridge_shell_session_scalars(&bridge_shell_session_map, session_id)
	testing.expect(t, found, "it is resolved, not silently skipped")
	testing.expect(t, sess.status != .Running, "and reported terminal")
	testing.expect(t, !os.exists(spec_path), "its spec is cleared")
}

// A KNOWN direct-child spec (pty_host=false) from the retired bridge-local exec path:
// it is never in the roster and never in this bridge's map, so it is an orphan from a
// previous bridge life. It goes straight to the kill-and-report path, which proves the
// pid is ours before killing (pid 999999 is not), and is reported terminal.
@(test)
bridge_reconcile_a_known_direct_child_spec_is_resolved_as_an_orphan :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	bridge_shell_test_reset()
	defer bridge_shell_test_reset()
	saved := bridge_config.data_dir
	defer { bridge_config.data_dir = saved }
	dir := reconcile_test_data_dir("direct-child")
	defer delete(dir)
	bridge_config.data_dir = dir

	session_id := "shl_direct_child_gone"
	spec_dir := strings.concatenate({dir, "/shell_sessions"})
	defer delete(spec_dir)
	_ = os.make_directory_all(spec_dir)
	spec_path := strings.concatenate({spec_dir, "/", session_id, ".json"})
	defer delete(spec_path)
	spec := strings.concatenate({
		"{\"session_id\":\"", session_id, "\",\"kind\":\"shell\",\"cmd\":\"definitely-not-a-real-binary\",",
		"\"pid\":999999,\"status\":\"running\",\"started_at\":\"2020-01-01T00:00:00Z\",",
		"\"shell_id\":\"", session_id, "\",\"pty_host\":false}",
	})
	defer delete(spec)
	testing.expect(t, os.write_entire_file(spec_path, transmute([]byte)spec) == nil, "direct-child spec written")

	// Even a roster entry with the same id is not consulted for a known direct child.
	roster := []Pty_Host_Agent_Info{{instance_id = session_id, alive = true, pid = 4242}}
	bridge_shell_session_reconcile(&bridge_shell_session_map, roster, dir)

	sess, found := bridge_shell_session_scalars(&bridge_shell_session_map, session_id)
	testing.expect(t, found, "it is resolved, not silently skipped")
	testing.expect_value(t, sess.status, Bridge_Shell_Session_Status.Failed)
	testing.expect(t, !os.exists(spec_path), "its spec is cleared")
}

// A spec of the RETIRED kind=run (Hub run sessions, replaced by agent_run) cannot be
// run, reported or reclaimed any more: load drops it and removes it from disk, so
// reconcile never registers it and never re-reads it on the next reconnect.
@(test)
bridge_reconcile_drops_a_spec_of_the_retired_run_kind :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	bridge_shell_test_reset()
	defer bridge_shell_test_reset()
	saved := bridge_config.data_dir
	defer { bridge_config.data_dir = saved }
	dir := reconcile_test_data_dir("retired-run")
	defer delete(dir)
	bridge_config.data_dir = dir

	session_id := "sh_retired_run"
	spec_dir := strings.concatenate({dir, "/shell_sessions"})
	defer delete(spec_dir)
	_ = os.make_directory_all(spec_dir)
	spec_path := strings.concatenate({spec_dir, "/", session_id, ".json"})
	defer delete(spec_path)
	spec := strings.concatenate({
		"{\"session_id\":\"", session_id, "\",\"kind\":\"run\",\"cmd\":\"sleep 30\",",
		"\"pid\":999999,\"status\":\"running\",\"shell_id\":\"", session_id, "\",\"pty_host\":true}",
	})
	defer delete(spec)
	testing.expect(t, os.write_entire_file(spec_path, transmute([]byte)spec) == nil, "retired spec written")

	roster := []Pty_Host_Agent_Info{{instance_id = session_id, alive = true, pid = 999999}}
	bridge_shell_session_reconcile(&bridge_shell_session_map, roster, dir)

	_, found := bridge_shell_session_scalars(&bridge_shell_session_map, session_id)
	testing.expect(t, !found, "a retired-kind spec is never registered")
	testing.expect(t, !os.exists(spec_path), "and is removed from disk")
}
