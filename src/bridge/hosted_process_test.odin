package main

// Unit tests of the hosted-process core (hosted_process.odin): the reconcile table, the spawn path,
// the ledger, the gate and three-state health. The lifecycle as a whole is the conformance kit's.

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"

@(private = "file")
gone :: proc(_: Bridge_Agent_Process_Identity) -> Bridge_Agent_Process_State { return .Gone }
@(private = "file")
alive :: proc(_: Bridge_Agent_Process_Identity) -> Bridge_Agent_Process_State { return .Alive }
@(private = "file")
unreadable :: proc(_: Bridge_Agent_Process_Identity) -> Bridge_Agent_Process_State { return .Unknown }

@(private = "file")
decide_one :: proc(daemon_id: string, roster: []Hosted_Roster_Entry, records: []Hosted_Record, intents: []Hosted_Intent, probe: Hosted_Identity_Probe = gone) -> Hosted_Decision {
	out := hosted_decide("app", daemon_id, roster, records, intents, probe)
	if len(out) != 1 do return {action = Hosted_Action(255)}
	return out[0]
}

@(test)
test_hosted_decide_table :: proc(t: ^testing.T) {
	running := Hosted_Record{kind = "app", key = "k", generation = 2, identity = {pid = 50, start = 9}, daemon_id = "phd_a", state = .Running}
	spawning := running
	spawning.state = .Spawning
	meta := Hosted_Roster_Entry{key = "k", pid = 51, alive = true, kind = "app", generation = 3, has_meta = true}

	// Alive in the roster: adopted, with the roster's generation and pid.
	d := decide_one("phd_a", {meta}, {running}, nil)
	testing.expect(t, d.action == .Adopt && d.pid == 51 && d.generation == 3, fmt.tprint(d))
	// Alive without meta (spawned by an older bridge): the record's generation.
	plain := Hosted_Roster_Entry{key = "k", pid = 52, alive = true}
	d = decide_one("phd_a", {plain}, {running}, nil)
	testing.expect(t, d.action == .Adopt && d.pid == 52 && d.generation == 2, fmt.tprint(d))
	// Exited in the roster: reported with the daemon's code, and the tombstone closed.
	dead := Hosted_Roster_Entry{key = "k", pid = 50, exit_code = 3, has_exit_code = true}
	d = decide_one("phd_a", {dead}, {running}, nil)
	testing.expect(t, d.action == .Report_Exited && d.close && d.exit.code_set && d.exit.code == 3 && !d.exit.lost, fmt.tprint(d))
	// Another kind's row under the same id is not ours: the record is decided as absent.
	other := meta
	other.kind = "browser"
	d = decide_one("phd_a", {other}, {running}, nil)
	testing.expect(t, d.action == .Report_Exited && d.exit.lost && !d.close, fmt.tprint(d))
	// Absent from the complete roster of the same daemon.
	d = decide_one("phd_a", nil, {running}, nil, gone)
	testing.expect(t, d.action == .Report_Exited && d.exit.lost, fmt.tprint(d))
	d = decide_one("phd_a", nil, {running}, nil, alive)
	testing.expect_value(t, d.action, Hosted_Action.Orphan) // alive outside the daemon: never reported
	d = decide_one("phd_a", nil, {running}, nil, unreadable)
	testing.expect_value(t, d.action, Hosted_Action.Keep)
	// ...or of a new daemon: gone with the old one, whatever the pid says.
	d = decide_one("phd_b", nil, {running}, nil, alive)
	testing.expect(t, d.action == .Report_Exited && d.exit.lost, fmt.tprint(d))
	// A daemon that cannot say who it is never counts as new.
	d = decide_one("", nil, {running}, nil, alive)
	testing.expect_value(t, d.action, Hosted_Action.Orphan)
	// A spawn that never happened is forgotten, a tombstone under it closed; an intent confirms it did.
	d = decide_one("phd_a", nil, {spawning}, nil)
	testing.expect_value(t, d.action, Hosted_Action.Forget)
	d = decide_one("phd_a", {dead}, {spawning}, nil)
	testing.expect(t, d.action == .Forget && d.close, fmt.tprint(d))
	d = decide_one("phd_a", nil, {spawning}, {{key = "k", generation = 2}})
	testing.expect(t, d.action == .Report_Exited && d.exit.lost, fmt.tprint(d))
	// A spawn whose ledger write raced the crash: alive, so adopted.
	d = decide_one("phd_a", {meta}, {spawning}, nil)
	testing.expect_value(t, d.action, Hosted_Action.Adopt)
	// Known only from an intent (a session from before the ledger): adopted when alive, else reported.
	d = decide_one("phd_a", {plain}, nil, {{key = "k", generation = 4, pid = 52}})
	testing.expect(t, d.action == .Adopt && d.generation == 4, fmt.tprint(d))
	d = decide_one("phd_a", nil, nil, {{key = "k", generation = 4, pid = 52}}, unreadable)
	testing.expect(t, d.action == .Report_Exited && d.generation == 4, fmt.tprint(d)) // no recorded start time to wait on
	// Rows of this kind nobody owns.
	d = decide_one("phd_a", {dead_of_kind()}, nil, nil)
	testing.expect_value(t, d.action, Hosted_Action.Close_Tombstone)
	d = decide_one("phd_a", {meta}, nil, nil)
	testing.expect_value(t, d.action, Hosted_Action.Orphan)
	// Rows without meta and nobody's: another kind's business, untouched.
	testing.expect_value(t, len(hosted_decide("app", "phd_a", {plain, dead}, nil, nil, gone)), 0)
}

