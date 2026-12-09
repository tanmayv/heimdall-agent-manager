#+build !windows
package main

// Spawn-based and sealed lsp_start tests for the REQ-LSP-BR-1 session manager.
// They start "/bin/sh <script>" through a sealed lsp_start, so they use the
// !windows sealed-op helpers from sealed_op_test.odin and are POSIX-only. The
// framing, root-marker and queue tests stay in lsp_session_test.odin, which also
// builds on Windows. lsp_spawn_test_mu (shared with the queue test) lives there.
//
// MEMORY: fmt.tprintf returns TEMP-allocator memory — it must never be
// delete()d. Each test reclaims the temp arena with free_all(context.temp_allocator).

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// --- spawn-based tests --------------------------------------------------------
//
// These exercise the real read thread against a real child process. They are
// the only way to cover acceptance criterion "a killed server surfaces as a
// clean session error, not a bridge crash or hang" — the pure framing tests
// cannot reach that path.

@(private = "file")
LSP_TEST_POLL_TIMEOUT :: 20 * time.Second

// write_test_script writes sh source to a unique path under /tmp and returns it
// (caller owns the string and should os.remove the file). The path contains no
// spaces because lsp_start splits its args on spaces.
@(private = "file")
write_test_script :: proc(name, body: string) -> (path: string, ok: bool) {
	path = fmt.aprintf("/tmp/ham-lsp-test-%s-%d.sh", name, os.get_pid())
	if err := os.write_entire_file(path, transmute([]byte)body); err != nil {
		delete(path)
		return "", false
	}
	return path, true
}

// await_lsp_error polls the outgoing queue until an lsp_error frame for
// session_id appears, or the deadline passes. Returns the frame (caller owns)
// and whether it arrived; the returned frame is owned by lsp_heap() and must be
// freed with it. Frames for other sessions are put back so concurrent tests do
// not consume each other's output.
@(private = "file")
await_lsp_error :: proc(session_id: string) -> (frame: string, ok: bool) {
	start := time.tick_now()
	for time.tick_since(start) < LSP_TEST_POLL_TIMEOUT {
		pending := bridge_lsp_take_outgoing()
		found := ""
		for f in pending {
			if found == "" &&
			   strings.contains(f, "\"type\":\"lsp_error\"") &&
			   strings.contains(f, session_id) {
				found = f
			} else {
				bridge_lsp_enqueue(f) // not ours — put it back
				delete(f, lsp_heap())
			}
		}
		delete(pending)
		if found != "" do return found, true
		time.sleep(20 * time.Millisecond)
	}
	return "", false
}

// drain_frames_for removes this session's queued frames and puts every other
// session's frame back. The outgoing queue is a process-wide global shared by
// all tests in the package, so a drain must never be indiscriminate.
@(private = "file")
drain_frames_for :: proc(session_id: string) {
	pending := bridge_lsp_take_outgoing()
	defer delete(pending)
	for f in pending {
		if !strings.contains(f, session_id) do bridge_lsp_enqueue(f) // not ours
		delete(f, lsp_heap())
	}
}

// await_session_removed polls until the session is gone from the map, which is
// the observable half of the B5 leak fix: the read worker frees the session's
// five clones only via bridge_lsp_session_remove.
@(private = "file")
await_session_removed :: proc(session_id: string) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < LSP_TEST_POLL_TIMEOUT {
		if !bridge_lsp_session_exists(session_id) do return true
		time.sleep(20 * time.Millisecond)
	}
	return false
}

// A server that EXITS on its own must surface as a clean session error carrying
// its exit code — not a crash, not a hang.
@(test)
test_lsp_dying_server_reports_error :: proc(t: ^testing.T) {
	sync.mutex_lock(&lsp_spawn_test_mu)
	defer sync.mutex_unlock(&lsp_spawn_test_mu)
	defer free_all(context.temp_allocator)
	bridge_lsp_init_once()

	script, wrote := write_test_script("dying", "exit 7\n")
	if !testing.expect(t, wrote, "dying: could not write test script") do return
	defer { os.remove(script); delete(script) }

	session_id := "lsp_test_dying"
	lsp_test_sealed_start(session_id, script)

	frame, got := await_lsp_error(session_id)
	if !testing.expect(t, got, "dying: no lsp_error frame arrived before the deadline") do return
	defer delete(frame, lsp_heap())

	testing.expect(t, strings.contains(frame, `"exit_code":7`),
		"dying: lsp_error must carry the child's real exit code")

	// NB3: asserting the transient status here would be vacuous — the worker
	// sets it and removes the session within microseconds, so a poll from
	// outside always arrives after removal and `!present` short-circuits the
	// check. The frame above carries the real contract; what IS observable, and
	// what the B5 leak actually was, is that the session gets removed at all.
	testing.expect(t, await_session_removed(session_id),
		"dying: session must be removed from the map (its clones are freed there)")
}

