package remote_bridge

// C5.2 (plan docs/plans/c5-idle-limits-increments.md §3.1-§3.4, §4 row 5.2): the Worker
// status monitor, stop_unconnected, drain, holds and idle stop. Real SQLite; a fake
// Worker through the C1.2 send seam whose answer per owner the test sets; the fixture
// clock, swept at the reaper's 10 s monitor tick.

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import httpc "odin_test:lib/httpc"

@(private = "file")
MT_T0 :: 1797926400 // 2026-12-22T08:00:00Z (T0)

@(private = "file")
Mt_Worker :: struct {
	mu:       sync.Mutex,
	states:   map[string]string, // owner -> Worker state (default stopped)
	lost:     map[string]bool,
	wiped:    map[string]bool,   // enrolled: false
	down:     bool,              // every call fails (503)
	failing:  map[string]bool,   // this owner's status reads fail (503)
	reads:    map[string]int,
	stops:    map[string]int,
	destroys: map[string]int,
	starts:   map[string]int,
}

@(private = "file")
mt_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	w := (^Mt_Worker)(ctx)
	sync.mutex_lock(&w.mu)
	defer sync.mutex_unlock(&w.mu)
	if w.down do return 503, `{"error":"unavailable"}`, true, .None
	owner := req.path[2]
	switch req.path[len(req.path) - 1] {
	case "status":
		if w.failing[owner] do return 503, `{"error":"unavailable"}`, true, .None
		w.reads[owner] += 1
		st := w.states[owner]
		if st == "" do st = "stopped"
		verifier := "" if st == "stopped" else "v"
		return 200, fmt.tprintf(`{{"state":"%s","start_id":"s1","boot_verifier":"%s","enrolled":%v,"state_lost":%v,"last_restore":"none","generation":1}}`, st, verifier, !w.wiped[owner], w.lost[owner]), true, .None
	case "stop":
		w.stops[owner] += 1
	case "destroy":
		w.destroys[owner] += 1
	case "start":
		w.starts[owner] += 1
		return 200, `{"state":"starting","start_id":"s1","boot_verifier":"v"}`, true, .None
	}
	return 200, `{"state":"stopped"}`, true, .None
}

@(private = "file")
mt_no_sleep :: proc(ctx: rawptr, ms: int) {}

@(private = "file")
Mt_Env :: struct {
	f:     ^Fixture,
	fake:  Mt_Worker,
	w:     Worker_Client,
	kicks: int,
	hook_calls: int,
}

@(private = "file")
mt_env :: proc(t: ^testing.T) -> ^Mt_Env {
	e := new(Mt_Env)
	e.f = fixture(t)
	e.fake.states = make(map[string]string)
	e.fake.lost = make(map[string]bool)
	e.fake.wiped = make(map[string]bool)
	e.fake.reads = make(map[string]int)
	e.fake.stops = make(map[string]int)
	e.fake.destroys = make(map[string]int)
	e.fake.starts = make(map[string]int)
	e.fake.failing = make(map[string]bool)
	e.w = new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	e.w.send, e.w.send_ctx, e.w.sleep = mt_send, &e.fake, mt_no_sleep
	with_start_spawn(&e.f.svc, proc(ctx: rawptr, job: ^Start_Job) {(^Mt_Env)(ctx).kicks += 1}, e)
	mt_at(e, 0)
	return e
}

@(private = "file")
mt_env_destroy :: proc(e: ^Mt_Env) {
	monitor_state_destroy(&e.f.svc)
	status_state_destroy(&e.f.svc)
	activity_state_destroy(&e.f.svc)
	start_state_destroy(&e.f.svc)
	worker_client_destroy(&e.w)
	delete(e.fake.states); delete(e.fake.lost); delete(e.fake.wiped)
	delete(e.fake.reads); delete(e.fake.stops); delete(e.fake.destroys); delete(e.fake.starts); delete(e.fake.failing)
	sqlite.close(&e.f.conn)
	free(e)
}

@(private = "file")
mt_at :: proc(e: ^Mt_Env, secs: i64) {
	e.f.now = platform.format_rfc3339_utc(time.unix(MT_T0 + secs, 0))
}

@(private = "file")
mt_ts :: proc(secs: i64) -> string {
	return platform.format_rfc3339_utc(time.unix(MT_T0 + secs, 0))
}

@(private = "file")
mt_set :: proc(e: ^Mt_Env, owner: domain.User_ID, state: string) {
	sync.mutex_lock(&e.fake.mu)
	defer sync.mutex_unlock(&e.fake.mu)
	e.fake.states[string(owner)] = state
}