@(private = "file")
dead_of_kind :: proc() -> Hosted_Roster_Entry {
	return {key = "k", pid = 7, kind = "app", generation = 1, has_meta = true, has_exit_code = true}
}

@(test)
test_hosted_ledger_round_trip :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/.cache/heimdall-tests/hosted-ledger-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	vcs_test_rm(dir)
	defer vcs_test_rm(dir)
	// A key may hold a slash (the browser's will): the file name is its hex.
	r := Hosted_Record{kind = "app", key = "browser/abc", generation = 5, spec_digest = "dd", identity = {pid = 9, start = 10, boot = 11}, daemon_id = "phd_x", state = .Spawning}
	testing.expect(t, hosted_ledger_save(dir, r))
	got, ok := hosted_ledger_get(dir, "app", "browser/abc")
	testing.expect(t, ok && got.key == r.key && got.generation == 5 && got.identity == r.identity && got.daemon_id == "phd_x" && got.state == .Spawning && got.spec_digest == "dd", fmt.tprint(got))
	r.state = .Running
	testing.expect(t, hosted_ledger_save(dir, r))
	all := hosted_ledger_load(dir, "app")
	testing.expect(t, len(all) == 1 && all[0].state == .Running)
	testing.expect_value(t, len(hosted_ledger_load(dir, "toy")), 0) // kinds do not mix
	// Garbage beside the records is skipped, not fatal.
	_ = os.write_entire_file(fmt.tprintf("%s/hosted/app/zz.json", dir), transmute([]byte)string("{"))
	testing.expect_value(t, len(hosted_ledger_load(dir, "app")), 1)
	hosted_ledger_delete(dir, "app", "browser/abc")
	_, ok = hosted_ledger_get(dir, "app", "browser/abc")
	testing.expect(t, !ok)
	// Unusable keys and kinds are refused.
	testing.expect(t, !hosted_ledger_save(dir, {kind = "app", key = "has space"}))
	testing.expect(t, !hosted_ledger_save(dir, {kind = "../x", key = "k"}))
}