// B1 REGRESSION. A server that writes garbage and KEEPS RUNNING must still
// produce an lsp_error. With the bug present (process_wait with no timeout on a
// live child) the read thread parks forever, no frame is ever enqueued, and
// this test fails on the deadline — which is precisely what makes it a
// regression test rather than a restatement of the dying-server case.
@(test)
test_lsp_garbage_stdout_live_child_does_not_hang :: proc(t: ^testing.T) {
	sync.mutex_lock(&lsp_spawn_test_mu)
	defer sync.mutex_unlock(&lsp_spawn_test_mu)
	defer free_all(context.temp_allocator)
	bridge_lsp_init_once()

	// Write past LSP_MAX_HEADER of non-conforming bytes, then STAY ALIVE.
	// /dev/zero emits nothing resembling a header, and the header bound means
	// only ~8 KiB is needed to trip it.
	// `exec sleep` matters: a bare `sleep 600` is a CHILD of the shell, so
	// killing the session's process leaves that child orphaned AND holding the
	// stdout write end (one stray process per run — I found five after five
	// suite runs). `exec` replaces the shell, keeping the session a single
	// process that the reap path can actually kill. This is the NB2 shape in
	// miniature; the test deliberately stays out of it.
	body := fmt.tprintf(
		"dd if=/dev/zero bs=1024 count=%d 2>/dev/null\nexec sleep 600\n",
		(LSP_MAX_HEADER / 1024) + 4,
	)
	script, wrote := write_test_script("garbage", body)
	if !testing.expect(t, wrote, "garbage: could not write test script") do return
	defer { os.remove(script); delete(script) }

	session_id := "lsp_test_garbage"
	lsp_test_sealed_start(session_id, script)

	frame, got := await_lsp_error(session_id)
	testing.expect(t, got,
		"B1: a live child writing garbage must produce lsp_error, not a parked thread")
	if !got {
		// Do not leave the child running for the rest of the suite.
		bridge_lsp_handle_stop(nil, fmt.tprintf(`{{"session_id":"%s"}}`, session_id))
		return
	}
	defer delete(frame, lsp_heap())

	testing.expect(t, strings.contains(frame, `"reason":"framing_error"`),
		"B1: the error must name the framing breach that caused it")

	// NB3: same reasoning as the dying-server test — the status is not
	// observable from outside, the frame is. Assert the removal instead.
	testing.expect(t, await_session_removed(session_id),
		"B1: session must be removed from the map after a framing error")
}


// C1 REGRESSION / coverage gap. bridge_lsp_stop_all had NO test at all — its
// only production caller is the hub-WS-disconnect path — which is why a bad
// free on its id cleanup survived a green suite. This test puts that path under
// the tracking allocator so a mismatched delete() there shows up as
// "+++ bad free @ ... bridge_lsp_stop_all()" instead of shipping.
//
// `exec sleep 600` replaces the shell, so the session is a SINGLE process and
// its stdout reaches EOF when it is signalled (see NB2: a server that leaves a
// grandchild holding stdout is a separate, unresolved case).
@(test)
test_lsp_stop_all_terminates_and_frees :: proc(t: ^testing.T) {
	sync.mutex_lock(&lsp_spawn_test_mu)
	defer sync.mutex_unlock(&lsp_spawn_test_mu)
	defer free_all(context.temp_allocator)
	bridge_lsp_init_once()

	script, wrote := write_test_script("stopall", "exec sleep 600\n")
	if !testing.expect(t, wrote, "stop_all: could not write test script") do return
	defer { os.remove(script); delete(script) }

	session_id := "lsp_test_stopall"
	lsp_test_sealed_start(session_id, script)

	_, present := bridge_lsp_session_status(session_id)
	if !testing.expect(t, present, "stop_all: session must be registered before teardown") do return

	// The path under test. A bare delete() on the cloned ids inside this call
	// is reported by the tracking allocator against this test.
	bridge_lsp_stop_all()

	testing.expect(t, await_session_removed(session_id),
		"stop_all: every session must be torn down and removed")

	// Drain only OUR frames. The outgoing queue is a process-wide global and the
	// other spawn tests run concurrently on it — deleting everything here stole
	// their frames and made their assertions fail intermittently.
	drain_frames_for(session_id)
}

// lsp_test_sealed_start starts "/bin/sh <script>" the way the browser does: sealed by
// the vault key and bound to this bridge, with that exact command line configured in
// [bridge].lsp_allowed_commands and /tmp (where the scripts live) as an extra fs root.
lsp_test_sealed_start :: proc(session_id, script: string, cwd := "/tmp") {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)
	restore := lsp_test_allow(script)
	defer lsp_test_restore(restore)
	params := fmt.tprintf(`{{"cmd":"/bin/sh","args":%q,"cwd":%q,"root_markers":"","file_path":""}}`, script, cwd)
	sealed := sealed_test_seal(sealed_test_doc("lsp_start", SEALED_TEST_BRIDGE, params))
	bridge_lsp_handle_start(nil, fmt.tprintf(`{{"type":"lsp_start","session_id":%q,"sealed_op":%q}}`, session_id, sealed))
}

