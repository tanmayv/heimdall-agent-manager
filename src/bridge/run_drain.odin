package main

// Make-before-break: move the old run aside (draining) while the new one starts.
//
// When a launch continues an earlier run of the same instance (restart, context
// rollover, provider/model switch, failover; the Hub's resume block) and that
// run's PTY child is still alive on this bridge, the bridge no longer closes it
// first. Instead, under the instance's lifecycle lock:
//
//   1. the PTY host moves the child to an alias name ("<id>.draining.<run>") and
//      arms its 2-minute kill deadline in one step (Drain). The daemon enforces
//      the deadline itself, so it fires even if this bridge loses the Hub or
//      restarts;
//   2. its run dir is renamed to the alias's run dir. A renamed directory keeps
//      the process's working directory, so its ./bin/ham-ctl still works, and
//      the new run gets a clean run dir under the normal name;
//   3. its local credentials are retired as on any relaunch, except that its
//      agent record and process-tree anchor stay usable until the deadline for
//      its handoff note only (bridge_run_drain_method_allowed);
//   4. it is asked, in its own terminal, to send its handoff note to itself.
//      The bridge saves that send as the previous_context note (with the old
//      run's Hub credential, which the Hub accepts for the note only during the
//      drain window), hands it to the new run as an unread message, and closes
//      the old process shortly after.
//
// The new run starts at once under the normal names and receives all new
// messages. A sweep closes any drained child still registered after its
// deadline (the bridge's own backstop) and removes its run dir.
//
// Anything that keeps this from completing falls back to the old behaviour:
// the old child is closed before the new spawn. ACP (pipe) children are never
// drained: the daemon refuses them.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import agent_runtime "odin_test:lib/agent_runtime"

BRIDGE_DRAIN_SECONDS :: 120
BRIDGE_DRAIN_ALIAS_MARK :: ".draining."
BRIDGE_DRAIN_SWEEP_MS :: 5_000
// After its daemon deadline the bridge closes a drained child itself.
BRIDGE_DRAIN_BACKSTOP_GRACE_MS :: 15_000
// Once its note is saved the old run is closed this soon after.
BRIDGE_DRAIN_AFTER_NOTE_MS :: 5_000

Bridge_Draining_Run :: struct {
	instance_id, alias, run_dir: string, // heap-owned
	pid:         i32,
	run_count:   int,
	deadline_ms: i64, // the daemon's kill deadline
	close_at_ms: i64, // when the sweep closes it (after the note, or the backstop)
	note_saved:  bool,
}

Bridge_Drain_Outcome :: enum {
	Not_Moved, // nothing changed: close the old child as before
	Drained,   // moved aside and still running under its alias
	Closed,    // moved, but could not keep it: already closed
}

// Side effects, replaceable by tests. Nil members use the real implementation.
Bridge_Run_Drain_Effects :: struct {
	drain:        proc(socket, instance: string, pid: i32, alias: string, seconds: u64) -> (u64, Pty_Host_Deadline_Result),
	close:        proc(socket, id: string) -> bool,
	rename_dir:   proc(from, to: string) -> bool,
	remove_dir:   proc(path: string),
	deliver_line: proc(socket, alias, text: string) -> bool,
	alive:        proc(socket, alias: string) -> (alive, listed: bool),
	persist:      proc(rec: Bridge_Local_Agent_Token_Record, request_id, body, metadata: string) -> Bridge_Local_Relay_Result,
	deliver_note: proc(instance_id, message_id: string) -> bool,
}

bridge_run_drain_effects: Bridge_Run_Drain_Effects
// Tests run the sweep by hand.
bridge_run_drain_sync_effects: bool

@(private = "file")
bridge_run_drain_mutex: sync.Mutex
@(private = "file")
bridge_run_drain_runs: [dynamic]Bridge_Draining_Run
@(private = "file")
bridge_run_drain_worker_started: bool
@(private = "file")
bridge_run_drain_orphans_checked: bool

// bridge_run_drain_alias is the name a drained run lives under.
bridge_run_drain_alias :: proc(instance_id: string, run_count: int, allocator := context.allocator) -> string {
	return fmt.aprintf("%s%s%d", instance_id, BRIDGE_DRAIN_ALIAS_MARK, run_count, allocator = allocator)
}

// bridge_run_drain_is_alias: id names a drained run, never an instance.
bridge_run_drain_is_alias :: proc(id: string) -> bool {
	return strings.contains(id, BRIDGE_DRAIN_ALIAS_MARK)
}

