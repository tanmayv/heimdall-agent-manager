package main

// C3.1: the remote state blob and the serialised saver (plan rev 3 §3.2).

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
rs_root :: proc(tag: string) -> string {
	return fmt.aprintf("%s/.cache/heimdall-tests/remote-state-%s-%d-%d", os.get_env("HOME", context.temp_allocator), tag, os.get_pid(), time.to_unix_nanoseconds(time.now()), allocator = context.temp_allocator)
}

@(private = "file")
rs_write :: proc(root, rel, content: string) {
	path, _ := filepath.join({root, rel}, context.temp_allocator)
	_ = bridge_retry_atomic_write(path, transmute([]byte)content)
}

@(private = "file")
rs_files :: proc(root: string) -> []string {
	entries, _, _ := remote_state_collect(root, false)
	out := make([]string, len(entries), context.temp_allocator)
	for e, i in entries do out[i] = e.path
	return out
}

@(test)
remote_state_restore_unpacks_exactly_the_allowlist :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	src := rs_root("src")
	dst := rs_root("dst")
	defer {os.remove_all(src); os.remove_all(dst)}
	keep := []string{
		".config/heimdall/config.toml",
		".config/heimdall/bridges/hub-x/bridge-token",
		".config/heimdall/bridges/hub-x/bridge-token.refresh",
		".config/heimdall/bridges/hub-x/bridge-token.meta-v1",
		".config/heimdall/bridges/hub-x/identity_key",
		".config/heimdall/bridges/hub-x/epoch_floor",
		".local/share/heimdall/bridge/provider_profiles.json",
		".local/share/heimdall/bridge/profile-secrets/claude",
		".local/share/heimdall/bridge/ns/local-tokens.jsonl",
		".local/share/heimdall/bridge/ns/retry-journal-v1.json",
	}
	drop := []string{
		".config/heimdall/bridges/hub-x/logs/bridge.log",
		".config/heimdall/config.toml.hub-paused-v1",
		".config/heimdall/bridges/hub-x/x.lock",
		".local/share/heimdall/bridge/worktrees/task/file.txt",
		".local/share/heimdall/bridge/acp-runtimes/claude/node_modules/x.js",
		".local/share/heimdall/bridge/usage/today.json",
		".local/share/heimdall/bridge/provider_models.json.probe-claude",
		".local/share/heimdall/other/x",       // outside the data prefix
		".claude/history.jsonl",                // agent history
		".local/share/heimdall/bridge/run.log",
	}
	for p in keep do rs_write(src, p, fmt.tprintf("content of %s", p))
	for p in drop do rs_write(src, p, "must not be saved")
	blob, info, ok := remote_state_pack(src, context.temp_allocator)
	testing.expect(t, ok && info.files == len(keep), fmt.tprintf("packed %d files", info.files))
	n, err := remote_state_unpack(dst, blob)
	testing.expect_value(t, err, "")
	testing.expect_value(t, n, len(keep))
	got := rs_files(dst)
	want := slice.clone(keep, context.temp_allocator)
	slice.sort(want)
	testing.expect(t, slice.equal(got, want), fmt.tprintf("restored %v", got))
	for p in keep {
		path, _ := filepath.join({dst, p}, context.temp_allocator)
		bytes, _ := os.read_entire_file(path, context.temp_allocator)
		testing.expect_value(t, string(bytes), fmt.tprintf("content of %s", p))
	}
}

@(test)
remote_state_blob_refuses_paths_outside_the_allowlist :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	bad := []string{"../etc/passwd", "/etc/passwd", ".config/heimdall/../../x", ".config/heimdall/a/../b", ".ssh/id_rsa", ".config/heimdall/logs/x", ".config/heimdall/", ".config/heimdall//x"}
	for p in bad {
		blob := remote_state_encode([]Remote_State_Entry{{path = p, bytes = transmute([]byte)string("x")}}, context.temp_allocator)
		_, err := remote_state_decode(blob)
		testing.expect(t, err != "", p)
	}
	// Truncated, trailing, wrong version and duplicates are refused too.
	good := remote_state_encode([]Remote_State_Entry{{path = ".config/heimdall/a", bytes = transmute([]byte)string("x")}}, context.temp_allocator)
	_, err := remote_state_decode(good[:len(good) - 1]); testing.expect(t, err != "", "truncated")
	trailing := slice.concatenate([][]byte{good, {0}}, context.temp_allocator)
	_, err = remote_state_decode(trailing); testing.expect(t, err != "", "trailing")
	v2 := slice.clone(good, context.temp_allocator); v2[4] = 2
	_, err = remote_state_decode(v2); testing.expect(t, err != "", "version")
	dup := remote_state_encode([]Remote_State_Entry{{path = ".config/heimdall/a", bytes = nil}, {path = ".config/heimdall/a", bytes = nil}}, context.temp_allocator)
	_, err = remote_state_decode(dup); testing.expect(t, err != "", "duplicate")
}