@(test)
test_hosted_spawn_path :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/.cache/heimdall-tests/hosted-spawn-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	vcs_test_rm(dir)
	defer vcs_test_rm(dir)
	d: Hosted_Fake_Daemon
	hosted_fake_daemon_init(&d)
	defer hosted_fake_daemon_destroy(&d)
	env := Hosted_Env{dir, hosted_fake_daemon(&d)}
	a := Hosted_Adapter{kind = "app"}

	// The ledger is written before the spawn: `ready` runs first and sees none, the spawn sees spawning.
	Probe :: struct {
		dir:        string,
		seen_ready: bool,
	}
	probe := Probe{dir = dir}
	ready :: proc(data: rawptr) -> string {
		p := (^Probe)(data)
		_, p.seen_ready = hosted_ledger_get(p.dir, "app", "sh_1")
		return ""
	}
	req := Pty_Host_Spawn_Request{instance = "sh_1"}
	pid, reused, code := hosted_spawn(&env, &a, {key = "sh_1", generation = 0, spec_digest = "x", request = &req, ready = ready, ready_data = &probe})
	testing.expect(t, code == "" && pid > 0 && !reused && !probe.seen_ready)
	testing.expect(t, req.meta_json == "" && !req.has_meta, "the caller's request is given back as it was")
	r, ok := hosted_ledger_get(dir, "app", "sh_1")
	testing.expect(t, ok && r.state == .Running && r.identity.pid == pid && r.daemon_id == d.id && r.generation == 0, fmt.tprint(r))

	// The same generation again: the live process is the answer.
	again, reused_again, code_again := hosted_spawn(&env, &a, {key = "sh_1", generation = 0, request = &req})
	testing.expect(t, code_again == "" && reused_again && again == pid)
	testing.expect_value(t, d.spawns, 1)

	// A newer generation replaces it: the old entry is closed first.
	closes := d.closes
	newer, _, code_newer := hosted_spawn(&env, &a, {key = "sh_1", generation = 1, request = &req})
	testing.expect(t, code_newer == "" && newer != pid && d.closes == closes + 1)

	// Over an exited tombstone.
	testing.expect(t, hosted_fake_daemon_kill(&d, "sh_1"))
	third, _, code_third := hosted_spawn(&env, &a, {key = "sh_1", generation = 2, request = &req})
	testing.expect(t, code_third == "" && third != newer)

	// A refusal from `ready` leaves no record; a failed spawn removes its record.
	refuse :: proc(_: rawptr) -> string { return "app_port_in_use" }
	_, _, code = hosted_spawn(&env, &a, {key = "sh_2", generation = 0, request = &req, ready = refuse})
	testing.expect_value(t, code, "app_port_in_use")
	_, ok = hosted_ledger_get(dir, "app", "sh_2")
	testing.expect(t, !ok)
	sync.mutex_lock(&d.mu)
	d.reachable = false
	sync.mutex_unlock(&d.mu)
	_, _, code = hosted_spawn(&env, &a, {key = "sh_2", generation = 0, request = &req})
	testing.expect_value(t, code, "pty_host_unreachable")
	_, _, code = hosted_spawn(&env, &a, {key = "bad key", generation = 0, request = &req})
	testing.expect_value(t, code, "invalid_payload")
}

