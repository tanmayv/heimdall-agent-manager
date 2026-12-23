package remote_bridge

// C7a: start on demand. A fake Worker through the C1.2 send seam; kicks are captured
// (run later, to script interleavings) except in the one real-thread test.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import httpc "odin_test:lib/httpc"

@(private = "file")
Start_Worker_Fake :: struct {
	start_status: int,
	calls:        [Remote_Worker_Op]int, // atomic
}

@(private = "file")
start_fake_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	w := (^Start_Worker_Fake)(ctx)
	last := req.path[len(req.path) - 1]
	for name, op in WORKER_OP_NAME {
		if name == last do sync.atomic_add(&w.calls[op], 1)
	}
	switch last {
	case "start":
		return w.start_status, `{"state":"running","start_id":"s1","boot_verifier":"v1"}`, true, .None
	}
	return 200, `{"state":"stopped"}`, true, .None
}

@(private = "file")
start_no_sleep :: proc(ctx: rawptr, ms: int) {}

@(private = "file")
Captured :: struct {
	mu:   sync.Mutex,
	jobs: [dynamic]^Start_Job,
}

@(private = "file")
capture_spawn :: proc(ctx: rawptr, job: ^Start_Job) {
	c := (^Captured)(ctx)
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	append(&c.jobs, job)
}

@(private = "file")
Start_Live :: struct {
	live: bool,
}

@(private = "file")
start_live :: proc(ctx: rawptr, bridge_id: string) -> bool {
	return (^Start_Live)(ctx).live
}

@(private = "file")
Start_Env :: struct {
	f:    ^Fixture,
	fake: Start_Worker_Fake,
	w:    Worker_Client,
	cap:  Captured,
	live: Start_Live,
}

// start_env: an enrolled, sleeping remote bridge brg_r for OWNER, kicks captured.
@(private = "file")
start_env :: proc(t: ^testing.T) -> ^Start_Env {
	e := new(Start_Env)
	e.f = fixture(t)
	q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('brg_r', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", string(OWNER))
	testing.expect(t, sqlite.exec(&e.f.conn, q), "insert bridge")
	testing.expect_value(t, on_enrolled(&e.f.svc, OWNER, "brg_r").code, domain.Error_Code.None)
	e.fake.start_status = 200
	e.w = new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	e.w.send, e.w.send_ctx, e.w.sleep = start_fake_send, &e.fake, start_no_sleep
	with_live_check(&e.f.svc, start_live, &e.live)
	e.cap.jobs = make([dynamic]^Start_Job, 0, 8, runtime.heap_allocator()) // appended from other threads
	with_start_spawn(&e.f.svc, capture_spawn, &e.cap)
	return e
}

@(private = "file")
start_env_destroy :: proc(e: ^Start_Env) {
	for j in e.cap.jobs do run_start_job(j) // never leak a captured job
	delete(e.cap.jobs)
	start_state_destroy(&e.f.svc)
	worker_client_destroy(&e.w)
	sqlite.close(&e.f.conn)
	free(e)
}

@(private = "file")
take_job :: proc(e: ^Start_Env) -> ^Start_Job {
	if len(e.cap.jobs) == 0 do return nil
	j := e.cap.jobs[0]
	ordered_remove(&e.cap.jobs, 0)
	return j
}

@(private = "file")
record :: proc(e: ^Start_Env) -> domain.Remote_Bridge {
	rb, _, _ := iface.remote_bridge_get(&e.f.repo, OWNER)
	return rb
}

@(private = "file")
latest_audit :: proc(e: ^Start_Env) -> domain.Remote_Bridge_Transition {
	a := audit(e.f)
	return a[len(a) - 1]
}

@(private = "file")
ensure :: proc(t: ^testing.T, e: ^Start_Env, loc := #caller_location) -> Start_Status {
	st, err := ensure_started(&e.f.svc, OWNER, &e.w)
	testing.expect_value(t, err.code, domain.Error_Code.None, loc = loc)
	return st
}

@(test)
test_start_sleeping_starts_once_audited_and_is_not_rekicked :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	st := ensure(t, e)
	testing.expect_value(t, st.kind, Start_Status_Kind.Starting)
	rb := record(e)
	testing.expect_value(t, rb.state, domain.Remote_Bridge_State.Starting)
	a := latest_audit(e)
	testing.expect(t, a.from_state == "sleeping" && a.to_state == "starting" && a.reason == "start_on_demand" && a.actor_kind == "hub", "audited start")
	testing.expect_value(t, len(e.cap.jobs), 1)
	testing.expect(t, start_in_flight(&e.f.svc, OWNER), "in flight")
	// Starting: no second kick, no transition.
	n := len(audit(e.f))
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	testing.expect_value(t, len(e.cap.jobs), 1)
	testing.expect_value(t, len(audit(e.f)), n)
	// The Worker start succeeds: still starting until the hello; one Worker call.
	run_start_job(take_job(e))
	testing.expect_value(t, e.fake.calls[.Start], 1)
	testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Starting)
	testing.expect(t, !start_in_flight(&e.f.svc, OWNER), "slot released")
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	testing.expect_value(t, len(e.cap.jobs), 0)
}

