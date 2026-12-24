package remote_bridge

// C5.4 (plan docs/plans/c5-idle-limits-increments.md §3.7; §4 row 5.4): the kill
// switch, operator-wide (the hub_remote_bridge_switch row, the env force) and per
// account (the owner's paused hold). Real SQLite, the fixture clock, a fake Worker
// through the send seam whose per-owner container state the test sets.

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import httpc "odin_test:lib/httpc"

@(private = "file")
PT_T0 :: 1797926400 // 2026-12-22T08:00:00Z

@(private = "file")
Pt_Env :: struct {
	f:       ^Fixture,
	w:       Worker_Client,
	states:  map[string]string, // owner -> Worker state (default stopped)
	stops:   map[string]int,
	kicks:   int,
	changed: int,
}

@(private = "file")
pt_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	e := (^Pt_Env)(ctx)
	owner := req.path[2]
	switch req.path[len(req.path) - 1] {
	case "status":
		st := e.states[owner]
		if st == "" do st = "stopped"
		return 200, fmt.tprintf(`{{"state":"%s","start_id":"s1","boot_verifier":"%s","enrolled":true,"state_lost":false,"last_restore":"none","generation":1}}`, st, "" if st == "stopped" else "v"), true, .None
	case "stop":
		e.stops[owner] += 1
	}
	return 200, `{"state":"stopped"}`, true, .None
}

@(private = "file")
pt_env :: proc(t: ^testing.T) -> ^Pt_Env {
	e := new(Pt_Env)
	e.f = fixture(t)
	e.states = make(map[string]string)
	e.stops = make(map[string]int)
	e.w = new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	e.w.send, e.w.send_ctx, e.w.sleep = pt_send, e, proc(ctx: rawptr, ms: int) {}
	with_start_spawn(&e.f.svc, proc(ctx: rawptr, job: ^Start_Job) {(^Pt_Env)(ctx).kicks += 1}, e)
	with_on_changed(&e.f.svc, proc(ctx: rawptr) {(^Pt_Env)(ctx).changed += 1}, e)
	pt_at(e, 0)
	return e
}

@(private = "file")
pt_env_destroy :: proc(e: ^Pt_Env) {
	monitor_state_destroy(&e.f.svc)
	status_state_destroy(&e.f.svc)
	activity_state_destroy(&e.f.svc)
	start_state_destroy(&e.f.svc)
	worker_client_destroy(&e.w)
	delete(e.states)
	delete(e.stops)
	sqlite.close(&e.f.conn)
	free(e)
}

@(private = "file")
pt_at :: proc(e: ^Pt_Env, secs: i64) {
	e.f.now = platform.format_rfc3339_utc(time.unix(PT_T0 + secs, 0))
}