// mt_owner enrols owner on a fresh bridge (sleeping) and walks it through steps.
@(private = "file")
mt_owner :: proc(t: ^testing.T, e: ^Mt_Env, owner: domain.User_ID, steps: ..domain.Remote_Bridge_State) -> string {
	bridge_id := strings.concatenate({"brg_", string(owner)})
	q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('%s', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", bridge_id, string(owner))
	testing.expect(t, sqlite.exec(&e.f.conn, q), "insert bridge")
	testing.expect_value(t, on_enrolled(&e.f.svc, owner, bridge_id).code, domain.Error_Code.None)
	for to in steps do mt_move(t, e, owner, to)
	return bridge_id
}

@(private = "file")
mt_move :: proc(t: ^testing.T, e: ^Mt_Env, owner: domain.User_ID, to: domain.Remote_Bridge_State, last_error := "") {
	_, err := transition(&e.f.svc, {owner = owner, to = to, reason = "test", actor_kind = .System, last_error = last_error})
	testing.expectf(t, err.code == .None, "move %v: %v", to, err.message)
}

@(private = "file")
mt_rec :: proc(e: ^Mt_Env, owner: domain.User_ID) -> domain.Remote_Bridge {
	r, _, _ := iface.remote_bridge_get(&e.f.repo, owner)
	return r
}

@(private = "file")
mt_sweep :: proc(e: ^Mt_Env, secs: i64) {
	mt_at(e, secs)
	_, _ = monitor_all(&e.f.svc, &e.w)
}

@(private = "file")
mt_runs :: proc(e: ^Mt_Env, owner: domain.User_ID) -> []domain.Remote_Bridge_Run {
	runs, _ := iface.remote_bridge_runs_overlapping(&e.f.repo, owner, 0, MT_T0 + 10 * 86_400)
	return runs
}

@(private = "file")
mt_open :: proc(e: ^Mt_Env, owner: domain.User_ID) -> bool {
	_, open, _ := iface.remote_bridge_open_run(&e.f.repo, owner)
	return open
}

@(private = "file")
mt_audits :: proc(e: ^Mt_Env, owner: domain.User_ID, reason: string) -> int {
	rows, _ := iface.remote_bridge_list_transitions(&e.f.repo, owner, 0)
	n := 0
	for r in rows do if r.reason == reason do n += 1
	return n
}

@(private = "file")
mt_lease :: proc(t: ^testing.T, e: ^Mt_Env, owner: domain.User_ID, bridge_id, lease_id: string, phase := "active") {
	q := fmt.tprintf("INSERT INTO task_leases (lease_id, task_id, chain_id, owner_user_id, attempt_no, holder_instance_id, kind, bridge_id, granted_at, expires_at, hard_deadline_at, delivery, phase) VALUES ('%s', 'task_%s', 'chain_m', '%s', 1, 'inst_%s', 'work', '%s', '%s', '', '', 'wake', '%s');", lease_id, lease_id, string(owner), lease_id, bridge_id, e.f.now, phase)
	testing.expect(t, sqlite.exec(&e.f.conn, q), q)
}

// ── Monitor ─────────────────────────────────────────────────────────────────

// The monitor's reads are the keepalive: a connected or starting bridge is read at
// least every 5 min (well inside the Worker's 6 h silence limit), a sleeping one with
// no run never, and the reads never start or stop anything.
@(test)
test_a_connected_bridge_is_polled_within_the_silence_limit :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	A, B, C :: domain.User_ID("usr_m_conn"), domain.User_ID("usr_m_start"), domain.User_ID("usr_m_sleep")
	mt_owner(t, e, A, .Connected)
	mt_owner(t, e, B, .Starting)
	mt_owner(t, e, C)
	mt_set(e, A, "running")
	mt_set(e, B, "starting")
	last := [2]i64{-1, -1}
	max_gap := [2]i64{}
	owners := [2]domain.User_ID{A, B}
	for secs: i64 = 0; secs <= 2 * 3600; secs += 10 {
		before := [2]int{e.fake.reads[string(A)], e.fake.reads[string(B)]}
		mt_sweep(e, secs)
		for o, i in owners {
			if e.fake.reads[string(o)] == before[i] do continue
			if last[i] >= 0 do max_gap[i] = max(max_gap[i], secs - last[i])
			last[i] = secs
		}
	}
	for o, i in owners {
		testing.expectf(t, e.fake.reads[string(o)] == 25, "%s: a read at once, then every 5 min for 2 h (got %d)", o, e.fake.reads[string(o)])
		testing.expectf(t, max_gap[i] <= 5 * 60, "%s: at most 5 min between reads (got %d s)", o, max_gap[i])
	}
	testing.expect_value(t, e.fake.reads[string(C)], 0)
	testing.expect(t, e.fake.stops[string(A)] == 0 && e.fake.stops[string(B)] == 0 && e.fake.destroys[string(A)] == 0, "reads only")
	// A disabled Worker client makes no calls at all.
	off := new_worker_client("", "")
	defer worker_client_destroy(&off)
	n, _ := monitor_all(&e.f.svc, &off)
	testing.expect_value(t, n, 0)
}

// A hub stop (drain): the monitor reads every 10 s while the stop is pending, and the
// run closes at the first stopped answer: within 10 s of the container's real stop.
@(test)
test_usage_matches_start_stop_timestamps_within_10_s_for_a_hub_stop :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_hubstop")
	mt_owner(t, e, O)
	mt_at(e, 0)
	mt_move(t, e, O, .Starting) // the hub start: the run opens now
	mt_set(e, O, "starting")
	REAL_STOP :: 3615
	for secs: i64 = 0; secs <= 4000; secs += 10 {
		mt_at(e, secs)
		if secs == 30 {mt_move(t, e, O, .Connected); mt_set(e, O, "running")}
		if secs == 3600 {
			res, err := drain(&e.f.svc, O, &e.w, .User_Stop)
			testing.expect(t, res == .Drained && err.code == .None, "drained")
			testing.expect_value(t, e.fake.stops[string(O)], 1)
			testing.expect_value(t, mt_rec(e, O).stop_requested_at, mt_ts(3600))
		}
		if secs >= REAL_STOP do mt_set(e, O, "stopped")
		if secs == 3620 do mt_move(t, e, O, .Sleeping) // the bridge's disconnect
		mt_sweep(e, secs)
	}
	runs := mt_runs(e, O)
	if !testing.expect_value(t, len(runs), 1) do return
	testing.expect(t, runs[0].started_unix == MT_T0 && runs[0].end_kind == "stopped", "started at the hub start, ended stopped")
	testing.expectf(t, runs[0].ended_unix >= MT_T0 + REAL_STOP && runs[0].ended_unix <= MT_T0 + REAL_STOP + 10, "ended within 10 s of the real stop (ended +%d)", runs[0].ended_unix - MT_T0)
	used, _ := usage_seconds(&e.f.svc, O, "2026-12")
	testing.expectf(t, used >= REAL_STOP && used <= REAL_STOP + 10, "usage %d", used)
	testing.expect_value(t, mt_rec(e, O).stop_requested_at, "") // cleared at the stopped read
}