// REQ-HP-7: a spawn the daemon refuses because a live entry holds the key started nothing, so it is
// spawn_collision (waited out by the Hub), not spawn_failed (an attempt that spends a restart).
@(test)
test_hosted_spawn_collision :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/.cache/heimdall-tests/hosted-collision-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	vcs_test_rm(dir)
	defer vcs_test_rm(dir)
	d: Hosted_Fake_Daemon
	hosted_fake_daemon_init(&d)
	defer hosted_fake_daemon_destroy(&d)
	env := Hosted_Env{dir, hosted_fake_daemon(&d)}
	a := Hosted_Adapter{kind = "app"}
	req := Pty_Host_Spawn_Request{instance = "sh_c"}

	// A duplicate start lands while this one waits in `ready`: the live entry wins, nothing is
	// recorded for this start, and the code names the collision.
	d.refuse_next = .Collide
	_, reused, code := hosted_spawn(&env, &a, {key = "sh_c", generation = 0, request = &req})
	testing.expect_value(t, code, "spawn_collision")
	testing.expect(t, !reused)
	_, live := hosted_fake_daemon_pid(&d, "sh_c")
	testing.expect(t, live, "the colliding process is left running")
	_, recorded := hosted_ledger_get(dir, "app", "sh_c")
	testing.expect(t, !recorded, "no record was there before: none is left")

	// A record already there (the live process's own) is given back, not deleted.
	testing.expect(t, hosted_fake_daemon_kill(&d, "sh_c"))
	pid, _, first := hosted_spawn(&env, &a, {key = "sh_c", generation = 1, spec_digest = "d1", request = &req})
	testing.expect(t, first == "" && pid > 0)
	d.refuse_next = .Collide
	_, _, code = hosted_spawn(&env, &a, {key = "sh_c", generation = 2, spec_digest = "d2", request = &req})
	testing.expect_value(t, code, "spawn_collision")
	r, ok := hosted_ledger_get(dir, "app", "sh_c")
	testing.expect(t, ok && r.generation == 1 && r.spec_digest == "d1" && r.state == .Running && r.identity.pid == pid, fmt.tprint(r))

	// A genuine failure leaves nothing under the key: spawn_failed, and its record is removed.
	d.refuse_next = .Fail
	_, _, code = hosted_spawn(&env, &a, {key = "sh_f", generation = 0, request = &req})
	testing.expect_value(t, code, "spawn_failed")
	_, recorded = hosted_ledger_get(dir, "app", "sh_f")
	testing.expect(t, !recorded)
	testing.expect_value(t, contracts.bridge_infra_refusal("spawn_collision"), true)
	testing.expect_value(t, contracts.bridge_infra_refusal("spawn_failed"), false)
}

// A reconcile pass that read the roster before a spawn landed must not judge that spawn by it: a
// restart over a tombstone would be closed as the tombstone, and a brand-new start (no intent yet)
// forgotten. The fake daemon starts a spawn on another thread in the middle of the pass's roster read.
@(private = "file")
Interleave :: struct {
	env:        ^Hosted_Env,
	adapter:    ^Hosted_Adapter,
	key:        string,
	generation: int,
	pid:        i32,
	code:       string,
	done:       bool,
	th:         ^thread.Thread,
}

@(private = "file")
Interleave_Kind :: struct {
	intents:  map[string]int,
	reported: map[string]int, // key -> generation reported
	mu:       sync.Mutex,
}

@(private = "file")
interleave_adapter :: proc(k: ^Interleave_Kind) -> Hosted_Adapter {
	return {
		kind = "toy", data = k,
		hub_intents = proc(a: ^Hosted_Adapter, _: []Hosted_Roster_Entry) -> []Hosted_Intent {
			k := (^Interleave_Kind)(a.data)
			sync.mutex_guard(&k.mu)
			out := make([dynamic]Hosted_Intent, context.temp_allocator)
			for key, generation in k.intents do append(&out, Hosted_Intent{key = key, generation = generation})
			return out[:]
		},
		on_adopt = proc(a: ^Hosted_Adapter, key: string, generation: int, pid: i32) -> bool { return true },
		on_exited = proc(a: ^Hosted_Adapter, key: string, generation: int, exit: Hosted_Exit) -> (bool, int) {
			k := (^Interleave_Kind)(a.data)
			sync.mutex_guard(&k.mu)
			k.reported[key] = generation
			return true, generation
		},
		health = proc(a: ^Hosted_Adapter, key: string) -> Hosted_Health { return .Alive },
	}
}

@(private = "file")
interleave_hook :: proc(d: ^Hosted_Fake_Daemon) {
	job := (^Interleave)(d.on_list_data)
	job.th = thread.create(proc(th: ^thread.Thread) {
		job := (^Interleave)(th.data)
		req := Pty_Host_Spawn_Request{instance = job.key}
		pid, _, code := hosted_spawn(job.env, job.adapter, {key = job.key, generation = job.generation, spec_digest = "x", request = &req})
		job.pid, job.code = pid, code
		sync.atomic_store(&job.done, true)
		free_all(context.temp_allocator)
	})
	job.th.data = job
	thread.start(job.th)
	// Long enough for an unserialised spawn to land before the pass reads the ledger.
	for _ in 0 ..< 60 {
		if sync.atomic_load(&job.done) do break
		time.sleep(5 * time.Millisecond)
	}
}