// bridge_run_drain_request_text is the line typed into the old run's terminal.
bridge_run_drain_request_text :: proc(instance_id, reason: string, allocator := context.allocator) -> string {
	why: string
	switch reason {
	case "context_rollover": why = "for a context rollover"
	case "reconfiguration":  why = "on another provider or model"
	case "provider_failover": why = "on another provider after an error"
	case: why = "after a restart"
	}
	return fmt.aprintf(
		"Handoff: Heimdall has started a new run of this agent %s, and it already receives your messages. " +
		"Write a handoff for it now and send it as ONE message to your own instance with " +
		"`%s chat send --to %s --body \"<handoff>\"`. Include: the goal; the current state; the lease and task ids you hold; " +
		"decisions made and why; dead ends; key files; the exact next steps. Do not start other work. " +
		"This process is stopped after the note is saved, and in %d seconds at the latest.",
		why, agent_runtime.CTL_SHIM_INVOCATION, instance_id, BRIDGE_DRAIN_SECONDS, allocator = allocator,
	)
}

// Set once the pty-host daemon answers a Drain as unsupported (a daemon from
// before this feature, until it is restarted with the new build). Context
// rollover then asks the old run for its note before restarting, as before.
bridge_pty_host_drain_unsupported: bool

bridge_pty_host_drain_available :: proc() -> bool {
	return !sync.atomic_load(&bridge_pty_host_drain_unsupported)
}

// bridge_run_retire_old frees instance_id for a new spawn: it moves the live
// child aside when the launch continues its run (bridge_launch_resume_drain_wanted),
// and otherwise closes it as before. Returns whether the name is free.
// The caller holds the instance's lifecycle lock.
bridge_run_retire_old :: proc(socket, instance_id: string, pid: i32) -> bool {
	if pid > 0 {
		if reason, wanted := bridge_launch_resume_drain_wanted(instance_id); wanted {
			switch bridge_run_drain_aside(socket, instance_id, pid, bridge_agent_instance_run_count(instance_id), reason) {
			case .Drained, .Closed: return true
			case .Not_Moved:
			}
		}
	}
	close := bridge_run_drain_effects.close if bridge_run_drain_effects.close != nil else bridge_pty_host_close
	return close(socket, instance_id)
}

// bridge_run_drain_aside moves the live child pid (run run_count) of
// instance_id aside: alias name, alias run dir, draining credentials, and a
// request to send its handoff note.
bridge_run_drain_aside :: proc(socket, instance_id: string, pid: i32, run_count: int, reason: string) -> Bridge_Drain_Outcome {
	if run_count <= 0 || pid <= 0 do return .Not_Moved
	fx := bridge_run_drain_effects
	drain := fx.drain if fx.drain != nil else bridge_pty_host_drain
	close := fx.close if fx.close != nil else bridge_pty_host_close
	rename_dir := fx.rename_dir if fx.rename_dir != nil else bridge_run_drain_rename_dir_default
	remove_dir := fx.remove_dir if fx.remove_dir != nil else bridge_run_drain_remove_dir_default
	deliver := fx.deliver_line if fx.deliver_line != nil else bridge_pty_host_deliver_line

	alias := bridge_run_drain_alias(instance_id, run_count, context.temp_allocator)
	deadline, result := drain(socket, instance_id, pid, alias, BRIDGE_DRAIN_SECONDS)
	if result == .Unsupported do sync.atomic_store(&bridge_pty_host_drain_unsupported, true)
	if result != .Set {
		fmt.println("bridge drain: could not move the old run aside; closing it", instance_id, result)
		return .Not_Moved
	}
	from := bridge_runtime_default_run_dir(instance_id)
	defer delete(from)
	to := bridge_runtime_default_run_dir(alias)
	remove_dir(to) // a leftover from an earlier bridge
	if !rename_dir(from, to) {
		// The new launch clean-slates the run dir: the old run cannot keep it.
		fmt.println("bridge drain: could not move the old run dir; closing the old run", instance_id)
		_ = close(socket, alias)
		delete(to)
		return .Closed
	}
	deadline_ms := i64(deadline)
	_ = bridge_agent_token_drain_instance(instance_id, run_count, deadline_ms)
	heap := runtime.heap_allocator()
	sync.mutex_lock(&bridge_run_drain_mutex)
	if bridge_run_drain_runs == nil do bridge_run_drain_runs = make([dynamic]Bridge_Draining_Run, heap)
	append(&bridge_run_drain_runs, Bridge_Draining_Run{
		instance_id = strings.clone(instance_id, heap), alias = strings.clone(alias, heap),
		run_dir = strings.clone(to, heap), pid = pid, run_count = run_count,
		deadline_ms = deadline_ms, close_at_ms = deadline_ms + BRIDGE_DRAIN_BACKSTOP_GRACE_MS,
	})
	sync.mutex_unlock(&bridge_run_drain_mutex)
	delete(to)
	text := bridge_run_drain_request_text(instance_id, reason, context.temp_allocator)
	if !deliver(socket, alias, text) do fmt.println("bridge drain: handoff request not typed; the old run is stopped at its deadline", instance_id)
	fmt.println("bridge drain: moved the old run aside", instance_id, "run", run_count, "pid", pid, "until", deadline_ms)
	bridge_run_drain_worker_ensure_started()
	return .Drained
}

