package main

// The hosted-process conformance kit (REQ-HP-2, docs/hosted-processes.md). Every kind's adapter runs
// hosted_conformance_run with a harness that drives the kind's own start, restart and reconcile
// paths; the kit checks the lifecycle the core promises:
//
//   1. spawn -> bridge restart -> adopted with the same pid
//   2. a kill after the restart is reported, once
//   3. a death during the bridge's outage is reported
//   4. a restart over the daemon's exited tombstone succeeds
//   5. a start during the reconcile window is refused with the retriable bridge_reconciling, then succeeds
//   6. a new daemon identity marks every old entry exited
//
// The kit also provides Hosted_Fake_Daemon, an in-memory daemon that behaves like ham-pty-host with
// REQ-HP-6 (identity, meta in the roster, exited tombstones replaced on spawn). A harness may run the
// kit on it and, opt-in, on a real ham-pty-host.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:os"
import "core:testing"
import "base:runtime"

// Hosted_Conformance is what a kind hands the kit. Every proc drives the kind's PRODUCTION path.
//   start:          the kind's start command as the Hub sends it, gate included; "" or a refusal code
//   restart_bridge: forget everything this bridge process holds in memory (disk and daemon stay)
//   reconcile:      the kind's reconcile entry; false when it could not complete
//   kill:           end the process behind the daemon's back, and wait until the daemon saw it
//   restart_daemon: replace the daemon: a new identity, the old daemon's processes gone
//   live_pid:       the pid the kind's runtime holds for the key while it believes it alive
//   exits:          how many exits the kind reported to the Hub for the key
Hosted_Conformance :: struct {
	data:           rawptr,
	start:          proc(h: ^Hosted_Conformance, key: string, generation: int) -> (pid: i32, code: string),
	restart_bridge: proc(h: ^Hosted_Conformance),
	reconcile:      proc(h: ^Hosted_Conformance) -> bool,
	kill:           proc(h: ^Hosted_Conformance, key: string),
	restart_daemon: proc(h: ^Hosted_Conformance),
	live_pid:       proc(h: ^Hosted_Conformance, key: string) -> (pid: i32, live: bool),
	exits:          proc(h: ^Hosted_Conformance, key: string) -> int,
	keys:           [6]string, // one distinct key per case
}

hosted_conformance_run :: proc(t: ^testing.T, h: ^Hosted_Conformance, loc := #caller_location) {
	start_ok :: proc(t: ^testing.T, h: ^Hosted_Conformance, key: string, generation: int, loc: runtime.Source_Code_Location) -> i32 {
		pid, code := h.start(h, key, generation)
		testing.expectf(t, code == "" && pid > 0, "start %s/%d: %q pid %d", key, generation, code, pid, loc = loc)
		return pid
	}
	// The bridge starts up: the first pass decides everything.
	testing.expect(t, h.reconcile(h), "first reconcile", loc = loc)

	// 1. spawn -> bridge restart -> adopted with the same pid.
	k1 := h.keys[0]
	pid1 := start_ok(t, h, k1, 0, loc)
	h.restart_bridge(h)
	testing.expect(t, h.reconcile(h), "reconcile after the restart", loc = loc)
	adopted, live := h.live_pid(h, k1)
	testing.expectf(t, live && adopted == pid1, "1: adopted %d (live %v), spawned %d", adopted, live, pid1, loc = loc)
	testing.expect_value(t, h.exits(h, k1), 0, loc = loc)
	again, again_code := h.start(h, k1, 0) // the Hub sends the same start again: nothing new runs
	testing.expectf(t, again_code == "" && again == pid1, "1: the same start answers %d %q", again, again_code, loc = loc)

	// 2. a kill after the restart is reported, once.
	h.kill(h, k1)
	testing.expect(t, h.reconcile(h), loc = loc)
	testing.expect_value(t, h.exits(h, k1), 1, loc = loc)
	_, live = h.live_pid(h, k1)
	testing.expect(t, !live, "2: not live after its exit", loc = loc)
	testing.expect(t, h.reconcile(h), loc = loc)
	testing.expect_value(t, h.exits(h, k1), 1, loc = loc)

	// 3. a death during the outage is reported.
	k3 := h.keys[1]
	_ = start_ok(t, h, k3, 0, loc)
	h.restart_bridge(h)
	h.kill(h, k3)
	testing.expect(t, h.reconcile(h), loc = loc)
	testing.expect_value(t, h.exits(h, k3), 1, loc = loc)
	_, live = h.live_pid(h, k3)
	testing.expect(t, !live, "3: not live", loc = loc)

	// 4. a restart over the daemon's exited tombstone succeeds (nobody reconciled in between).
	k4 := h.keys[2]
	pid4 := start_ok(t, h, k4, 0, loc)
	h.kill(h, k4)
	pid4b := start_ok(t, h, k4, 1, loc)
	testing.expectf(t, pid4b != pid4, "4: a new process (%d after %d)", pid4b, pid4, loc = loc)
	got, still := h.live_pid(h, k4)
	testing.expect(t, still && got == pid4b, "4: the new run is live", loc = loc)

	// 5. a start during the reconcile window is retried.
	k5 := h.keys[3]
	h.restart_bridge(h)
	_, refused := h.start(h, k5, 0)
	testing.expect_value(t, refused, "bridge_reconciling", loc = loc)
	testing.expect(t, h.reconcile(h), loc = loc)
	_ = start_ok(t, h, k5, 0, loc)

	// 6. a new daemon identity marks every old entry exited (k4 and k5 run on the old one).
	h.restart_daemon(h)
	testing.expect(t, h.reconcile(h), loc = loc)
	testing.expect(t, h.exits(h, k4) >= 1, "6: the run on the old daemon is reported", loc = loc)
	testing.expect_value(t, h.exits(h, k5), 1, loc = loc)
	_, live = h.live_pid(h, k5)
	testing.expect(t, !live, "6: not live", loc = loc)
	k6 := h.keys[4]
	_ = start_ok(t, h, k6, 0, loc) // and the new daemon runs new starts
}