@(private = "file")
Race :: struct {
	e:     ^Start_Env,
	go:    sync.Barrier,
	kinds: [8]Start_Status_Kind,
}

@(test)
test_start_concurrent_calls_kick_one_worker_start :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	race := Race{e = e}
	sync.barrier_init(&race.go, len(race.kinds))
	threads: [len(race.kinds)]^thread.Thread
	Arg :: struct { race: ^Race, i: int }
	args: [len(race.kinds)]Arg
	for i in 0 ..< len(threads) {
		args[i] = {&race, i}
		threads[i] = thread.create_and_start_with_poly_data(&args[i], proc(a: ^Arg) {
			sync.barrier_wait(&a.race.go)
			st, _ := ensure_started(&a.race.e.f.svc, OWNER, &a.race.e.w)
			a.race.kinds[a.i] = st.kind
		})
	}
	for th in threads {thread.join(th); thread.destroy(th)}
	testing.expect_value(t, len(e.cap.jobs), 1)
	for k in race.kinds do testing.expect_value(t, k, Start_Status_Kind.Starting)
	starts := 0
	for a in audit(e.f) do if a.to_state == "starting" do starts += 1
	testing.expect_value(t, starts, 1)
}

@(test)
test_start_worker_error_backs_off_then_kicks_again :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cases := []struct{status: int, kind: string}{{503, "unavailable"}, {401, "refused"}, {400, "rejected"}}
	for c in cases {
		e := start_env(t)
		e.fake.start_status = c.status
		testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
		run_start_job(take_job(e))
		rb := record(e)
		testing.expect_value(t, rb.state, domain.Remote_Bridge_State.Sleeping)
		testing.expect_value(t, rb.last_error, c.kind)
		a := latest_audit(e)
		testing.expect(t, a.to_state == "sleeping" && a.reason == fmt.tprintf("start_failed:%s", c.kind) && a.actor_kind == "hub", a.reason)
		// Within the backoff: start_failed, no kick, no transition.
		n := len(audit(e.f))
		e.f.now = "2026-12-22T08:00:59Z"
		st := ensure(t, e)
		testing.expect(t, st.kind == .Start_Failed && st.failure == c.kind, st.failure)
		testing.expect_value(t, len(e.cap.jobs), 0)
		testing.expect_value(t, len(audit(e.f)), n)
		// After it: kicks again and the move to starting clears last_error.
		e.f.now = "2026-12-22T08:01:01Z"
		e.fake.start_status = 200
		testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
		testing.expect_value(t, len(e.cap.jobs), 1)
		testing.expect_value(t, record(e).last_error, "")
		run_start_job(take_job(e))
		// The hello connects it with last_error clear.
		e.live.live = true
		_ = on_hello(&e.f.svc, "brg_r")
		rb = record(e)
		testing.expect(t, rb.state == .Connected && rb.last_error == "", "connected, clean")
		testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Ready)
		testing.expect(t, !strings.contains(rb.last_error, "hubkey"))
		start_env_destroy(e)
	}
}