@(test)
test_a_disconnect_does_not_close_the_run_while_the_container_runs_and_closes_it_within_10_s_of_the_stop :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_disc")
	mt_owner(t, e, O, .Connected) // the hello opens the run at 0
	mt_set(e, O, "running")
	STOP :: 700
	for secs: i64 = 0; secs <= 1200; secs += 10 {
		mt_at(e, secs)
		if secs == 600 do mt_move(t, e, O, .Sleeping) // a disconnect, the container runs on
		if secs == STOP do mt_set(e, O, "stopped")
		mt_sweep(e, secs)
		if secs == STOP - 10 do testing.expect(t, mt_open(e, O), "still open while the container runs")
	}
	runs := mt_runs(e, O)
	if !testing.expect_value(t, len(runs), 1) do return
	testing.expectf(t, runs[0].ended_unix >= MT_T0 + STOP && runs[0].ended_unix <= MT_T0 + STOP + 10, "closed within 10 s of the stop (+%d)", runs[0].ended_unix - MT_T0)
	testing.expect_value(t, e.fake.stops[string(O)], 0) // not an orphan yet (< 10 min)
}

// A failed start (starting -> sleeping with last_error) switches the monitor to prompt
// reads: its run closes within 10 s, so only its real starting seconds count.
@(test)
test_a_failed_start_closes_its_run_within_10_s :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_failstart")
	mt_owner(t, e, O)
	mt_at(e, 0)
	mt_move(t, e, O, .Starting)
	mt_set(e, O, "starting")
	for secs: i64 = 0; secs <= 900; secs += 10 {
		mt_at(e, secs)
		if secs == 60 do mt_move(t, e, O, .Sleeping, START_FAILURE_TIMEOUT)
		if secs == 65 - 5 do mt_set(e, O, "stopped") // the Worker gave up at once
		mt_sweep(e, secs)
	}
	runs := mt_runs(e, O)
	if !testing.expect_value(t, len(runs), 1) do return
	testing.expectf(t, runs[0].ended_unix <= MT_T0 + 60 + 10, "closed within 10 s of the failure (+%d)", runs[0].ended_unix - MT_T0)
}

@(test)
test_a_container_running_under_needs_reenroll_no_marker_is_stopped_its_run_closes_and_polling_ends :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_reenroll")
	bridge := mt_owner(t, e, O, .Connected)
	mt_set(e, O, "running")
	mt_sweep(e, 0)
	mt_at(e, 100)
	testing.expect_value(t, mark_needs_reenroll(&e.f.svc, bridge, "token_family_revoked").code, domain.Error_Code.None)
	mt_sweep(e, 110)
	testing.expect_value(t, e.fake.stops[string(O)], 1)
	testing.expect_value(t, mt_audits(e, O, "stop:reenroll"), 1)
	testing.expect_value(t, mt_rec(e, O).state, domain.Remote_Bridge_State.Needs_Reenroll) // no transition
	mt_sweep(e, 120) // still running: the stop is retried, not re-audited
	testing.expect(t, e.fake.stops[string(O)] == 2 && mt_audits(e, O, "stop:reenroll") == 1, "retried quietly")
	mt_set(e, O, "stopped")
	mt_sweep(e, 130)
	testing.expect(t, !mt_open(e, O), "the run closed at the stopped read")
	runs := mt_runs(e, O)
	testing.expect(t, len(runs) == 1 && runs[0].ended_unix == MT_T0 + 130, "ended at the stopped read")
	reads := e.fake.reads[string(O)]
	for secs: i64 = 140; secs <= 4000; secs += 10 do mt_sweep(e, secs)
	testing.expect_value(t, e.fake.reads[string(O)], reads) // polling ended
}

// A disabled or needs_reenroll record with an unexpired enrol marker (the C6.1 columns):
// its container is metered from the first running read and never stopped or destroyed.
@(test)
test_a_container_running_under_an_unexpired_enrol_marker_is_metered_and_not_stopped_or_destroyed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	D, R :: domain.User_ID("usr_m_mark_dis"), domain.User_ID("usr_m_mark_re")
	rd, _ := get(&e.f.svc, D) // a first Enable: disabled, no bridge
	mt_owner(t, e, R, .Needs_Reenroll)
	rr := mt_rec(e, R)
	ok1, _ := iface.remote_bridge_set_enrol_marker(&e.f.repo, D, "nonce_d", mt_ts(900), rd.state_version)
	ok2, _ := iface.remote_bridge_set_enrol_marker(&e.f.repo, R, "nonce_r", mt_ts(900), rr.state_version)
	testing.expect(t, ok1 && ok2, "markers recorded")
	mt_set(e, D, "running")
	mt_set(e, R, "running")
	for secs: i64 = 30; secs <= 600; secs += 10 do mt_sweep(e, secs)
	for o in ([]domain.User_ID{D, R}) {
		runs := mt_runs(e, o)
		testing.expectf(t, len(runs) == 1 && runs[0].started_unix == MT_T0 + 30 && runs[0].start_kind == "status_running" && runs[0].ended_at == "", "%s metered from its first running read", o)
		testing.expectf(t, e.fake.stops[string(o)] == 0 && e.fake.destroys[string(o)] == 0, "%s: never stopped or destroyed by the monitor", o)
	}
}