@(private = "file")
pt_owner :: proc(t: ^testing.T, e: ^Pt_Env, owner: domain.User_ID, steps: ..domain.Remote_Bridge_State) {
	bridge_id := strings.concatenate({"brg_", string(owner)})
	q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('%s', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", bridge_id, string(owner))
	testing.expect(t, sqlite.exec(&e.f.conn, q), "insert bridge")
	testing.expect_value(t, on_enrolled(&e.f.svc, owner, bridge_id).code, domain.Error_Code.None)
	for to in steps do pt_move(t, e, owner, to)
}

@(private = "file")
pt_move :: proc(t: ^testing.T, e: ^Pt_Env, owner: domain.User_ID, to: domain.Remote_Bridge_State) {
	_, err := transition(&e.f.svc, {owner = owner, to = to, reason = "test", actor_kind = .System})
	testing.expectf(t, err.code == .None, "move %v: %v", to, err.message)
}

@(private = "file")
pt_rec :: proc(e: ^Pt_Env, owner: domain.User_ID) -> domain.Remote_Bridge {
	r, _, _ := iface.remote_bridge_get(&e.f.repo, owner)
	return r
}

@(private = "file")
pt_sweep :: proc(e: ^Pt_Env, secs: i64) {
	pt_at(e, secs)
	_, _ = monitor_all(&e.f.svc, &e.w)
}

// Pause_Kind runs each named test for both kinds of kill switch.
@(private = "file")
Pause_Kind :: enum {Hub, Owner}

@(private = "file")
pt_pause :: proc(t: ^testing.T, e: ^Pt_Env, kind: Pause_Kind, owner: domain.User_ID) {
	switch kind {
	case .Hub:
		testing.expect_value(t, set_hub_paused(&e.f.svc, true, "operator").code, domain.Error_Code.None)
	case .Owner:
		_, err := pause_owner(&e.f.svc, owner, &e.w, "operator")
		testing.expect_value(t, err.code, domain.Error_Code.None)
	}
}

@(private = "file")
pt_resume :: proc(t: ^testing.T, e: ^Pt_Env, kind: Pause_Kind, owner: domain.User_ID) {
	switch kind {
	case .Hub:
		testing.expect_value(t, set_hub_paused(&e.f.svc, false, "operator").code, domain.Error_Code.None)
	case .Owner:
		_, err := resume_owner(&e.f.svc, owner, "operator")
		testing.expect_value(t, err.code, domain.Error_Code.None)
	}
}

@(test)
test_paused_refuses_every_start_for_every_owner :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for kind in Pause_Kind {
		e := pt_env(t)
		defer pt_env_destroy(e)
		A :: domain.User_ID("usr_p_a")
		B :: domain.User_ID("usr_p_b")
		pt_owner(t, e, A)
		pt_owner(t, e, B)
		pt_pause(t, e, kind, A)
		for retry in Start_Retry {
			st, err := ensure_started(&e.f.svc, A, &e.w, retry)
			testing.expectf(t, err.code == .None && st.kind == .Refused && st.failure == ADMISSION_PAUSED, "%v %v: %v", kind, retry, st)
		}
		adm, _ := admission(&e.f.svc, B)
		testing.expectf(t, adm.ok == (kind == .Owner), "%v: the other owner is refused only by the hub switch", kind)
		if kind == .Hub do testing.expect_value(t, adm.reason, ADMISSION_PAUSED)
		testing.expect_value(t, e.kicks, 0)
	}
}

@(test)
test_paused_a_hello_from_a_container_the_hub_did_not_start_is_drained :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for kind in Pause_Kind {
		e := pt_env(t)
		defer pt_env_destroy(e)
		O :: domain.User_ID("usr_p_hello")
		pt_owner(t, e, O)
		pt_pause(t, e, kind, O)
		// The Worker restarted the container on its own (an enrol or a rollout):
		// the bridge says hello, sleeping -> connected, with no hub start.
		e.states[string(O)] = "running"
		pt_at(e, 30)
		pt_move(t, e, O, .Connected)
		pt_sweep(e, 35)
		rec := pt_rec(e, O)
		testing.expectf(t, rec.state == .Draining && rec.stop_requested_at != "", "%v: drained, got %v", kind, rec.state)
		testing.expectf(t, e.stops[string(O)] == 1, "%v: one stop", kind)
		testing.expect_value(t, rec.hold_reason, "paused" if kind == .Owner else "") // the hub switch stores no per-owner hold
	}
}

@(test)
test_paused_a_sleeping_record_with_a_running_container_is_stopped :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for kind in Pause_Kind {
		e := pt_env(t)
		defer pt_env_destroy(e)
		O :: domain.User_ID("usr_p_sleep")
		pt_owner(t, e, O, .Starting, .Connected) // a run opens
		e.states[string(O)] = "running"
		pt_sweep(e, 0)
		pt_at(e, 10)
		pt_move(t, e, O, .Sleeping) // the connection dropped; the container runs on
		pt_pause(t, e, kind, O)
		pt_sweep(e, 20)
		testing.expectf(t, e.stops[string(O)] >= 1, "%v: stopped", kind)
		rec := pt_rec(e, O)
		testing.expectf(t, rec.state == .Sleeping && rec.stop_requested_at != "", "%v: no transition, the stop is marked", kind)
		e.states[string(O)] = "stopped"
		pt_sweep(e, 30)
		_, open, _ := iface.remote_bridge_open_run(&e.f.repo, O)
		testing.expectf(t, !open, "%v: the run closes at the stopped read", kind)
	}
}