@(test)
test_start_status_without_transition :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	svc := &e.f.svc
	check :: proc(t: ^testing.T, e: ^Start_Env, owner: domain.User_ID, w: ^Worker_Client, want: Start_Status_Kind, loc := #caller_location) {
		n := len(audit(e.f))
		before, _, _ := iface.remote_bridge_get(&e.f.repo, owner)
		st, err := ensure_started(&e.f.svc, owner, w)
		testing.expect_value(t, err.code, domain.Error_Code.None, loc = loc)
		testing.expect_value(t, st.kind, want, loc = loc)
		after, _, _ := iface.remote_bridge_get(&e.f.repo, owner)
		testing.expect_value(t, after.state_version, before.state_version, loc = loc)
		testing.expect_value(t, len(audit(e.f)), n, loc = loc)
		testing.expect_value(t, len(e.cap.jobs), 0, loc = loc)
	}
	// No record at all for this owner.
	check(t, e, "usr_nobody", &e.w, .Off)
	// Not configured: a sleeping record is left sleeping.
	off := new_worker_client("", "")
	check(t, e, OWNER, &off, .Not_Configured)
	check(t, e, OWNER, nil, .Not_Configured)
	// Connected, draining.
	_, _ = transition(svc, Transition_Request{owner = OWNER, to = .Connected, actor_kind = .Bridge, reason = "hello"})
	check(t, e, OWNER, &e.w, .Ready)
	_, _ = transition(svc, Transition_Request{owner = OWNER, to = .Draining, actor_kind = .Hub, reason = "idle"})
	check(t, e, OWNER, &e.w, .Draining)
	// Needs re-enrolment, disabled (also when the Worker is not configured).
	_ = mark_needs_reenroll(svc, "brg_r", "test")
	check(t, e, OWNER, &e.w, .Reenroll)
	check(t, e, OWNER, &off, .Reenroll)
	_, _ = transition(svc, Transition_Request{owner = OWNER, to = .Disabled, actor_kind = .User, reason = "off"})
	check(t, e, OWNER, &e.w, .Off)
	check(t, e, OWNER, &off, .Off)
	testing.expect_value(t, e.fake.calls[.Start], 0)
}

@(test)
test_start_late_failure_never_touches_a_newer_record :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	svc := &e.f.svc
	e.fake.start_status = 503
	// The hello beat the Worker's (failed) answer: connected stays connected.
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	job := take_job(e)
	e.live.live = true
	_ = on_hello(svc, "brg_r")
	run_start_job(job)
	testing.expect(t, record(e).state == .Connected && record(e).last_error == "", "connected kept")
	// A newer starting record (another move in between) is not this kick's.
	e.live.live = false
	_ = on_disconnect(svc, "brg_r")
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	job = take_job(e)
	_, _ = transition(svc, Transition_Request{owner = OWNER, to = .Sleeping, actor_kind = .System, reason = "other"})
	_, _ = transition(svc, Transition_Request{owner = OWNER, to = .Starting, actor_kind = .System, reason = "other"})
	v := record(e).state_version
	run_start_job(job)
	rb := record(e)
	testing.expect(t, rb.state == .Starting && rb.state_version == v && rb.last_error == "", "newer record untouched")
}