// disabled, marker expired: the monitor makes no Worker call; C6.1's expiry pass destroys
// the container (here a fake pass), and the run closes at the stopped read.
@(test)
test_disabled_marker_expired_no_worker_call_the_expiry_pass_destroys_and_the_run_closes_at_the_stopped_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_dis_exp")
	r, _ := get(&e.f.svc, O)
	_, _ = iface.remote_bridge_set_enrol_marker(&e.f.repo, O, "nonce", mt_ts(300), r.state_version)
	mt_set(e, O, "running")
	for secs: i64 = 0; secs <= 400; secs += 10 do mt_sweep(e, secs)
	testing.expect(t, mt_open(e, O), "metered past the expiry")
	// The fake expiry pass: CAS-clears the marker and destroys the container.
	_, _ = iface.remote_bridge_clear_enrol_marker(&e.f.repo, O, "nonce")
	_, _ = worker_destroy(&e.w, string(O))
	mt_set(e, O, "stopped")
	for secs: i64 = 410; secs <= 500; secs += 10 do mt_sweep(e, secs)
	runs := mt_runs(e, O)
	testing.expect(t, len(runs) == 1 && runs[0].ended_unix == MT_T0 + 410 && runs[0].end_kind == "stopped", "closed at the stopped read")
	testing.expect_value(t, e.fake.stops[string(O)], 0)
	testing.expect_value(t, e.fake.destroys[string(O)], 1) // the pass's, not the monitor's
}

@(test)
test_needs_reenroll_marker_expired_stop_unconnected_once_a_concurrent_destroy_is_harmless_the_run_closes_at_the_stopped_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_re_exp")
	mt_owner(t, e, O, .Needs_Reenroll)
	r := mt_rec(e, O)
	_, _ = iface.remote_bridge_set_enrol_marker(&e.f.repo, O, "nonce", mt_ts(100), r.state_version)
	mt_set(e, O, "running")
	for secs: i64 = 0; secs <= 90; secs += 10 do mt_sweep(e, secs)
	testing.expect_value(t, e.fake.stops[string(O)], 0) // exempt while the marker holds
	mt_sweep(e, 100) // expired now
	testing.expect_value(t, mt_audits(e, O, "stop:reenroll"), 1)
	_, _ = worker_destroy(&e.w, string(O)) // C6.1's expiry pass, concurrently
	mt_sweep(e, 110)
	mt_set(e, O, "stopped")
	mt_sweep(e, 120)
	testing.expect_value(t, mt_audits(e, O, "stop:reenroll"), 1)
	runs := mt_runs(e, O)
	testing.expect(t, len(runs) == 1 && runs[0].ended_unix == MT_T0 + 120, "closed at the stopped read")
	testing.expect_value(t, mt_rec(e, O).stop_requested_at, "")
}

@(test)
test_a_disabled_record_with_a_running_container_gets_no_worker_call_its_run_closes_at_the_stopped_read_or_at_the_disable_time_after_10_min :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	A, B :: domain.User_ID("usr_m_dis_a"), domain.User_ID("usr_m_dis_b")
	mt_owner(t, e, A, .Connected)
	mt_owner(t, e, B, .Connected)
	mt_set(e, A, "running")
	mt_set(e, B, "running")
	mt_sweep(e, 0)
	mt_at(e, 100)
	mt_move(t, e, A, .Disabled) // C1's worker_destroy failed: the container runs on
	mt_move(t, e, B, .Disabled)
	for secs: i64 = 110; secs <= 2000; secs += 10 {
		if secs == 200 do mt_set(e, A, "stopped")
		mt_sweep(e, secs)
	}
	ra := mt_runs(e, A)
	testing.expect(t, len(ra) == 1 && ra[0].ended_unix == MT_T0 + 200 && ra[0].end_kind == "stopped", "A: closed at the stopped read")
	rb := mt_runs(e, B)
	testing.expect(t, len(rb) == 1 && rb[0].ended_unix == MT_T0 + 100 && rb[0].end_kind == "stop_failed", "B: closed at the disable time")
	reads := e.fake.reads[string(B)]
	for secs: i64 = 2010; secs <= 4000; secs += 10 do mt_sweep(e, secs)
	testing.expect_value(t, e.fake.reads[string(B)], reads) // polling ended
	for o in ([]domain.User_ID{A, B}) do testing.expectf(t, e.fake.stops[string(o)] == 0 && e.fake.destroys[string(o)] == 0, "%s: no Worker call", o)
}

@(test)
test_state_lost_moves_the_record_to_needs_reenroll :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_lost")
	mt_owner(t, e, O, .Connected)
	mt_set(e, O, "running")
	e.fake.lost[string(O)] = true
	mt_sweep(e, 0)
	testing.expect_value(t, mt_rec(e, O).state, domain.Remote_Bridge_State.Needs_Reenroll)
	testing.expect_value(t, mt_audits(e, O, "state_lost"), 1)
}

@(test)
test_enrolled_false_for_an_active_record_moves_it_to_needs_reenroll :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_wiped")
	mt_owner(t, e, O, .Starting)
	mt_set(e, O, "starting")
	e.fake.wiped[string(O)] = true
	mt_sweep(e, 0)
	testing.expect_value(t, mt_rec(e, O).state, domain.Remote_Bridge_State.Needs_Reenroll)
	testing.expect_value(t, mt_audits(e, O, "state_wiped"), 1)
}