// ── An in-memory daemon ─────────────────────────────────────────────────────

Hosted_Fake_Entry :: struct {
	key, meta: string, // heap
	pid:       i32,
	alive:     bool,
	code:      i32,
}

// Hosted_Fake_Daemon is a ham-pty-host with REQ-HP-6 in memory. Its pids are above every OS's pid
// range, so an identity probe always finds them gone.
Hosted_Fake_Daemon :: struct {
	mu:          sync.Mutex,
	id:          string, // heap; "" answers like a daemon from before REQ-HP-6
	generation:  int,
	entries:     [dynamic]Hosted_Fake_Entry,
	next_pid:    i32,
	reachable:   bool,
	spawns, closes: int,
	// on_list runs once, after a list took its snapshot and before it returns, outside the daemon's
	// lock: a test lands work between a reconcile pass's roster read and its actions here.
	on_list:     proc(d: ^Hosted_Fake_Daemon),
	on_list_data: rawptr,
	// refuse_next refuses the next spawn, once.
	refuse_next: Hosted_Fake_Refusal,
}

Hosted_Fake_Refusal :: enum {
	None,
	Collide, // a duplicate start lands first: a live entry holds the key, then "already exists"
	Fail,    // a genuine spawn failure: nothing is left under the key
}

hosted_fake_daemon_init :: proc(d: ^Hosted_Fake_Daemon) {
	d.next_pid, d.reachable = 4_300_000, true
	hosted_fake_daemon_replace(d)
}

// hosted_fake_daemon_replace starts a new daemon: a new identity, and every process gone with the old.
hosted_fake_daemon_replace :: proc(d: ^Hosted_Fake_Daemon) {
	sync.mutex_guard(&d.mu)
	heap := runtime.default_allocator()
	for e in d.entries {
		delete(e.key, heap)
		delete(e.meta, heap)
	}
	clear(&d.entries)
	d.generation += 1
	delete(d.id, heap)
	d.id = fmt.aprintf("phd_fake_%d", d.generation, allocator = heap)
}

hosted_fake_daemon_destroy :: proc(d: ^Hosted_Fake_Daemon) {
	heap := runtime.default_allocator()
	for e in d.entries {
		delete(e.key, heap)
		delete(e.meta, heap)
	}
	delete(d.entries)
	delete(d.id, heap)
}