@(test)
test_start_that_lost_to_disable_or_reenroll_is_undone :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	{
		e := start_env(t)
		testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
		job := take_job(e)
		testing.expect_value(t, disable(&e.f.svc, OWNER, &e.w, Disable_Deps{}, "usr_remote").code, domain.Error_Code.None)
		testing.expect_value(t, e.fake.calls[.Destroy], 1)
		run_start_job(job) // the Worker started the container after disable destroyed it
		testing.expect_value(t, e.fake.calls[.Destroy], 2)
		testing.expect_value(t, e.fake.calls[.Stop], 0)
		testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Disabled)
		start_env_destroy(e)
	}
	{
		e := start_env(t)
		testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
		job := take_job(e)
		_ = mark_needs_reenroll(&e.f.svc, "brg_r", "token_family_revoked")
		run_start_job(job)
		testing.expect_value(t, e.fake.calls[.Stop], 1)
		testing.expect_value(t, e.fake.calls[.Destroy], 0)
		testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Needs_Reenroll)
		start_env_destroy(e)
	}
	{
		// Not lost: nothing is undone.
		e := start_env(t)
		_ = ensure(t, e)
		run_start_job(take_job(e))
		testing.expect(t, e.fake.calls[.Stop] == 0 && e.fake.calls[.Destroy] == 0, "no undo")
		start_env_destroy(e)
	}
}

@(test)
test_start_reconcile_deadline_only_without_a_start_in_flight :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	svc := &e.f.svc
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	job := take_job(e)
	// Past the deadline, but the kick is still running: left alone.
	e.f.now = "2026-12-22T08:04:01Z"
	_, _ = reconcile_all(svc)
	testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Starting)
	run_start_job(job) // the Worker said started, but no hello follows
	e.f.now = "2026-12-22T08:03:59Z"
	_, _ = reconcile_all(svc)
	testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Starting)
	e.f.now = "2026-12-22T08:04:01Z"
	_, _ = reconcile_all(svc)
	rb := record(e)
	testing.expect(t, rb.state == .Sleeping && rb.last_error == "start_timeout", "moved back")
	a := latest_audit(e)
	testing.expect(t, a.reason == "start_timeout" && a.actor_kind == "system", a.reason)
	// The next call is within the backoff.
	st := ensure(t, e)
	testing.expect(t, st.kind == .Start_Failed && st.failure == "start_timeout", st.failure)
}

@(test)
test_start_reconcile_after_restart_moves_stale_starting_back :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	_ = ensure(t, e) // the old process kicked and then died: its job never ran
	// A new process: a new Service over the same store, empty in-flight set.
	svc2 := new_service(&e.f.repo, &e.f.clock)
	live := Start_Live{}
	with_live_check(&svc2, start_live, &live)
	e.f.now = "2026-12-22T08:03:00Z"
	_, _ = reconcile_all(&svc2)
	testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Starting)
	// A live connection wins over the deadline (connected, not timed out).
	e.f.now = "2026-12-22T08:05:00Z"
	live.live = true
	_, _ = reconcile_all(&svc2)
	testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Connected)
	// Back to a stale starting with no connection: moved back.
	_, _ = transition(&svc2, Transition_Request{owner = OWNER, to = .Sleeping, actor_kind = .System, reason = "t"})
	_, _ = transition(&svc2, Transition_Request{owner = OWNER, to = .Starting, actor_kind = .System, reason = "t"})
	live.live = false
	e.f.now = "2026-12-22T08:09:01Z"
	_, _ = reconcile_all(&svc2)
	rb := record(e)
	testing.expect(t, rb.state == .Sleeping && rb.last_error == "start_timeout", "moved back after restart")
}

@(test)
test_start_kick_runs_on_its_own_thread :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	e.f.svc.start_spawn = nil // production: a thread per kick
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	deadline := time.tick_now()
	for start_in_flight(&e.f.svc, OWNER) && time.tick_since(deadline) < 10 * time.Second do time.sleep(5 * time.Millisecond)
	testing.expect(t, !start_in_flight(&e.f.svc, OWNER), "the kick finished")
	testing.expect_value(t, sync.atomic_load(&e.fake.calls[.Start]), 1)
	testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Starting)
}