@(test)
test_hosted_pass_is_serialised_against_spawn :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/.cache/heimdall-tests/hosted-interleave-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	vcs_test_rm(dir)
	defer vcs_test_rm(dir)
	d: Hosted_Fake_Daemon
	hosted_fake_daemon_init(&d)
	defer hosted_fake_daemon_destroy(&d)
	env := Hosted_Env{dir, hosted_fake_daemon(&d)}
	k := Interleave_Kind{intents = make(map[string]int, allocator = context.temp_allocator), reported = make(map[string]int, allocator = context.temp_allocator)}
	a := interleave_adapter(&k)

	// 1. Restart over a tombstone: generation 0 crashed; the Hub's restart to 1 lands mid-pass.
	req := Pty_Host_Spawn_Request{instance = "k1"}
	_, _, code := hosted_spawn(&env, &a, {key = "k1", generation = 0, request = &req})
	testing.expect_value(t, code, "")
	k.intents["k1"] = 0
	testing.expect(t, hosted_fake_daemon_kill(&d, "k1"))
	job := Interleave{env = &env, adapter = &a, key = "k1", generation = 1}
	d.on_list, d.on_list_data = interleave_hook, &job
	_, ok := hosted_reconcile_pass(&env, &a, gone)
	testing.expect(t, ok)
	thread.join(job.th)
	thread.destroy(job.th)
	testing.expect_value(t, job.code, "")
	pid, live := hosted_fake_daemon_pid(&d, "k1")
	testing.expectf(t, live && pid == job.pid, "the new generation runs: %d live=%v, spawned %d", pid, live, job.pid)
	r, recorded := hosted_ledger_get(dir, "toy", "k1")
	testing.expect(t, recorded && r.generation == 1 && r.state == .Running && r.identity.pid == job.pid, fmt.tprint(r))
	reported_gen, reported := k.reported["k1"]
	testing.expect(t, reported && reported_gen == 0, "the crashed generation's exit is the one reported")

	// 2. A brand-new start, its intent not recorded yet: never forgotten by a pass that raced it.
	fresh := Interleave{env = &env, adapter = &a, key = "k2", generation = 0}
	d.on_list, d.on_list_data = interleave_hook, &fresh
	_, ok = hosted_reconcile_pass(&env, &a, gone)
	testing.expect(t, ok)
	thread.join(fresh.th)
	thread.destroy(fresh.th)
	testing.expect_value(t, fresh.code, "")
	r, recorded = hosted_ledger_get(dir, "toy", "k2")
	testing.expect(t, recorded && r.state == .Running && r.identity.pid == fresh.pid, fmt.tprint(r))
	_, live = hosted_fake_daemon_pid(&d, "k2")
	testing.expect(t, live)
	_, reported = k.reported["k2"]
	testing.expect(t, !reported)
}

@(test)
test_hosted_gate :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hosted_gate_reset()
	defer hosted_gate_reset()
	testing.expect_value(t, hosted_gate(kick = nil), "bridge_reconciling")
	// A daemon that cannot be reached: still retriable until the timeout, then pty_host_unreachable.
	hosted_gate_record(false, true)
	testing.expect_value(t, hosted_gate(kick = nil, timeout = time.Hour), "bridge_reconciling")
	testing.expect_value(t, hosted_gate(kick = nil, timeout = 0), "pty_host_unreachable")
	// A completed pass opens it for good.
	hosted_gate_record(true, false)
	testing.expect_value(t, hosted_gate(kick = nil, timeout = 0), "")
	hosted_gate_record(false, true)
	testing.expect_value(t, hosted_gate(kick = nil, timeout = 0), "")
	// The kick asks for a pass.
	hosted_gate_reset()
	@(static) kicked: int
	sync.atomic_store(&kicked, 0)
	testing.expect_value(t, hosted_gate(kick = proc() { sync.atomic_add(&kicked, 1) }), "bridge_reconciling")
	for _ in 0 ..< 200 {
		if sync.atomic_load(&kicked) > 0 do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, sync.atomic_load(&kicked), 1)
}