@(test)
test_a_sleeping_record_with_a_running_container_is_stopped_by_stop_unconnected_no_transition_audited :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_orphan")
	mt_owner(t, e, O, .Connected)
	mt_set(e, O, "running")
	mt_sweep(e, 0)
	mt_at(e, 10)
	mt_move(t, e, O, .Sleeping)
	version := mt_rec(e, O).state_version
	for secs: i64 = 20; secs <= 10 * 60; secs += 10 do mt_sweep(e, secs)
	testing.expect_value(t, e.fake.stops[string(O)], 0) // not 10 min yet
	for secs: i64 = 10 * 60 + 10; secs <= 16 * 60; secs += 10 do mt_sweep(e, secs)
	testing.expect(t, e.fake.stops[string(O)] >= 1, "stopped as an orphan")
	testing.expect_value(t, mt_audits(e, O, "stop:orphan"), 1)
	rec := mt_rec(e, O)
	testing.expect(t, rec.state == .Sleeping && rec.state_version == version && rec.stop_requested_at != "", "no transition; stop requested")
}

@(test)
test_a_starting_held_record_is_drained_when_it_connects :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_held_start")
	mt_owner(t, e, O, .Starting)
	mt_set(e, O, "starting")
	res, _ := drain(&e.f.svc, O, &e.w, .User_Stop) // Stop now while starting
	testing.expect_value(t, res, Drain_Result.Held_Only)
	testing.expect_value(t, mt_rec(e, O).hold_reason, "user_stop")
	for secs: i64 = 0; secs <= 300; secs += 10 do mt_sweep(e, secs)
	testing.expect_value(t, e.fake.stops[string(O)], 0) // nothing while starting
	mt_at(e, 310)
	mt_move(t, e, O, .Connected) // the hello
	mt_set(e, O, "running")
	for secs: i64 = 310; secs <= 700; secs += 10 do mt_sweep(e, secs)
	testing.expect_value(t, mt_rec(e, O).state, domain.Remote_Bridge_State.Draining)
	testing.expect_value(t, e.fake.stops[string(O)] >= 1, true)
	testing.expect_value(t, mt_audits(e, O, "user_stop"), 1) // the drain's transition reason
}

@(test)
test_stop_failure_for_10_min_sets_stop_failed_at_not_last_error_closes_the_run_at_stop_requested_at_raises_the_card_and_stops_polling :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_stopfail")
	mt_owner(t, e, O, .Connected)
	mt_set(e, O, "running") // and it never stops
	with_stop_failed_hook(&e.f.svc, proc(ctx: rawptr, owner: domain.User_ID) {(^Mt_Env)(ctx).hook_calls += 1}, e)
	mt_sweep(e, 0)
	mt_at(e, 10)
	mt_move(t, e, O, .Sleeping)
	for secs: i64 = 20; secs <= 3 * 3600; secs += 10 do mt_sweep(e, secs)
	rec := mt_rec(e, O)
	testing.expect(t, rec.stop_requested_at != "" && rec.stop_failed_at != "" && rec.last_error == "", "stop_failed_at set, last_error untouched")
	runs := mt_runs(e, O)
	testing.expect(t, len(runs) == 1 && runs[0].ended_at == rec.stop_requested_at && runs[0].end_kind == "stop_failed", "closed at stop_requested_at")
	testing.expect_value(t, e.hook_calls, 1)
	reads := e.fake.reads[string(O)]
	for secs: i64 = 3 * 3600 + 10; secs <= 5 * 3600; secs += 10 do mt_sweep(e, secs)
	testing.expect_value(t, e.fake.reads[string(O)], reads) // polling ended
}

@(test)
test_status_reads_failing_for_30_min_close_the_run_at_last_running_plus_5_min :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_m_unknown")
	mt_owner(t, e, O, .Connected)
	mt_set(e, O, "running")
	mt_sweep(e, 0) // last confirmed running at 0
	e.fake.down = true
	for secs: i64 = 10; secs <= 3 * 3600; secs += 10 do mt_sweep(e, secs)
	runs := mt_runs(e, O)
	testing.expect(t, len(runs) == 1 && runs[0].end_kind == "status_unknown" && runs[0].ended_unix == MT_T0 + 300, "closed at last running + 5 min")
	// The Worker answers again: a running answer opens a new run.
	e.fake.down = false
	mt_sweep(e, 3 * 3600 + 400)
	testing.expect(t, mt_open(e, O) && len(mt_runs(e, O)) == 2, "a new run")
}

// ── Idle stop, drain and holds ──────────────────────────────────────────────

@(private = "file")
mt_idle :: proc(e: ^Mt_Env, secs: i64) -> int {
	mt_at(e, secs)
	n, _ := idle_all(&e.f.svc, &e.w)
	return n
}

@(test)
test_idle_5_min_draining_then_one_worker_stop :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_i_idle")
	mt_owner(t, e, O, .Connected)
	for secs: i64 = 0; secs < 300; secs += 20 do testing.expect_value(t, mt_idle(e, secs), 0)
	testing.expect_value(t, mt_idle(e, 300), 1)
	testing.expect_value(t, mt_rec(e, O).state, domain.Remote_Bridge_State.Draining)
	testing.expect_value(t, e.fake.stops[string(O)], 1)
	testing.expect_value(t, mt_rec(e, O).hold_reason, "") // idle sets no hold
	for secs: i64 = 320; secs <= 900; secs += 20 do mt_idle(e, secs)
	testing.expect_value(t, e.fake.stops[string(O)], 1) // one stop only
	testing.expect_value(t, mt_audits(e, O, "idle"), 1)
}