@(test)
test_start_no_second_kick_while_one_is_in_flight :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	job := take_job(e)
	// The record is back to sleeping while the first Worker call still runs (the
	// bridge connected and dropped): no second Worker start until that call ends.
	e.live.live = true
	_ = on_hello(&e.f.svc, "brg_r")
	e.live.live = false
	_ = on_disconnect(&e.f.svc, "brg_r")
	testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Sleeping)
	n := len(audit(e.f))
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	testing.expect_value(t, len(e.cap.jobs), 0)
	testing.expect_value(t, len(audit(e.f)), n)
	run_start_job(job)
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	testing.expect_value(t, len(e.cap.jobs), 1)
}

@(test)
test_start_thread_body_leaves_nothing_on_the_callers_allocator :: proc(t: ^testing.T) {
	// The production thread body on a thread whose context allocator is a tracker: a failing
	// Worker makes the job read the record and write a transition; none of it may land
	// on the context allocator (on a real thread that is the process heap, never freed).
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	e.fake.start_status = 503
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	job := take_job(e)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	// A real thread (its own temp allocator) whose context allocator is the tracker.
	ctx := context
	ctx.allocator = mem.tracking_allocator(&track)
	th := thread.create_and_start_with_poly_data(job, start_thread_body, init_context = ctx)
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect(t, track.total_allocation_count == 0, "no allocation reached the caller's allocator")
	rb := record(e)
	testing.expect(t, rb.state == .Sleeping && rb.last_error == "unavailable", "the failure was still recorded")
}

@(test)
test_start_hello_alone_clears_last_error :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for kind in ([]string{"failed", "timeout"}) {
		e := start_env(t)
		if kind == "failed" {
			e.fake.start_status = 503
			_ = ensure(t, e)
			run_start_job(take_job(e))
			testing.expect_value(t, record(e).last_error, "unavailable")
		} else {
			_ = ensure(t, e)
			run_start_job(take_job(e))
			e.f.now = "2026-12-22T08:04:01Z"
			_, _ = reconcile_all(&e.f.svc)
			testing.expect_value(t, record(e).last_error, "start_timeout")
		}
		// The bridge connects on its own (no new start): the hello alone clears it.
		testing.expect_value(t, record(e).state, domain.Remote_Bridge_State.Sleeping)
		e.live.live = true
		_ = on_hello(&e.f.svc, "brg_r")
		rb := record(e)
		testing.expect(t, rb.state == .Connected && rb.last_error == "", kind)
		start_env_destroy(e)
	}
}

// ---- C4.1: retry modes and admission (shared rules §3) -----------------------------

@(private = "file")
fail_once :: proc(t: ^testing.T, e: ^Start_Env) {
	e.fake.start_status = 503
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Starting)
	run_start_job(take_job(e))
	testing.expect_value(t, record(e).last_error, "unavailable")
	e.fake.start_status = 200
}

@(test)
test_start_never_after_failure_does_not_kick_after_the_backoff_and_now_kicks_at_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	fail_once(t, e)
	// Long past the backoff: Never_After_Failure still answers Start_Failed, no kick.
	e.f.now = "2026-12-22T09:00:00Z"
	n := len(audit(e.f))
	st, err := ensure_started(&e.f.svc, OWNER, &e.w, .Never_After_Failure)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, st.kind == .Start_Failed && st.failure == "unavailable", st.failure)
	testing.expect_value(t, len(e.cap.jobs), 0)
	testing.expect_value(t, len(audit(e.f)), n)
	// Now, within the backoff window of a fresh failure: kicks at once.
	e.f.now = "2026-12-22T08:00:30Z"
	st, err = ensure_started(&e.f.svc, OWNER, &e.w, .Now)
	testing.expect_value(t, st.kind, Start_Status_Kind.Starting)
	testing.expect_value(t, len(e.cap.jobs), 1)
	testing.expect_value(t, record(e).last_error, "")
	run_start_job(take_job(e))
}