@(test)
test_pause_during_starting_stops_the_container_when_it_connects :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for kind in Pause_Kind {
		e := pt_env(t)
		defer pt_env_destroy(e)
		O :: domain.User_ID("usr_p_starting")
		pt_owner(t, e, O, .Starting)
		e.states[string(O)] = "starting"
		pt_pause(t, e, kind, O)
		pt_sweep(e, 5)
		testing.expectf(t, pt_rec(e, O).state == .Starting && e.stops[string(O)] == 0, "%v: nothing to drain while starting", kind)
		e.states[string(O)] = "running"
		pt_at(e, 40)
		pt_move(t, e, O, .Connected)
		pt_sweep(e, 50) // the prompt pace: within 10 s of the hello
		testing.expectf(t, pt_rec(e, O).state == .Draining && e.stops[string(O)] == 1, "%v: drained on connect", kind)
	}
}

@(test)
test_env_forced_pause_cannot_be_resumed_by_the_cli :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := pt_env(t)
	defer pt_env_destroy(e)
	O :: domain.User_ID("usr_p_env")
	pt_owner(t, e, O)
	with_env_paused(&e.f.svc, true)
	adm, _ := admission(&e.f.svc, O)
	testing.expect(t, !adm.ok && adm.reason == ADMISSION_PAUSED, "forced paused with the row unpaused")
	err := set_hub_paused(&e.f.svc, false, "operator")
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	adm, _ = admission(&e.f.svc, O)
	testing.expect(t, !adm.ok, "still paused")
	// A pause write is allowed (and outlives the env force).
	testing.expect_value(t, set_hub_paused(&e.f.svc, true, "operator").code, domain.Error_Code.None)
	with_env_paused(&e.f.svc, false)
	adm, _ = admission(&e.f.svc, O)
	testing.expect(t, !adm.ok, "the stored pause remains")
	testing.expect_value(t, set_hub_paused(&e.f.svc, false, "operator").code, domain.Error_Code.None)
	adm, _ = admission(&e.f.svc, O)
	testing.expect(t, adm.ok, "resumed once the force is gone")
}

// The switch and the hold are stored: a new service on the same database (a hub
// restart) is still paused.
@(test)
test_pause_survives_a_restart :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for kind in Pause_Kind {
		e := pt_env(t)
		defer pt_env_destroy(e)
		O :: domain.User_ID("usr_p_restart")
		pt_owner(t, e, O)
		pt_pause(t, e, kind, O)
		restarted := new_service(&e.f.repo, &e.f.clock)
		adm, err := admission(&restarted, O)
		testing.expectf(t, err.code == .None && !adm.ok && adm.reason == ADMISSION_PAUSED, "%v: paused after a restart", kind)
	}
}

// Resume re-runs placement: in process at once, and in the running hub (the CLI is
// another process) at its next sweep, which sees the switch row's version move.
@(test)
test_resume_re_runs_placement :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for kind in Pause_Kind {
		e := pt_env(t)
		defer pt_env_destroy(e)
		O :: domain.User_ID("usr_p_resume")
		pt_owner(t, e, O)
		pt_sweep(e, 0) // the running hub has seen the switch
		pt_pause(t, e, kind, O)
		pt_sweep(e, 10)
		before := e.changed
		// The CLI process: its own service on the same database.
		cli := new_service(&e.f.repo, &e.f.clock)
		switch kind {
		case .Hub:
			testing.expect_value(t, set_hub_paused(&cli, false, "operator").code, domain.Error_Code.None)
		case .Owner:
			cleared, err := resume_owner(&cli, O, "operator")
			testing.expect(t, err.code == .None && cleared, "cleared")
		}
		testing.expectf(t, e.changed == before, "%v: the hub has not run placement yet", kind)
		pt_sweep(e, 20)
		testing.expectf(t, e.changed == before + 1, "%v: the hub's next sweep re-runs placement", kind)
		pt_sweep(e, 30)
		testing.expectf(t, e.changed == before + 1, "%v: once", kind)
		adm, _ := admission(&e.f.svc, O)
		testing.expectf(t, adm.ok, "%v: admitted", kind)
		// In process, resume re-runs placement at once.
		pt_pause(t, e, kind, O)
		before = e.changed
		pt_resume(t, e, kind, O)
		testing.expectf(t, e.changed > before, "%v: in-process resume re-runs placement", kind)
	}
}