@(test)
test_a_bridge_that_just_connected_gets_the_full_idle_window :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_i_fresh")
	mt_owner(t, e, O)
	_ = iface.remote_bridge_set_last_busy(&e.f.repo, O, mt_ts(-3 * 3600)) // last busy hours ago
	mt_at(e, 0)
	mt_move(t, e, O, .Connected)
	testing.expect_value(t, mt_rec(e, O).last_busy_at, mt_ts(0))
	for secs: i64 = 0; secs < 300; secs += 20 do testing.expect_value(t, mt_idle(e, secs), 0)
	testing.expect_value(t, mt_idle(e, 300), 1)
}

// An active coordinator (activity on the bridge) keeps it up; an idle one does not.
@(test)
test_an_active_coordinator_chat_activity_keeps_the_bridge_up_an_idle_one_does_not :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_i_coord")
	bridge := mt_owner(t, e, O, .Connected)
	for secs: i64 = 0; secs <= 1800; secs += 20 {
		mt_at(e, secs)
		if secs % 120 == 0 do note_activity(&e.f.svc, bridge) // a chat notice every 2 min
		testing.expect_value(t, mt_idle(e, secs), 0)
	}
	note_activity(&e.f.svc, "brg_local_unknown") // a local bridge: nothing
	// It goes quiet: drained 5 min after its last activity (1800).
	for secs: i64 = 1820; secs < 2100; secs += 20 do testing.expect_value(t, mt_idle(e, secs), 0)
	testing.expect_value(t, mt_idle(e, 2100), 1)
}

@(test)
test_an_open_terminal_an_open_agent_pane_or_a_login_in_progress_keeps_it_up :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_i_streams")
	bridge := mt_owner(t, e, O, .Connected)
	stream_open(&e.f.svc, bridge) // a terminal
	stream_open(&e.f.svc, bridge) // and an agent pane
	for secs: i64 = 0; secs <= 1800; secs += 20 do testing.expect_value(t, mt_idle(e, secs), 0)
	stream_close(&e.f.svc, bridge)
	for secs: i64 = 1820; secs <= 3600; secs += 20 do testing.expect_value(t, mt_idle(e, secs), 0) // the pane is still open
	stream_close(&e.f.svc, bridge)
	stream_close(&e.f.svc, bridge) // an extra close never goes negative
	// A login in progress (the app's busy signal; C6.3 adds it there).
	login := true
	with_busy_signals(&e.f.svc, proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> bool {return (^bool)(ctx)^}, &login)
	for secs: i64 = 3620; secs <= 5400; secs += 20 do testing.expect_value(t, mt_idle(e, secs), 0)
	login = false
	for secs: i64 = 5420; secs < 5400 + 300; secs += 20 do testing.expect_value(t, mt_idle(e, secs), 0)
	testing.expect_value(t, mt_idle(e, 5400 + 300), 1)
}

// A lease on the bridge keeps it up; a grant that commits between the idle decision and
// the CAS is seen by drain's re-check (back to connected, no stop). A grant after the
// re-check reads draining and is refused (taskv2's grant-path test).
@(test)
test_a_lease_granted_during_the_idle_decision_is_not_drained_including_a_grant_that_commits_after_the_re_check :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_i_lease")
	bridge := mt_owner(t, e, O, .Connected)
	mt_lease(t, e, O, bridge, "l_active")
	mt_lease(t, e, O, bridge, "l_waiting", "waiting")
	for secs: i64 = 0; secs <= 1800; secs += 20 do testing.expect_value(t, mt_idle(e, secs), 0)
	testing.expect(t, sqlite.exec(&e.f.conn, "DELETE FROM task_leases WHERE lease_id = 'l_active';"), "lease ends")
	// The grant races the decision: it commits after idle_all decided, before the CAS's
	// re-check (simulated by granting inside the re-check).
	Race :: struct {t: ^testing.T, e: ^Mt_Env, bridge: string}
	race := Race{t, e, bridge}
	race_ptr := &race
	@(static) g_race: ^Race
	g_race = race_ptr
	e.f.svc.busy_check = proc(svc: ^Service, rec: domain.Remote_Bridge) -> bool {
		mt_lease(g_race.t, g_race.e, rec.owner_user_id, g_race.bridge, "l_race")
		return is_busy(svc, rec)
	}
	for secs: i64 = 1820; secs <= 2400; secs += 20 do mt_idle(e, secs)
	rec := mt_rec(e, O)
	testing.expect_value(t, rec.state, domain.Remote_Bridge_State.Connected)
	testing.expect_value(t, e.fake.stops[string(O)], 0)
	testing.expect_value(t, mt_audits(e, O, "busy"), 1) // draining -> connected, once
}