// lsp_test_allow configures "/bin/sh <script>" and the /tmp extra root; the caller
// holds bridge_test_config_mutex and restores with lsp_test_restore.
lsp_test_allow :: proc(script: string) -> []string {
	prev := bridge_config.lsp_allowed_commands
	allowed := make([]string, 1, context.temp_allocator)
	allowed[0] = fmt.tprintf("/bin/sh %s", script)
	bridge_config.lsp_allowed_commands = allowed
	bridge_fs_set_extra_roots({"/tmp"})
	return prev
}

lsp_test_restore :: proc(prev: []string) {
	bridge_config.lsp_allowed_commands = prev
	bridge_fs_set_extra_roots(nil)
}

// F1: lsp_start spawns a process, so it needs a seal from the user's device, takes
// cmd/args/cwd from that seal only, runs only an allowed command line, and only in a
// directory inside the allowed fs roots.
@(test)
test_lsp_start_needs_a_seal_and_an_allowlisted_command :: proc(t: ^testing.T) {
	sync.mutex_lock(&lsp_spawn_test_mu)
	defer sync.mutex_unlock(&lsp_spawn_test_mu)
	defer free_all(context.temp_allocator)
	bridge_lsp_init_once()

	script, wrote := write_test_script("sealcheck", "exec sleep 600\n")
	if !testing.expect(t, wrote, "sealcheck: could not write test script") do return
	defer { os.remove(script); delete(script) }

	refused :: proc(t: ^testing.T, session_id, frame: string, why: string) {
		bridge_lsp_handle_start(nil, frame)
		testing.expect(t, !bridge_lsp_session_exists(session_id), why)
	}
	seal :: proc(params: string, bridge := SEALED_TEST_BRIDGE) -> string {
		return sealed_test_seal(sealed_test_doc("lsp_start", bridge, params, bridge_id = bridge))
	}
	{
		sync.mutex_lock(&bridge_test_config_mutex)
		f := sealed_test_open()
		prev := lsp_test_allow(script)
		refused(t, "lsp_t_unsealed", fmt.tprintf(`{{"type":"lsp_start","session_id":"lsp_t_unsealed","cmd":"/bin/sh","args":%q,"cwd":"/tmp"}}`, script),
			"an unsealed lsp_start must not spawn, whatever the cleartext says")
		refused(t, "lsp_t_args", fmt.tprintf(`{{"type":"lsp_start","session_id":"lsp_t_args","sealed_op":%q}}`, seal(`{"cmd":"/bin/sh","args":"-c id","cwd":"/tmp","root_markers":"","file_path":""}`)),
			"a configured cmd with other args must not spawn")
		refused(t, "lsp_t_path", fmt.tprintf(`{{"type":"lsp_start","session_id":"lsp_t_path","sealed_op":%q}}`, seal(`{"cmd":"/tmp/x/gopls","args":"","cwd":"/tmp","root_markers":"","file_path":""}`)),
			"an unconfigured path must not spawn even with an allowlisted basename")
		refused(t, "lsp_t_cwd", fmt.tprintf(`{{"type":"lsp_start","session_id":"lsp_t_cwd","sealed_op":%q}}`, seal(fmt.tprintf(`{{"cmd":"/bin/sh","args":%q,"cwd":"/etc","root_markers":"","file_path":""}}`, script))),
			"a cwd outside the allowed roots must not spawn")
		refused(t, "lsp_t_file", fmt.tprintf(`{{"type":"lsp_start","session_id":"lsp_t_file","sealed_op":%q}}`, seal(fmt.tprintf(`{{"cmd":"/bin/sh","args":%q,"cwd":"/tmp","root_markers":"","file_path":"/etc/passwd"}}`, script))),
			"a file outside the allowed roots must not spawn")
		refused(t, "lsp_t_missing", fmt.tprintf(`{{"type":"lsp_start","session_id":"lsp_t_missing","sealed_op":%q}}`, seal(fmt.tprintf(`{{"cmd":"/bin/sh","args":%q,"cwd":"/tmp"}}`, script))),
			"a seal missing a parameter must not spawn")
		refused(t, "lsp_t_other", fmt.tprintf(`{{"type":"lsp_start","session_id":"lsp_t_other","sealed_op":%q}}`, seal(fmt.tprintf(`{{"cmd":"/bin/sh","args":%q,"cwd":"/tmp","root_markers":"","file_path":""}}`, script), "brg_other")),
			"a seal for another bridge must not spawn")
		lsp_test_restore(prev)
		sealed_test_close(&f)
		sync.mutex_unlock(&bridge_test_config_mutex)
	}

	// Sealed, configured and inside the roots: runs.
	lsp_test_sealed_start("lsp_test_sealed_ok", script)
	ok := bridge_lsp_session_exists("lsp_test_sealed_ok")
	testing.expect(t, ok, "a sealed allowed lsp_start spawns")
	if ok {
		bridge_lsp_handle_stop(nil, `{"session_id":"lsp_test_sealed_ok"}`)
		testing.expect(t, await_session_removed("lsp_test_sealed_ok"))
	}
	drain_frames_for("lsp_test_sealed_ok")
}