hosted_fake_daemon_kill :: proc(d: ^Hosted_Fake_Daemon, key: string, code: i32 = 137) -> bool {
	sync.mutex_guard(&d.mu)
	for &e in d.entries {
		if e.key != key || !e.alive do continue
		e.alive, e.code = false, code
		return true
	}
	return false
}

// hosted_fake_daemon_hold puts an entry in the roster as another bridge (or an older one) left it.
hosted_fake_daemon_hold :: proc(d: ^Hosted_Fake_Daemon, key: string, pid: i32, alive: bool, meta := "", code: i32 = 0) {
	sync.mutex_guard(&d.mu)
	heap := runtime.default_allocator()
	append(&d.entries, Hosted_Fake_Entry{strings.clone(key, heap), strings.clone(meta, heap) if meta != "" else "", pid, alive, code})
}

hosted_fake_daemon_pid :: proc(d: ^Hosted_Fake_Daemon, key: string) -> (i32, bool) {
	sync.mutex_guard(&d.mu)
	for e in d.entries do if e.key == key do return e.pid, e.alive
	return 0, false
}

hosted_fake_daemon :: proc(d: ^Hosted_Fake_Daemon) -> Hosted_Daemon {
	identity :: proc(data: rawptr) -> (string, bool) {
		d := (^Hosted_Fake_Daemon)(data)
		sync.mutex_guard(&d.mu)
		if !d.reachable do return "", false
		return strings.clone(d.id, context.temp_allocator), true
	}
	list :: proc(data: rawptr) -> ([]Hosted_Roster_Entry, bool) {
		d := (^Hosted_Fake_Daemon)(data)
		agents := make([dynamic]Pty_Host_Agent_Info, context.temp_allocator)
		roster: []Hosted_Roster_Entry
		{
			sync.mutex_guard(&d.mu)
			if !d.reachable do return nil, false
			for e in d.entries {
				append(&agents, Pty_Host_Agent_Info {
					instance_id = e.key, pid = e.pid, alive = e.alive, exit_code = e.code, has_exit_code = !e.alive,
					meta_json = e.meta, has_meta = e.meta != "",
				})
			}
			// Decoded under the lock: the rows borrow the entries' strings.
			roster = hosted_roster_from_agents(agents[:])
		}
		// The snapshot is taken; whatever the hook does now, the caller's roster predates it.
		if hook := d.on_list; hook != nil {
			d.on_list = nil // once
			hook(d)
		}
		return roster, true
	}
	spawn :: proc(data: rawptr, req: Pty_Host_Spawn_Request) -> (i32, string, bool) {
		d := (^Hosted_Fake_Daemon)(data)
		sync.mutex_guard(&d.mu)
		if !d.reachable do return 0, "", false
		heap := runtime.default_allocator()
		refusal := d.refuse_next
		d.refuse_next = .None
		switch refusal {
		case .None:
		case .Fail: return 0, "", false
		case .Collide:
			d.next_pid += 1
			append(&d.entries, Hosted_Fake_Entry{strings.clone(req.instance, heap), "", d.next_pid, true, 0})
			return 0, "", false
		}
		for e, i in d.entries {
			if e.key != req.instance do continue
			if e.alive do return 0, "", false // "already exists"
			delete(e.key, heap)
			delete(e.meta, heap)
			ordered_remove(&d.entries, i) // REQ-VOICE-2: an exited tombstone is replaced
			break
		}
		d.spawns += 1
		d.next_pid += 1
		meta := strings.clone(req.meta_json, heap) if req.has_meta else ""
		append(&d.entries, Hosted_Fake_Entry{strings.clone(req.instance, heap), meta, d.next_pid, true, 0})
		pipe_generation := fmt.tprintf("pg_%d", d.next_pid) if req.mode == .Pipe else ""
		return d.next_pid, pipe_generation, true
	}
	close :: proc(data: rawptr, key: string) -> bool {
		d := (^Hosted_Fake_Daemon)(data)
		sync.mutex_guard(&d.mu)
		d.closes += 1
		heap := runtime.default_allocator()
		for e, i in d.entries {
			if e.key != key do continue
			delete(e.key, heap)
			delete(e.meta, heap)
			ordered_remove(&d.entries, i)
			return true
		}
		return false
	}
	return {d, identity, list, spawn, close, nil} // one spawn for both: the fake binds a pipe generation itself
}