@(test)
remote_state_blob_over_6_mib_warns_over_8_mib_is_pruned_then_refused :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	root := rs_root("size")
	defer os.remove_all(root)
	mib := strings.repeat("a", 1024 * 1024, context.temp_allocator)
	for i in 0 ..< 3 do rs_write(root, fmt.tprintf(".config/heimdall/big%d", i), strings.concatenate({mib, mib}, context.temp_allocator))
	_, info, ok := remote_state_pack(root, context.temp_allocator)
	testing.expect(t, ok && info.warned && !(info.bytes > REMOTE_STATE_MAX_BYTES), "6 MiB < blob <= 8 MiB: saved with a warning")
	// Over the cap with bulk data: the bulk file is left out (identity files never are).
	rs_write(root, ".local/share/heimdall/bridge/ns/retry-journal-v1.json", strings.concatenate({mib, mib, mib}, context.temp_allocator))
	_, info, ok = remote_state_pack(root, context.temp_allocator)
	testing.expect(t, ok && info.dropped == 1 && info.bytes <= REMOTE_STATE_MAX_BYTES, fmt.tprintf("bulk dropped to fit (dropped %d)", info.dropped))
	// A 413 from the store prunes the prunable classes first.
	_, info, ok = remote_state_pack(root, context.temp_allocator, prune_first = true)
	testing.expect(t, ok && info.pruned == 1, fmt.tprintf("pruned the retry journal (pruned %d)", info.pruned))
	// Still over after pruning: refused.
	rs_write(root, ".config/heimdall/big3", strings.concatenate({mib, mib, mib}, context.temp_allocator))
	_, _, ok = remote_state_pack(root, context.temp_allocator)
	testing.expect(t, !ok, "refused over the cap after pruning")
}

@(test)
remote_restore_actions_follow_the_state_contract :: proc(t: ^testing.T) {
	testing.expect_value(t, remote_restore_action(200, false), Remote_Restore_Action.Unpack)
	testing.expect_value(t, remote_restore_action(404, true), Remote_Restore_Action.First_Boot)
	testing.expect_value(t, remote_restore_action(404, false), Remote_Restore_Action.Report_Missing)
	testing.expect_value(t, remote_restore_action(410, true), Remote_Restore_Action.Report_Lost)
	testing.expect_value(t, remote_restore_action(503, false), Remote_Restore_Action.Retry)
	testing.expect_value(t, remote_restore_action(0, false), Remote_Restore_Action.Retry)
	testing.expect_value(t, remote_restore_action(401, false), Remote_Restore_Action.Fail)
	testing.expect(t, remote_restore_is_fallback(3, 5), "served 3, newest 4: fallback")
	testing.expect(t, !remote_restore_is_fallback(4, 5), "served the newest")
}

// ---- Saver ------------------------------------------------------------------------

@(private = "file")
Fake_Store :: struct {
	mu:         sync.Mutex,
	hi:         i64,
	cur_body:   string,
	script:     [dynamic]int, // status override per call (0 = behave like the Worker; -1 = lost response after commit)
	calls:      [dynamic]struct{gen: i64, body: string},
	snapshots:  int,
	content:    string, // what the next snapshot holds
	sleeps:     [dynamic]int,
}

@(private = "file")
fake_put :: proc(ctx: rawptr, gen: i64, body: []byte, timeout_ms: int, cancel: ^bool) -> (int, string, bool, bool) {
	f := (^Fake_Store)(ctx)
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	append(&f.calls, struct{gen: i64, body: string}{gen, strings.clone(string(body))})
	override := 0
	if len(f.script) > 0 {override = f.script[0]; ordered_remove(&f.script, 0)}
	if override > 0 do return override, "{}", true, true
	// Worker semantics (C2 rev 3 §2.3): gen = hi+1 writes; same gen and bytes repeats.
	switch {
	case gen == f.hi + 1:
		f.hi = gen
		f.cur_body = strings.clone(string(body))
		if override == -1 do return 0, "", true, false // committed, response lost
		return 200, fmt.tprintf(`{{"generation":%d,"repeated":false}}`, gen), true, true
	case gen == f.hi && f.cur_body == string(body):
		return 200, fmt.tprintf(`{{"generation":%d,"repeated":true}}`, gen), true, true
	}
	return 409, fmt.tprintf(`{{"current":%d}}`, f.hi), true, true
}

@(private = "file")
fake_snapshot :: proc(ctx: rawptr, prune: bool) -> ([]byte, bool) {
	f := (^Fake_Store)(ctx)
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	f.snapshots += 1
	return slice.clone(transmute([]byte)f.content, runtime.heap_allocator()), true
}

@(private = "file")
fake_sleep :: proc(ctx: rawptr, ms: int) {
	f := (^Fake_Store)(ctx)
	sync.mutex_lock(&f.mu)
	append(&f.sleeps, ms)
	sync.mutex_unlock(&f.mu)
}

@(private = "file")
saver_for :: proc(f: ^Fake_Store, next_gen: i64) -> Remote_State_Saver {
	return Remote_State_Saver{next_gen = next_gen, put = fake_put, put_ctx = f, snapshot = fake_snapshot, snapshot_ctx = f, sleep = fake_sleep, sleep_ctx = f}
}