@(test)
test_drain_sets_user_stop_limit_paused_holds_and_admission_refuses_while_held :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	cases := [?]struct {reason: Drain_Reason, hold: Hold_Kind, stored, refusal: string}{
		{.User_Stop, .User_Stop, "user_stop", ADMISSION_USER_STOP},
		{.Limit_Reached, .Limit, "limit", ADMISSION_LIMIT_REACHED},
		{.Paused, .Paused, "paused", ADMISSION_PAUSED},
	}
	for c, i in cases {
		owner := domain.User_ID(fmt.tprintf("usr_h_%d", i))
		mt_owner(t, e, owner, .Connected)
		res, err := drain(&e.f.svc, owner, &e.w, c.reason, .User, string(owner))
		testing.expectf(t, res == .Drained && err.code == .None, "%v drained", c.reason)
		testing.expect_value(t, mt_rec(e, owner).hold_reason, c.stored)
		testing.expect_value(t, mt_audits(e, owner, strings.concatenate({"hold:", c.stored})), 1)
		adm, _ := admission(&e.f.svc, owner)
		testing.expectf(t, !adm.ok && adm.reason == c.refusal, "%v: admission refuses (%s)", c.reason, adm.reason)
		st, _ := ensure_started(&e.f.svc, owner, &e.w, .Now)
		testing.expect(t, st.kind == .Refused && st.failure == c.refusal, "no start while held")
		cleared, _ := clear_hold(&e.f.svc, owner, c.hold)
		testing.expect(t, cleared, "cleared")
		again, _ := clear_hold(&e.f.svc, owner, c.hold)
		testing.expect(t, !again, "a second clear is a no-op")
		testing.expect_value(t, mt_audits(e, owner, strings.concatenate({"unhold:", c.stored})), 1)
		adm, _ = admission(&e.f.svc, owner)
		testing.expect(t, adm.ok, "admitted after the clear")
	}
	// Stop while sleeping: the hold only, audited, no Worker call.
	S :: domain.User_ID("usr_h_sleep")
	mt_owner(t, e, S)
	res, _ := drain(&e.f.svc, S, &e.w, .User_Stop)
	testing.expect(t, res == .Held_Only && mt_rec(e, S).hold_reason == "user_stop" && e.fake.stops[string(S)] == 0, "sleeping: hold only")
	// A hold of another kind is not cleared by clear_hold(.Limit).
	cleared, _ := clear_hold(&e.f.svc, S, .Limit)
	testing.expect(t, !cleared && mt_rec(e, S).hold_reason == "user_stop", "CAS on the hold kind")
}

@(test)
test_a_held_bridge_is_not_restarted_by_on_changed_after_draining_to_sleeping :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	H, I :: domain.User_ID("usr_r_held"), domain.User_ID("usr_r_idle")
	mt_owner(t, e, H, .Connected)
	mt_owner(t, e, I, .Connected)
	// on_changed as the app wires it: the pending-start restart calls
	// ensure_started(.Never_After_Failure) for a sleeping record with work waiting.
	@(static) g_env: ^Mt_Env
	g_env = e
	with_on_changed(&e.f.svc, proc(ctx: rawptr) {
		for o in ([]domain.User_ID{"usr_r_held", "usr_r_idle"}) {
			if r := mt_rec(g_env, o); r.state == .Sleeping do _, _ = ensure_started(&g_env.f.svc, o, &g_env.w, .Never_After_Failure)
		}
	}, nil)
	_, _ = drain(&e.f.svc, H, &e.w, .User_Stop)
	_, _ = drain(&e.f.svc, I, &e.w, .Idle)
	mt_at(e, 60)
	mt_move(t, e, H, .Sleeping) // the drain ends (non-quiet: on_changed runs)
	testing.expect_value(t, e.kicks, 0)
	testing.expect_value(t, mt_rec(e, H).state, domain.Remote_Bridge_State.Sleeping)
	mt_move(t, e, I, .Sleeping) // no hold: restarted for its waiting work
	testing.expect_value(t, e.kicks, 1)
	testing.expect_value(t, mt_rec(e, I).state, domain.Remote_Bridge_State.Starting)
}

@(test)
test_max_uptime_drains_after_12_h_even_when_busy :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_i_uptime")
	bridge := mt_owner(t, e, O, .Connected) // the run opens at 0
	mt_lease(t, e, O, bridge, "l_busy")
	for secs: i64 = 0; secs < 12 * 3600; secs += 600 do testing.expect_value(t, mt_idle(e, secs), 0)
	testing.expect_value(t, mt_idle(e, 12 * 3600), 1)
	testing.expect_value(t, mt_rec(e, O).state, domain.Remote_Bridge_State.Draining)
	testing.expect_value(t, mt_audits(e, O, "max_uptime"), 1)
	testing.expect_value(t, mt_rec(e, O).hold_reason, "")
}

// After an idle drain the record has no hold, so the next notice for a drained
// coordinator restarts the bridge. This test covers the remote bridge end only (no
// hold, ensure_started starts). The path a notice takes to it, read but not driven
// end to end here: taskv2 notice -> app task_engine_wake_coordinator ->
// http.coordinator_wake_after_task_notice -> restart_stopped_conversation_instance ->
// agent_service.ensure_running -> start_begin (decision .Pending on a sleeping remote
// bridge) -> start_pending_ticket -> pending_start_kick -> ensure_started; the reaper's
// sweep_pending_starts re-kicks a sleeping, error-free record (C4's
// test_c42a_draining_then_sleeping_the_sweep_starts_the_bridge_again_and_the_instance_launches).
// on_bridge_hello then re-sends the wake grants (taskv2).
@(test)
test_a_drained_coordinator_is_woken_by_its_next_notice_after_the_restart :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_i_wake")
	mt_owner(t, e, O, .Connected)
	testing.expect_value(t, mt_idle(e, 300), 1)
	mt_at(e, 330)
	mt_move(t, e, O, .Sleeping)
	adm, _ := admission(&e.f.svc, O)
	testing.expect(t, adm.ok, "no hold after an idle drain")
	mt_at(e, 3600) // the coordinator's next notice, an hour later
	st, err := ensure_started(&e.f.svc, O, &e.w, .Never_After_Failure)
	testing.expect(t, err.code == .None && st.kind == .Starting && e.kicks == 1, "the notice restarts the bridge")
	testing.expect_value(t, mt_rec(e, O).state, domain.Remote_Bridge_State.Starting)
}

// ── Review round 1 (C5.2) ───────────────────────────────────────────────────