// The fake has a single process-wide instance a production path can reach through
// hosted_daemon_provider. Hold bridge_test_config_mutex around hosted_fake_install / _restore.
@(private = "file")
hosted_fake_installed: ^Hosted_Fake_Daemon

hosted_fake_install :: proc(d: ^Hosted_Fake_Daemon) -> (previous: proc() -> Hosted_Daemon) {
	hosted_fake_installed = d
	previous = hosted_daemon_provider
	hosted_daemon_provider = proc() -> Hosted_Daemon { return hosted_fake_daemon(hosted_fake_installed) }
	return
}

hosted_fake_restore :: proc(previous: proc() -> Hosted_Daemon) {
	hosted_daemon_provider = previous
	hosted_fake_installed = nil
}

// ── Exits the Hub was told about ────────────────────────────────────────────

// hosted_test_exits counts the shell_exited frames queued for a session.
hosted_test_exits :: proc(session_id: string) -> int {
	needle := fmt.tprintf(`"session_id":%q`, session_id)
	sync.mutex_guard(&bridge_runtime_mutex)
	n := 0
	for out in bridge_shell_exited_outgoing do if strings.contains(out.event_json, needle) do n += 1
	return n
}

// hosted_test_exits_drop removes a session's queued frames and their outbox files.
hosted_test_exits_drop :: proc(session_id: string) {
	needle := fmt.tprintf(`"session_id":%q`, session_id)
	sync.mutex_guard(&bridge_runtime_mutex)
	for i := len(bridge_shell_exited_outgoing) - 1; i >= 0; i -= 1 {
		out := bridge_shell_exited_outgoing[i]
		if !strings.contains(out.event_json, needle) do continue
		delete(out.event_json)
		if out.outbox_path != "" {
			_ = os.remove(out.outbox_path)
			delete(out.outbox_path)
		}
		ordered_remove(&bridge_shell_exited_outgoing, i)
	}
}

// hosted_test_exit_frame returns the latest frame queued for a session. Temp.
hosted_test_exit_frame :: proc(session_id: string) -> (frame: string, found: bool) {
	needle := fmt.tprintf(`"session_id":%q`, session_id)
	sync.mutex_guard(&bridge_runtime_mutex)
	for out in bridge_shell_exited_outgoing {
		if strings.contains(out.event_json, needle) do frame, found = strings.clone(out.event_json, context.temp_allocator), true
	}
	return
}

// ── The kit on the fake, with a minimal adapter ─────────────────────────────

// A kind in a few lines: what the core needs from any adapter, and nothing app-specific. It proves the
// kit and the core together before an adapter's own harness runs them.
@(private = "file")
Toy :: struct {
	env:      Hosted_Env,
	daemon:   Hosted_Fake_Daemon,
	adapter:  Hosted_Adapter,
	live:     map[string]i32, // key -> pid, this "bridge process"'s memory
	reported: map[string]int,
	intents:  map[string]int, // the Hub's wish: key -> generation (durable)
}

@(private = "file")
toy_harness :: proc(toy: ^Toy) -> Hosted_Conformance {
	return {
		data = toy,
		start = proc(h: ^Hosted_Conformance, key: string, generation: int) -> (i32, string) {
			toy := (^Toy)(h.data)
			if code := hosted_gate(kick = nil); code != "" do return 0, code
			req := Pty_Host_Spawn_Request{instance = key}
			pid, _, code := hosted_spawn(&toy.env, &toy.adapter, {key = key, generation = generation, spec_digest = "toy", request = &req})
			if code != "" do return 0, code
			toy.live[key] = pid
			toy.intents[key] = generation
			return pid, ""
		},
		restart_bridge = proc(h: ^Hosted_Conformance) {
			toy := (^Toy)(h.data)
			clear(&toy.live)
			hosted_gate_reset()
		},
		reconcile = proc(h: ^Hosted_Conformance) -> bool {
			toy := (^Toy)(h.data)
			_, ok := hosted_reconcile_pass(&toy.env, &toy.adapter)
			hosted_gate_record(ok, !ok)
			return ok
		},
		kill = proc(h: ^Hosted_Conformance, key: string) {
			_ = hosted_fake_daemon_kill(&(^Toy)(h.data).daemon, key)
		},
		restart_daemon = proc(h: ^Hosted_Conformance) {
			hosted_fake_daemon_replace(&(^Toy)(h.data).daemon)
		},
		live_pid = proc(h: ^Hosted_Conformance, key: string) -> (i32, bool) {
			pid, live := (^Toy)(h.data).live[key]
			return pid, live
		},
		exits = proc(h: ^Hosted_Conformance, key: string) -> int {
			return (^Toy)(h.data).reported[key]
		},
		keys = {"toy_1", "toy_3", "toy_4", "toy_5", "toy_6", "toy_7"},
	}
}