@(test)
remote_save_lost_put_response_resends_the_same_bytes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := Fake_Store{hi = 4, content = "state-A"}
	append(&f.script, -1) // the PUT commits, the answer is lost
	s := saver_for(&f, 5)
	remote_state_saver_mark_dirty(&s)
	// The retry resends the bytes of the first PUT (no new snapshot), even if the
	// state changed since.
	f.content = "state-B"
	testing.expect_value(t, remote_state_save(&s), Remote_Save_Result.Saved)
	testing.expect_value(t, len(f.calls), 2)
	testing.expect(t, f.calls[0].gen == 5 && f.calls[1].gen == 5 && f.calls[1].body == f.calls[0].body, "same generation, same bytes")
	testing.expect_value(t, s.next_gen, i64(6))
	testing.expect_value(t, f.snapshots, 1)
}

@(test)
remote_save_409_with_current_adopts_current_plus_one_and_the_next_save_lands :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := Fake_Store{hi = 9, content = "state"}
	s := saver_for(&f, 5) // stale: the store is at 9
	remote_state_saver_mark_dirty(&s)
	testing.expect_value(t, remote_state_save(&s), Remote_Save_Result.Saved)
	testing.expect(t, f.calls[0].gen == 5 && f.calls[1].gen == 10, "adopted current+1")
	testing.expect_value(t, f.snapshots, 2) // a fresh snapshot for the retry
	remote_state_saver_mark_dirty(&s)
	testing.expect_value(t, remote_state_save(&s), Remote_Save_Result.Saved)
	testing.expect_value(t, f.hi, i64(11))
}

@(test)
remote_save_failing_with_5xx_is_retried_and_lands_before_exit :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := Fake_Store{hi = 1, content = "state"}
	for _ in 0 ..< 4 do append(&f.script, 503)
	s := saver_for(&f, 2)
	remote_state_saver_mark_dirty(&s)
	testing.expect_value(t, remote_state_save(&s), Remote_Save_Result.Failed)
	// 3 backoffs of 500, 1000 and 2000 ms, slept in short cancellable steps.
	total, longest := 0, 0
	for ms in f.sleeps {total += ms; longest = max(longest, ms)}
	testing.expect(t, total == 3500 && longest <= REMOTE_SAVE_SLEEP_STEP_MS && len(f.calls) == 4, fmt.tprintf("3 attempts with backoff (slept %d ms, longest step %d)", total, longest))
	testing.expect(t, remote_state_saver_dirty(&s), "still dirty")
	// The drain's forced save lands once the store is back.
	testing.expect_value(t, remote_state_save(&s, force = true), Remote_Save_Result.Saved)
	testing.expect(t, !remote_state_saver_dirty(&s), "clean")
}

@(test)
remote_save_a_failed_save_is_retried_without_a_new_trigger :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := Fake_Store{hi = 1, content = "state"}
	for _ in 0 ..< 8 do append(&f.script, 503)
	s := saver_for(&f, 2)
	remote_state_saver_mark_dirty(&s)
	r, wait := remote_state_saver_step(&s)
	testing.expect(t, r == .Failed && wait == 2_000, "first timed retry after 2 s")
	r, wait = remote_state_saver_step(&s)
	testing.expect(t, r == .Failed && wait == 4_000, "then 4 s")
	// No new trigger: the next timed step lands.
	r, wait = remote_state_saver_step(&s)
	testing.expect(t, r == .Saved && wait == 0, "landed on the timer")
	backoff := REMOTE_SAVE_RETRY_BACKOFF_MS
	testing.expect_value(t, backoff[len(backoff) - 1], 30_000)
}

@(test)
remote_save_concurrent_triggers_produce_increasing_generations :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f := Fake_Store{hi = 0, content = "state"}
	s := saver_for(&f, 1)
	N :: 8
	threads: [N]^thread.Thread
	for i in 0 ..< N {
		threads[i] = thread.create_and_start_with_poly_data(&s, proc(s: ^Remote_State_Saver) {
			remote_state_saver_mark_dirty(s)
			_ = remote_state_save(s)
		})
	}
	for th in threads {thread.join(th); thread.destroy(th)}
	prev: i64 = 0
	for c in f.calls {
		testing.expect(t, c.gen > prev, fmt.tprintf("generation %d after %d", c.gen, prev))
		prev = c.gen
	}
	testing.expect(t, len(f.calls) >= 1 && f.hi == prev, "every save landed in order")
	for c in f.calls do delete(c.body)
	delete(f.calls); delete(f.script); delete(f.sleeps)
	delete(f.cur_body)
}

@(test)
remote_save_413_prunes_and_retries_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := Fake_Store{hi = 0, content = "state"}
	append(&f.script, 413)
	s := saver_for(&f, 1)
	remote_state_saver_mark_dirty(&s)
	testing.expect_value(t, remote_state_save(&s), Remote_Save_Result.Saved)
	testing.expect_value(t, f.snapshots, 2)
}