@(test)
test_start_now_kicks_within_the_backoff_after_a_fresh_failure :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	fail_once(t, e)
	// The default refuses inside the window; Now does not.
	testing.expect_value(t, ensure(t, e).kind, Start_Status_Kind.Start_Failed)
	calls := e.fake.calls[.Start] // the failed start's attempts (the client retries a 503)
	st, _ := ensure_started(&e.f.svc, OWNER, &e.w, .Now)
	testing.expect_value(t, st.kind, Start_Status_Kind.Starting)
	testing.expect_value(t, len(e.cap.jobs), 1)
	run_start_job(take_job(e))
	testing.expect_value(t, e.fake.calls[.Start], calls + 1)
}

@(private = "file")
refuse_limit :: proc(ctx: rawptr, owner: domain.User_ID) -> Admission {return {ok = false, reason = ADMISSION_LIMIT_REACHED}}

@(test)
test_start_admission_refusal_answers_refused_with_no_side_effect :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	with_admission_check(&e.f.svc, refuse_limit, nil)
	for retry in Start_Retry {
		n := len(audit(e.f))
		before := record(e)
		st, err := ensure_started(&e.f.svc, OWNER, &e.w, retry)
		testing.expect_value(t, err.code, domain.Error_Code.None)
		testing.expect(t, st.kind == .Refused && st.failure == ADMISSION_LIMIT_REACHED, st.failure)
		testing.expect_value(t, record(e).state_version, before.state_version)
		testing.expect_value(t, len(audit(e.f)), n)
		testing.expect_value(t, len(e.cap.jobs), 0)
	}
	testing.expect_value(t, e.fake.calls[.Start], 0)
}

@(test)
test_clear_hold_is_a_no_op_until_c5_2 :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	before := record(e)
	n := len(audit(e.f))
	for kind in Hold_Kind {
		cleared, err := clear_hold(&e.f.svc, OWNER, kind)
		testing.expect(t, !cleared && err.code == .None, "nothing to clear")
	}
	testing.expect_value(t, record(e).state_version, before.state_version)
	testing.expect_value(t, len(audit(e.f)), n)
	a, _ := admission(&e.f.svc, OWNER)
	testing.expect(t, a.ok, "C4.1 admits everything")
}

// C4.2a: start_preview answers what ensure_started would (by retry mode) and never
// moves the record or kicks a start; start_begin decides a refusal with it.
@(private = "file")
preview_refuse :: proc(ctx: rawptr, owner: domain.User_ID) -> Admission {return {ok = false, reason = ADMISSION_USER_STOP}}

@(test)
test_start_preview_answers_like_ensure_started_with_no_side_effect :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	preview :: proc(t: ^testing.T, e: ^Start_Env, retry: Start_Retry, loc := #caller_location) -> Start_Status {
		before := record(e)
		st, err := start_preview(&e.f.svc, OWNER, &e.w, retry)
		testing.expect_value(t, err.code, domain.Error_Code.None, loc = loc)
		after := record(e)
		testing.expect(t, after.state == before.state && after.state_version == before.state_version, "the record is untouched", loc = loc)
		testing.expect_value(t, len(e.cap.jobs), 0, loc = loc)
		return st
	}
	for retry in Start_Retry do testing.expect_value(t, preview(t, e, retry).kind, Start_Status_Kind.Starting)
	// A failed start: sleeping with last_error.
	_, terr := transition(&e.f.svc, Transition_Request{owner = OWNER, to = .Starting, reason = "t", actor_kind = .Hub})
	testing.expect_value(t, terr.code, domain.Error_Code.None)
	_, terr = transition(&e.f.svc, Transition_Request{owner = OWNER, to = .Sleeping, reason = "t", actor_kind = .Hub, last_error = START_FAILURE_UNAVAILABLE})
	testing.expect_value(t, terr.code, domain.Error_Code.None)
	testing.expect_value(t, preview(t, e, .Never_After_Failure).kind, Start_Status_Kind.Start_Failed)
	testing.expect_value(t, preview(t, e, .After_Backoff).kind, Start_Status_Kind.Start_Failed)
	testing.expect_value(t, preview(t, e, .Now).kind, Start_Status_Kind.Starting)
	// Admission first; no Worker: not configured.
	with_admission_check(&e.f.svc, preview_refuse, nil)
	st := preview(t, e, .Now)
	testing.expect(t, st.kind == .Refused && st.failure == ADMISSION_USER_STOP, st.failure)
	with_admission_check(&e.f.svc, nil, nil)
	testing.expect_value(t, preview(t, e, .Now).kind, Start_Status_Kind.Starting)
	st2, _ := start_preview(&e.f.svc, OWNER, nil, .Now)
	testing.expect_value(t, st2.kind, Start_Status_Kind.Not_Configured)
	testing.expect_value(t, e.fake.calls[.Start], 0)
}