// ---- the draining run's own calls ------------------------------------------

// bridge_run_drain_method_allowed: what a draining run may still call: only
// its handoff note, a self-addressed chat send. It reads nothing either: a
// chat read would mark messages read that now belong to the new run, and the
// Hub accepts the old run's token for the note write alone.
bridge_run_drain_method_allowed :: proc(method: string) -> bool {
	return method == "agent.chat.send"
}

// bridge_run_drain_handle answers every call from a draining run.
bridge_run_drain_handle :: proc(request_id, method, params: string, rec: Bridge_Local_Agent_Token_Record) -> (response: string, handled: bool) {
	if !bridge_run_drain_method_allowed(method) {
		return bridge_local_response_error(request_id, "run_replaced", "a newer run of this agent has taken over; this run may only send its handoff note to itself"), true
	}
	to := strings.trim_space(bridge_local_extract_json_string(params, "to", "", context.temp_allocator))
	if to != rec.agent_instance_id {
		return bridge_local_response_error(request_id, "run_replaced", "a newer run of this agent has taken over; send your handoff note to your own instance only"), true
	}
	body := bridge_local_extract_json_string(params, "body", "", context.temp_allocator)
	if strings.trim_space(body) == "" do return bridge_local_response_error(request_id, "bad_request", "handoff body is empty; resend it with --body"), true
	fx := bridge_run_drain_effects
	persist := fx.persist if fx.persist != nil else bridge_rollover_persist_default
	// One note per drained run: a retry of the same run updates nothing new.
	pctx_request_id := fmt.tprintf("handoff_%d_%s", rec.run_count, bridge_run_drain_short_id(rec.agent_instance_id))
	metadata := fmt.tprintf(`{{"kind":"handoff","run_count":%d}}`, rec.run_count)
	relay := persist(rec, pctx_request_id, body, metadata)
	defer delete(relay.body)
	acked := relay.ok && relay.status >= 200 && relay.status < 300 && strings.contains(relay.body, `"accepted":true`)
	if !acked {
		if !relay.ok do return bridge_local_response_error(request_id, "retryable_unavailable", "the handoff note was not saved (hub unreachable); send it again"), true
		return bridge_local_response_error(request_id, "hub_error", relay.body), true
	}
	message_id := bridge_local_extract_json_string(relay.body, "message_id", "", context.temp_allocator)
	bridge_run_drain_note_saved(rec.agent_instance_id, rec.run_count, message_id)
	return bridge_local_response_data(request_id, relay.body), true
}

// The Hub's request_id is at most 128 bytes; instance ids are far shorter, but
// never let one push the key past it.
@(private = "file")
bridge_run_drain_short_id :: proc(instance_id: string) -> string {
	return instance_id if len(instance_id) <= 96 else instance_id[:96]
}

// bridge_run_drain_note_saved hands the saved note to the live run as an unread
// message and closes the old run shortly after.
bridge_run_drain_note_saved :: proc(instance_id: string, run_count: int, message_id: string) {
	now := bridge_local_now_unix_ms()
	first := false
	sync.mutex_lock(&bridge_run_drain_mutex)
	for &d in bridge_run_drain_runs {
		if d.instance_id != instance_id || d.run_count != run_count do continue
		first = !d.note_saved
		d.note_saved = true
		d.close_at_ms = min(d.close_at_ms, now + BRIDGE_DRAIN_AFTER_NOTE_MS)
	}
	sync.mutex_unlock(&bridge_run_drain_mutex)
	if !first || message_id == "" do return
	deliver := bridge_run_drain_effects.deliver_note if bridge_run_drain_effects.deliver_note != nil else bridge_rollover_deliver_handoff_default
	if !deliver(instance_id, message_id) do fmt.println("bridge drain: handoff note saved but not announced; the new run finds it with chat catchup", instance_id)
}

// ---- sweep ------------------------------------------------------------------

bridge_run_drain_worker_ensure_started :: proc() {
	if bridge_run_drain_sync_effects do return
	if _, swapped := sync.atomic_compare_exchange_strong(&bridge_run_drain_worker_started, false, true); swapped {
		thread.run(proc() {
			for {
				time.sleep(BRIDGE_DRAIN_SWEEP_MS * time.Millisecond)
				socket := bridge_pty_liveness_socket()
				bridge_run_drain_sweep(socket, bridge_local_now_unix_ms())
				delete(socket)
				free_all(context.temp_allocator)
			}
		})
	}
}