@(private = "file")
toy_adapter :: proc(toy: ^Toy) -> Hosted_Adapter {
	return {
		kind = "toy", data = toy,
		hub_intents = proc(a: ^Hosted_Adapter, _: []Hosted_Roster_Entry) -> []Hosted_Intent {
			toy := (^Toy)(a.data)
			out := make([dynamic]Hosted_Intent, context.temp_allocator)
			for key, generation in toy.intents do append(&out, Hosted_Intent{key = key, generation = generation})
			return out[:]
		},
		on_adopt = proc(a: ^Hosted_Adapter, key: string, generation: int, pid: i32) -> bool {
			toy := (^Toy)(a.data)
			if key not_in toy.intents do return false
			toy.live[key] = pid
			return true
		},
		on_exited = proc(a: ^Hosted_Adapter, key: string, generation: int, exit: Hosted_Exit) -> (bool, int) {
			toy := (^Toy)(a.data)
			current, wanted := toy.intents[key]
			if !wanted do return false, 0
			delete_key(&toy.live, key)
			delete_key(&toy.intents, key)
			toy.reported[key] += 1
			return true, generation if generation >= 0 else current
		},
		health = proc(a: ^Hosted_Adapter, key: string) -> Hosted_Health { return .Alive },
	}
}

@(test)
test_hosted_conformance_kit_on_a_minimal_adapter :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hosted_gate_reset()
	defer hosted_gate_reset()
	toy: Toy
	toy.live = make(map[string]i32, allocator = context.temp_allocator)
	toy.reported = make(map[string]int, allocator = context.temp_allocator)
	toy.intents = make(map[string]int, allocator = context.temp_allocator)
	dir := fmt.tprintf("%s/.cache/heimdall-tests/hosted-toy-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	vcs_test_rm(dir)
	defer vcs_test_rm(dir)
	hosted_fake_daemon_init(&toy.daemon)
	defer hosted_fake_daemon_destroy(&toy.daemon)
	toy.env = {dir, hosted_fake_daemon(&toy.daemon)}
	toy.adapter = toy_adapter(&toy)
	h := toy_harness(&toy)
	hosted_conformance_run(t, &h)
}

// The meta a spawn carries decodes back from the roster; another kind's or a meta-less row is not
// this kind's.
@(test)
test_hosted_meta_round_trips_through_the_roster :: proc(t: ^testing.T) {
	meta := hosted_meta_json("app", 7, "d1")
	defer delete(meta)
	parsed: Hosted_Meta
	testing.expect(t, json.unmarshal_string(meta, &parsed, allocator = context.temp_allocator) == nil)
	testing.expect(t, parsed.hosted_kind == "app" && parsed.generation == 7 && parsed.spec_digest == "d1", meta)
	rows := hosted_roster_from_agents({
		{instance_id = "a", pid = 1, alive = true, meta_json = meta, has_meta = true},
		{instance_id = "b", pid = 2, alive = false, has_exit_code = true, exit_code = 3},
		{instance_id = "c", pid = 3, alive = true, meta_json = "not json", has_meta = true},
	})
	testing.expect(t, rows[0].has_meta && rows[0].kind == "app" && rows[0].generation == 7)
	testing.expect(t, !rows[1].has_meta && rows[1].has_exit_code && rows[1].exit_code == 3)
	testing.expect(t, !rows[2].has_meta)
}