// A max-uptime drain with work waiting: the container stops, the record sleeps and the
// bridge restarts before the monitor's stopped read. The restart clears the stop
// marks, so no stop failure is reported, and the run is split at the stop: the
// stopped interval is the only gap.
@(test)
test_a_restart_before_the_stopped_read_clears_the_stop_marks_and_splits_the_run_at_the_stop :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_r_restart")
	mt_owner(t, e, O, .Connected) // the run opens at 0
	mt_set(e, O, "running")
	with_stop_failed_hook(&e.f.svc, proc(ctx: rawptr, owner: domain.User_ID) {(^Mt_Env)(ctx).hook_calls += 1}, e)
	H :: i64(12 * 3600)
	mt_sweep(e, H - 10)
	testing.expect_value(t, mt_idle(e, H), 1) // max uptime
	testing.expect(t, mt_rec(e, O).stop_requested_at != "", "the drain marks the stop")
	mt_set(e, O, "stopped")
	mt_at(e, H + 4)
	mt_move(t, e, O, .Sleeping) // the bridge disconnected
	mt_set(e, O, "running")     // restarted before any read saw it stopped
	mt_at(e, H + 6)
	mt_move(t, e, O, .Starting)
	rec := mt_rec(e, O)
	testing.expect(t, rec.stop_requested_at == "" && rec.stop_failed_at == "", "the restart clears the stop marks")
	mt_at(e, H + 40)
	mt_move(t, e, O, .Connected)
	for secs := H + 50; secs <= H + 3600; secs += 10 do mt_sweep(e, secs)
	rec = mt_rec(e, O)
	testing.expect(t, rec.state == .Connected && rec.stop_requested_at == "" && rec.stop_failed_at == "", "no stop failure")
	testing.expect_value(t, e.hook_calls, 0)
	runs := mt_runs(e, O)
	testing.expect_value(t, len(runs), 2)
	if len(runs) == 2 {
		testing.expect(t, runs[0].ended_unix == MT_T0 + H + 4 && runs[0].end_kind == "stopped", "the first run ends at the disconnect")
		testing.expect(t, runs[1].started_unix == MT_T0 + H + 6 && runs[1].ended_unix == 0, "the next run opens at the restart and stays open")
	}
	used, _ := usage_seconds(&e.f.svc, O, "2026-12") // now = H + 3600
	testing.expect_value(t, used, H + 3600 - 2) // only the 2 s stopped gap
}

// A drain whose Worker stop keeps failing: after STOP_FAIL_AFTER_MS the run is closed
// at the stop request, polling ends (whatever the state) and the run is not reopened.
@(test)
test_a_drain_whose_stop_keeps_failing_ends_polling_and_does_not_reopen_its_run :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_r_drainfail")
	mt_owner(t, e, O, .Connected)
	mt_set(e, O, "running") // and it never stops
	with_stop_failed_hook(&e.f.svc, proc(ctx: rawptr, owner: domain.User_ID) {(^Mt_Env)(ctx).hook_calls += 1}, e)
	mt_sweep(e, 0)
	mt_at(e, 100)
	r, _ := drain(&e.f.svc, O, &e.w, .User_Stop)
	testing.expect_value(t, r, Drain_Result.Drained)
	for secs: i64 = 110; secs <= 3600; secs += 10 do mt_sweep(e, secs)
	rec := mt_rec(e, O)
	testing.expect(t, rec.state == .Draining && rec.stop_failed_at != "", "stop failed while draining")
	testing.expect_value(t, e.hook_calls, 1)
	reads := e.fake.reads[string(O)]
	for secs: i64 = 3610; secs <= 3 * 3600; secs += 10 do mt_sweep(e, secs)
	testing.expect_value(t, e.fake.reads[string(O)], reads) // polling ended
	runs := mt_runs(e, O)
	testing.expect(t, len(runs) == 1 && runs[0].ended_unix == MT_T0 + 100 && runs[0].end_kind == "stop_failed", "one run, closed at the stop request")
	testing.expect(t, !mt_open(e, O), "not reopened")
}

// Owners whose reads keep failing do not keep the owners after them unread.
@(test)
test_failing_owners_do_not_starve_later_owners_of_reads :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	owners := []domain.User_ID{"usr_r_f1", "usr_r_f2", "usr_r_f3", "usr_r_ok"}
	for o in owners {
		mt_owner(t, e, o, .Connected)
		mt_set(e, o, "running")
	}
	// The failing owners (listed first: connected, by owner id) are read at the prompt
	// pace (held, so drained once a read answers), so without rotation they would fill
	// every 10 s sweep's failure budget.
	for o in owners[:3] {
		_, herr := set_hold(&e.f.svc, o, .User_Stop, .User, string(o))
		testing.expect_value(t, herr.code, domain.Error_Code.None)
		e.fake.failing[string(o)] = true
	}
	for secs: i64 = 0; secs <= 60; secs += 10 do mt_sweep(e, secs)
	testing.expect(t, e.fake.reads[string("usr_r_ok")] >= 1, "the healthy owner is read")
}

// A drain whose stop note failed leaves a draining record with no stop mark; the
// monitor stops it after DRAIN_UNMARKED_AFTER_MS and writes the note.
@(test)
test_a_draining_record_with_no_stop_mark_is_stopped_by_the_monitor :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := mt_env(t)
	defer mt_env_destroy(e)
	O :: domain.User_ID("usr_r_unmarked")
	mt_owner(t, e, O, .Connected)
	mt_set(e, O, "running")
	mt_at(e, 0)
	mt_move(t, e, O, .Draining) // as if the note had failed
	mt_sweep(e, 30)
	testing.expect_value(t, e.fake.stops[string(O)], 0)
	mt_sweep(e, 70)
	testing.expect_value(t, e.fake.stops[string(O)], 1)
	testing.expect(t, mt_rec(e, O).stop_requested_at != "", "the note is written")
}