@(test)
test_hosted_health :: proc(t: ^testing.T) {
	tr: Hosted_Health_Tracker
	t0 := time.tick_now()
	at :: proc(t0: time.Tick, d: time.Duration) -> time.Tick { return time.tick_add(t0, d) }
	grace := 10 * time.Second
	testing.expect(t, hosted_health_due(&tr, t0))
	testing.expect_value(t, hosted_health_step(&tr, .Alive, t0, grace), Hosted_Health_Verdict.Healthy)
	// One timeout is not death: Recheck, with a backoff that doubles up to its cap.
	testing.expect_value(t, hosted_health_step(&tr, .Unknown, at(t0, 1 * time.Second), grace), Hosted_Health_Verdict.Recheck)
	testing.expect(t, !hosted_health_due(&tr, at(t0, 1500 * time.Millisecond)))
	testing.expect(t, hosted_health_due(&tr, at(t0, 2 * time.Second)))
	testing.expect_value(t, hosted_health_step(&tr, .Unknown, at(t0, 2 * time.Second), grace), Hosted_Health_Verdict.Recheck)
	testing.expect_value(t, tr.backoff, 2 * time.Second)
	// Still Unknown after the grace period: a forced restart.
	testing.expect_value(t, hosted_health_step(&tr, .Unknown, at(t0, 11 * time.Second), grace), Hosted_Health_Verdict.Force_Restart)
	// Alive again resets it; Dead is Dead at once.
	testing.expect_value(t, hosted_health_step(&tr, .Alive, at(t0, 12 * time.Second), grace), Hosted_Health_Verdict.Healthy)
	testing.expect_value(t, hosted_health_step(&tr, .Unknown, at(t0, 13 * time.Second), grace), Hosted_Health_Verdict.Recheck)
	testing.expect_value(t, hosted_health_step(&tr, .Dead, at(t0, 14 * time.Second), grace), Hosted_Health_Verdict.Dead)
	// No grace: never forced.
	none: Hosted_Health_Tracker
	_ = hosted_health_step(&none, .Unknown, t0, 0)
	testing.expect_value(t, hosted_health_step(&none, .Unknown, at(t0, time.Hour), 0), Hosted_Health_Verdict.Recheck)
	for _ in 0 ..< 10 do _ = hosted_health_step(&none, .Unknown, at(t0, time.Hour), 0)
	testing.expect_value(t, none.backoff, HOSTED_HEALTH_BACKOFF_MAX)

	// Through an adapter: a probe that is not due is not run.
	@(static) probes: int
	probes = 0
	a := Hosted_Adapter{kind = "toy", unknown_grace = time.Hour, health = proc(_: ^Hosted_Adapter, _: string) -> Hosted_Health {
		probes += 1
		return .Unknown
	}}
	defer hosted_health_forget("toy", "h1")
	testing.expect_value(t, hosted_health_check(&a, "h1", t0), Hosted_Health_Verdict.Recheck)
	testing.expect_value(t, hosted_health_check(&a, "h1", at(t0, 100 * time.Millisecond)), Hosted_Health_Verdict.Recheck)
	testing.expect_value(t, probes, 1)
	testing.expect_value(t, hosted_health_check(&a, "h1", at(t0, 2 * time.Second)), Hosted_Health_Verdict.Recheck)
	testing.expect_value(t, probes, 2)
}

// A refused connection is Dead and a missing health check Alive; only a timeout is Unknown.
@(test)
test_app_health_probe_three_states :: proc(t: ^testing.T) {
	testing.expect_value(t, app_health_probe("", 0), Hosted_Health.Alive)
	testing.expect_value(t, app_health_probe("tcp", 0), Hosted_Health.Dead)
	// Nothing listens on port 1: refused, not timed out.
	testing.expect_value(t, app_health_probe("tcp", 1), Hosted_Health.Dead)
	testing.expect_value(t, app_health_probe("http:/ok", 1), Hosted_Health.Dead)
}