// The clear_hold seam (tests stand in for C5.2's holds with it); nil stays a no-op.
@(private = "file")
Hold_Probe :: struct {calls: int}

@(private = "file")
hold_probe_clear :: proc(ctx: rawptr, owner: domain.User_ID, kind: Hold_Kind) -> bool {
	(^Hold_Probe)(ctx).calls += 1
	return kind == .User_Stop
}

@(test)
test_clear_hold_seam_replaces_the_no_op :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	probe: Hold_Probe
	with_hold_clear(&e.f.svc, hold_probe_clear, &probe)
	cleared, _ := clear_hold(&e.f.svc, OWNER, .User_Stop)
	other, _ := clear_hold(&e.f.svc, OWNER, .Limit)
	testing.expect(t, cleared && !other && probe.calls == 2, "the seam answers")
	with_hold_clear(&e.f.svc, nil, nil)
	none, _ := clear_hold(&e.f.svc, OWNER, .User_Stop)
	testing.expect(t, !none && probe.calls == 2, "nil: the C4.1 no-op")
}

// Hobbyist gate: a free owner's sleeping bridge is never started by any path (every
// retry mode, the preview); the record and its state are untouched. Re-subscribing
// admits again with nothing to clear.
@(test)
test_start_plan_gate_refuses_free_and_admits_again_after_upgrade :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := start_env(t)
	defer start_env_destroy(e)
	plan := Plan_Fake{label = "Free"}
	with_plan_fake(&e.f.svc, &plan)
	before := record(e)
	n := len(audit(e.f))
	for retry in Start_Retry {
		st, err := ensure_started(&e.f.svc, OWNER, &e.w, retry)
		testing.expect_value(t, err.code, domain.Error_Code.None)
		testing.expect(t, st.kind == .Refused && st.failure == ADMISSION_PLAN_REQUIRED, st.failure)
		pv, perr := start_preview(&e.f.svc, OWNER, &e.w, retry)
		testing.expect(t, perr.code == .None && pv.kind == .Refused && pv.failure == ADMISSION_PLAN_REQUIRED, pv.failure)
	}
	// Downgrade keeps the record: same state, version and bridge; nothing audited or kicked.
	after := record(e)
	testing.expect_value(t, after.state, before.state)
	testing.expect_value(t, after.state_version, before.state_version)
	testing.expect_value(t, after.bridge_id, before.bridge_id)
	testing.expect_value(t, len(audit(e.f)), n)
	testing.expect_value(t, len(e.cap.jobs), 0)
	testing.expect_value(t, e.fake.calls[.Start], 0)
	// Upgrade: the same sleeping record starts, with no hold to clear.
	plan.cloud_bridge = true
	st, err := ensure_started(&e.f.svc, OWNER, &e.w)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, st.kind, Start_Status_Kind.Starting)
	run_start_job(take_job(e))
	testing.expect_value(t, e.fake.calls[.Start], 1)
}