// bridge_run_drain_sweep closes drained runs that are due (note saved, or past
// their deadline: the bridge's backstop for the daemon's own kill) or already
// gone, removes their run dirs and their draining anchors.
bridge_run_drain_sweep :: proc(socket: string, now: i64) {
	fx := bridge_run_drain_effects
	close := fx.close if fx.close != nil else bridge_pty_host_close
	remove_dir := fx.remove_dir if fx.remove_dir != nil else bridge_run_drain_remove_dir_default
	alive_of := fx.alive if fx.alive != nil else bridge_run_drain_alive_default
	due := make([dynamic]Bridge_Draining_Run, context.temp_allocator)
	sync.mutex_lock(&bridge_run_drain_mutex)
	for i := len(bridge_run_drain_runs) - 1; i >= 0; i -= 1 {
		d := bridge_run_drain_runs[i]
		alive, listed := alive_of(socket, d.alias)
		if now < d.close_at_ms && (alive || !listed) do continue
		append(&due, d)
		unordered_remove(&bridge_run_drain_runs, i)
	}
	sync.mutex_unlock(&bridge_run_drain_mutex)
	heap := runtime.heap_allocator()
	for d in due {
		// Close also reaps an exited child's tombstone.
		_ = close(socket, d.alias)
		remove_dir(d.run_dir)
		caller_registry_drop_draining(d.instance_id)
		fmt.println("bridge drain: retired the old run", d.instance_id, "run", d.run_count, "note_saved", d.note_saved)
		delete(d.instance_id, heap); delete(d.alias, heap); delete(d.run_dir, heap)
	}
	if !sync.atomic_load(&bridge_run_drain_orphans_checked) && socket != "" {
		sync.atomic_store(&bridge_run_drain_orphans_checked, true)
		bridge_run_drain_remove_orphan_dirs(socket)
	}
}

// bridge_run_drain_count is the number of runs currently drained (tests, status).
bridge_run_drain_count :: proc() -> int {
	sync.mutex_lock(&bridge_run_drain_mutex)
	defer sync.mutex_unlock(&bridge_run_drain_mutex)
	return len(bridge_run_drain_runs)
}

// bridge_run_drain_reset forgets every drained run (tests only).
bridge_run_drain_reset :: proc() {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&bridge_run_drain_mutex)
	defer sync.mutex_unlock(&bridge_run_drain_mutex)
	for d in bridge_run_drain_runs {
		delete(d.instance_id, heap); delete(d.alias, heap); delete(d.run_dir, heap)
	}
	clear(&bridge_run_drain_runs)
}

// A bridge restart forgets its drained runs; the daemon still kills them at
// their deadlines. Their run dirs are removed once no child runs there.
@(private = "file")
bridge_run_drain_remove_orphan_dirs :: proc(socket: string) {
	base := bridge_runtime_default_run_dir("x")
	defer delete(base)
	root := filepath.dir(base)
	dir, err := os.open(root)
	if err != nil do return
	defer os.close(dir)
	entries, read_err := os.read_dir(dir, -1, context.temp_allocator)
	if read_err != nil do return
	alive_of := bridge_run_drain_effects.alive if bridge_run_drain_effects.alive != nil else bridge_run_drain_alive_default
	for entry in entries {
		if entry.type != .Directory || !bridge_run_drain_is_alias(entry.name) do continue
		known := false
		sync.mutex_lock(&bridge_run_drain_mutex)
		for d in bridge_run_drain_runs do if d.alias == entry.name { known = true; break }
		sync.mutex_unlock(&bridge_run_drain_mutex)
		if known do continue
		alive, listed := alive_of(socket, entry.name)
		if !listed || alive do continue
		_ = os.remove_all(strings.concatenate({root, "/", entry.name}, context.temp_allocator))
	}
}

// ---- default effects -------------------------------------------------------

bridge_run_drain_rename_dir_default :: proc(from, to: string) -> bool {
	return os.rename(from, to) == nil
}

bridge_run_drain_remove_dir_default :: proc(path: string) {
	if path == "" || !bridge_run_drain_is_alias(filepath.base(path)) do return
	_ = os.remove_all(path)
}

// alive: the alias is a live child; listed: the PTY host answered.
bridge_run_drain_alive_default :: proc(socket, alias: string) -> (alive, listed: bool) {
	if socket == "" do return false, false
	roster, ok := bridge_pty_host_list(socket)
	if !ok do return false, false
	defer pty_host_reply_delete(roster)
	for a in roster.agents do if a.instance_id == alias do return a.alive, true
	return false, true
}
