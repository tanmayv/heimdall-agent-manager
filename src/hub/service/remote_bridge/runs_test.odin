package remote_bridge

// C5.1 (plan docs/plans/c5-idle-limits-increments.md §3.1, §4 row 5.1): the run rules in
// runs.odin, driven by a fixture that feeds them transitions, status answers and stop
// events directly (no monitor yet), and settings_put's validation.

import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

@(private = "file")
T0_UNIX :: 1797926400 // 2026-12-22T08:00:00Z (T0)

@(private = "file")
at :: proc(f: ^Fixture, offset_s: i64) {
	f.now = platform.format_rfc3339_utc(time.unix(T0_UNIX + offset_s, 0))
}

@(private = "file")
month_usage :: proc(t: ^testing.T, f: ^Fixture, month: string, owner := OWNER) -> i64 {
	secs, err := usage_seconds(&f.svc, owner, month)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	return secs
}

@(private = "file")
open_run_of :: proc(f: ^Fixture, owner := OWNER) -> (domain.Remote_Bridge_Run, bool) {
	r, found, _ := iface.remote_bridge_open_run(&f.repo, owner)
	return r, found
}

@(test)
test_run_t0_unix_matches_t0 :: proc(t: ^testing.T) {
	ms, ok := platform.rfc3339_to_unix_ms(T0)
	testing.expect(t, ok && ms / 1000 == T0_UNIX, "T0_UNIX is T0")
}

@(test)
test_a_run_opens_on_starting_and_closes_at_the_first_stopped_answer :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	at(f, 0)
	opened, err := run_on_transition(&f.svc, OWNER, .Sleeping, .Starting)
	testing.expect(t, err.code == .None && opened, "a move into starting opens a run")
	run, found := open_run_of(f)
	testing.expect(t, found && run.start_kind == "starting" && run.started_at == T0, "open since the move")
	// The container keeps running: answers and the hello open nothing new.
	at(f, 30)
	eff, _ := run_on_status(&f.svc, OWNER, "starting")
	testing.expect_value(t, eff, Run_Status_Effect.None)
	at(f, 60)
	again, _ := run_on_transition(&f.svc, OWNER, .Starting, .Connected)
	testing.expect(t, !again, "the hello after a hub start opens no second run")
	at(f, 600)
	eff, _ = run_on_status(&f.svc, OWNER, "running")
	testing.expect_value(t, eff, Run_Status_Effect.None)
	testing.expect_value(t, month_usage(t, f, "2026-12"), i64(600)) // open: counts to now
	// The first stopped answer closes it at that read.
	at(f, 1200)
	eff, _ = run_on_status(&f.svc, OWNER, "stopped")
	testing.expect_value(t, eff, Run_Status_Effect.Closed)
	at(f, 5000)
	eff, _ = run_on_status(&f.svc, OWNER, "stopped")
	testing.expect_value(t, eff, Run_Status_Effect.None)
	_, still_open := open_run_of(f)
	testing.expect(t, !still_open, "closed")
	testing.expect_value(t, month_usage(t, f, "2026-12"), i64(1200))
	runs, _ := iface.remote_bridge_runs_overlapping(&f.repo, OWNER, 0, T0_UNIX + 10_000)
	testing.expect(t, len(runs) == 1 && runs[0].end_kind == "stopped" && runs[0].ended_unix == T0_UNIX + 1200, "one run, ended at the stopped read")
}

// An Enable ceremony's container is started by the Worker, not the hub: it is metered
// from the first status answer that says it runs, and the later enrolment and hello
// open no second run.
@(test)
test_an_enrol_started_container_is_metered_from_its_first_running_answer :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	at(f, 0)
	rec, _ := get(&f.svc, OWNER)
	testing.expect_value(t, rec.state, domain.Remote_Bridge_State.Disabled)
	at(f, 90)
	eff, _ := run_on_status(&f.svc, OWNER, "starting")
	testing.expect_value(t, eff, Run_Status_Effect.Opened)
	run, _ := open_run_of(f)
	testing.expect_value(t, run.start_kind, "status_running")
	at(f, 200)
	opened, _ := run_on_transition(&f.svc, OWNER, .Disabled, .Sleeping) // enrolled
	testing.expect(t, !opened, "enrolment opens nothing")
	at(f, 210)
	opened, _ = run_on_transition(&f.svc, OWNER, .Sleeping, .Connected) // its hello
	testing.expect(t, !opened, "one run already open")
	at(f, 990)
	eff, _ = run_on_status(&f.svc, OWNER, "stopped")
	testing.expect_value(t, eff, Run_Status_Effect.Closed)
	testing.expect_value(t, month_usage(t, f, "2026-12"), i64(900))
}

// A rollout restart (or any container start the hub did not ask for) shows up as a
// hello from sleeping: that move opens the run.
@(test)
test_a_reconnect_without_a_hub_start_is_metered :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	for from in ([]domain.Remote_Bridge_State{.Sleeping, .Disabled, .Needs_Reenroll}) {
		f2 := fixture(t)
		at(f2, 0)
		opened, err := run_on_transition(&f2.svc, OWNER, from, .Connected)
		testing.expectf(t, err.code == .None && opened, "%v -> connected opens a run", from)
		run, _ := open_run_of(f2)
		testing.expect_value(t, run.start_kind, "reconnect")
		at(f2, 300)
		_, _ = run_on_status(&f2.svc, OWNER, "stopped")
		testing.expect_value(t, month_usage(t, f2, "2026-12"), i64(300))
		sqlite.close(&f2.conn)
	}
	// draining -> connected (an idle decision reverted) is the same container: no run.
	at(f, 0)
	opened, _ := run_on_transition(&f.svc, OWNER, .Draining, .Connected)
	testing.expect(t, !opened, "draining -> connected opens no run")
	_, found := open_run_of(f)
	testing.expect(t, !found, "none open")
}

// "Sleeping" means no connection, not a stopped container: a disconnect never closes
// the run, and a running answer after it keeps the same run open.
@(test)
test_a_running_answer_after_a_disconnect_keeps_the_run_open :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	at(f, 0)
	_, _ = run_on_transition(&f.svc, OWNER, .Sleeping, .Starting)
	first, _ := open_run_of(f)
	at(f, 60)
	_, _ = run_on_transition(&f.svc, OWNER, .Starting, .Connected)
	at(f, 600)
	closed, _ := run_on_transition(&f.svc, OWNER, .Connected, .Sleeping) // disconnect
	testing.expect(t, !closed, "a disconnect opens nothing")
	_, open_after := open_run_of(f)
	testing.expect(t, open_after, "and closes nothing")
	at(f, 610)
	eff, _ := run_on_status(&f.svc, OWNER, "running")
	testing.expect_value(t, eff, Run_Status_Effect.None)
	same, _ := open_run_of(f)
	testing.expect_value(t, same.run_id, first.run_id)
	at(f, 1800)
	eff, _ = run_on_status(&f.svc, OWNER, "stopped")
	testing.expect_value(t, eff, Run_Status_Effect.Closed)
	testing.expect_value(t, month_usage(t, f, "2026-12"), i64(1800))
}

@(test)
test_a_run_across_a_month_boundary_is_split :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	f.now = "2026-11-30T23:00:00Z"
	_, _ = run_on_transition(&f.svc, OWNER, .Sleeping, .Starting)
	f.now = "2026-12-01T02:00:00Z"
	_, _ = run_on_status(&f.svc, OWNER, "stopped")
	testing.expect_value(t, month_usage(t, f, "2026-11"), i64(3600))
	testing.expect_value(t, month_usage(t, f, "2026-12"), i64(7200))
	testing.expect_value(t, month_usage(t, f, "2026-10"), i64(0))
	// An open run across New Year: December up to its end, January up to now.
	f.now = "2026-12-31T22:30:00Z"
	_, _ = run_on_transition(&f.svc, OWNER, .Sleeping, .Starting)
	f.now = "2027-01-01T01:00:00Z"
	testing.expect_value(t, month_usage(t, f, "2026-12"), i64(7200 + 5400))
	testing.expect_value(t, month_usage(t, f, "2027-01"), i64(3600))
	_, bad := usage_seconds(&f.svc, OWNER, "2026-13")
	testing.expect_value(t, bad.code, domain.Error_Code.Validation_Failed)
}

// More audit rows than list_transitions returns in one page: usage comes from the runs
// table's time-ranged read, so it is still exact.
@(test)
test_usage_is_right_with_more_transitions_than_one_page :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	at(f, 0)
	_, e1 := transition(&f.svc, {owner = OWNER, to = .Sleeping, reason = "enrolled", actor_kind = .Hub, bridge_id = "brg_cloud"})
	_, e2 := transition(&f.svc, {owner = OWNER, to = .Connected, reason = "hello", actor_kind = .Hub})
	testing.expect(t, e1.code == .None && e2.code == .None, "setup")
	RUNS :: 600
	for i in 0 ..< RUNS {
		base := i64(i) * 120
		at(f, base)
		_, d := transition(&f.svc, {owner = OWNER, to = .Draining, reason = "idle", actor_kind = .Hub})
		_, _ = run_on_status(&f.svc, OWNER, "draining")
		at(f, base + 60)
		_, _ = run_on_status(&f.svc, OWNER, "stopped")
		_, c := transition(&f.svc, {owner = OWNER, to = .Connected, reason = "busy", actor_kind = .Hub})
		if d.code != .None || c.code != .None {
			testing.fail_now(t, "a transition failed")
		}
	}
	page := audit(f)
	testing.expectf(t, len(page) < 2 * RUNS + 3, "the transition list is paged (%d rows of %d)", len(page), 2 * RUNS + 3)
	testing.expect_value(t, month_usage(t, f, "2026-12"), i64(RUNS * 60))
}

@(test)
test_only_one_open_run_per_owner :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	at(f, 0)
	first, _ := iface.remote_bridge_run_open(&f.repo, OWNER, f.now, T0_UNIX, .Starting)
	second, err := iface.remote_bridge_run_open(&f.repo, OWNER, f.now, T0_UNIX + 5, .Status_Running)
	testing.expect(t, first && !second && err.code == .None, "a second open is a no-op")
	// The unique partial index refuses it even past the repository.
	testing.expect(t, !sqlite.exec(&f.conn, "INSERT INTO remote_bridge_runs (owner_user_id, started_at, started_unix, start_kind) VALUES ('usr_remote', '2026-12-22T09:00:00Z', 1797930000, 'starting');"), "the index refuses a second open run")
	// Another owner opens its own.
	other, _ := iface.remote_bridge_run_open(&f.repo, domain.User_ID("usr_other"), f.now, T0_UNIX, .Starting)
	testing.expect(t, other, "per owner")
	// Once closed, the next open succeeds; closed runs do not count against the index.
	at(f, 100)
	_, _ = run_on_status(&f.svc, OWNER, "stopped")
	at(f, 200)
	third, _ := run_on_transition(&f.svc, OWNER, .Sleeping, .Starting)
	testing.expect(t, third, "a new run after the close")
	runs, _ := iface.remote_bridge_runs_overlapping(&f.repo, OWNER, 0, T0_UNIX + 1000)
	testing.expect_value(t, len(runs), 2)
	// An end before the start is clamped to the start.
	closed, _ := iface.remote_bridge_run_close(&f.repo, OWNER, T0, T0_UNIX, .Stopped)
	testing.expect(t, closed, "closed")
	runs, _ = iface.remote_bridge_runs_overlapping(&f.repo, OWNER, 0, T0_UNIX + 1000)
	testing.expect(t, len(runs) == 2 && runs[1].started_unix == T0_UNIX + 200 && runs[1].ended_unix == runs[1].started_unix && runs[1].ended_at == runs[1].started_at, "never ends before it starts")
}

// The bounded fallbacks (§3.1): a stop that keeps failing closes at stop_requested_at;
// status reads failing for 30 min close at last running + 5 min.
@(test)
test_stop_failed_and_status_unknown_close_at_their_bounds :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	at(f, 0)
	_, _ = run_on_transition(&f.svc, OWNER, .Sleeping, .Starting)
	at(f, 4000)
	closed, err := run_close_stop_failed(&f.svc, OWNER, "2026-12-22T08:30:00Z")
	testing.expect(t, closed && err.code == .None, "closed")
	testing.expect_value(t, month_usage(t, f, "2026-12"), i64(1800))
	at(f, 5000)
	_, _ = run_on_status(&f.svc, OWNER, "running")
	at(f, 7000)
	closed, _ = run_close_status_unknown(&f.svc, OWNER, platform.format_rfc3339_utc(time.unix(T0_UNIX + 5600, 0)))
	testing.expect(t, closed, "closed")
	runs, _ := iface.remote_bridge_runs_overlapping(&f.repo, OWNER, 0, T0_UNIX + 10_000)
	testing.expect(t, len(runs) == 2 && runs[0].end_kind == "stop_failed" && runs[1].end_kind == "status_unknown" && runs[1].ended_unix == T0_UNIX + 5900, "kinds and bounds")
	testing.expect_value(t, month_usage(t, f, "2026-12"), i64(1800 + 900))
}

@(test)
test_settings_put_validates_ranges :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	d, _ := settings_get(&f.svc, OWNER)
	testing.expect(t, d.idle_stop_minutes == 5 && d.monthly_hour_limit == 10 && d.concurrency_cap == 2 && d.alert_percent == 80 && d.updated_at == "", "defaults without a row")
	ok := domain.Remote_Bridge_Settings{idle_stop_minutes = 15, monthly_hour_limit = 40, concurrency_cap = 3, alert_percent = 90}
	bad := [?]domain.Remote_Bridge_Settings{
		{idle_stop_minutes = 0, monthly_hour_limit = 40, concurrency_cap = 3, alert_percent = 90},
		{idle_stop_minutes = 121, monthly_hour_limit = 40, concurrency_cap = 3, alert_percent = 90},
		{idle_stop_minutes = 15, monthly_hour_limit = 0, concurrency_cap = 3, alert_percent = 90},
		{idle_stop_minutes = 15, monthly_hour_limit = 745, concurrency_cap = 3, alert_percent = 90},
		{idle_stop_minutes = 15, monthly_hour_limit = 40, concurrency_cap = 0, alert_percent = 90},
		{idle_stop_minutes = 15, monthly_hour_limit = 40, concurrency_cap = 11, alert_percent = 90},
		{idle_stop_minutes = 15, monthly_hour_limit = 40, concurrency_cap = 3, alert_percent = 0},
		{idle_stop_minutes = 15, monthly_hour_limit = 40, concurrency_cap = 3, alert_percent = 100},
		{idle_stop_minutes = -1, monthly_hour_limit = -1, concurrency_cap = -1, alert_percent = -1},
	}
	for b, i in bad {
		_, err := settings_put(&f.svc, OWNER, b)
		testing.expectf(t, err.code == .Validation_Failed, "case %d refused", i)
		_, stored, _ := iface.remote_bridge_settings_get(&f.repo, OWNER)
		testing.expectf(t, !stored, "case %d writes nothing", i)
	}
	saved, err := settings_put(&f.svc, OWNER, ok)
	testing.expect(t, err.code == .None && saved.idle_stop_minutes == 15 && saved.monthly_hour_limit == 40 && saved.concurrency_cap == 3 && saved.alert_percent == 90 && saved.updated_at == T0, "stored and answered")
	// The bounds themselves are accepted; a refused update keeps the stored row.
	lo := domain.Remote_Bridge_Settings{idle_stop_minutes = 1, monthly_hour_limit = 1, concurrency_cap = 1, alert_percent = 1}
	hi := domain.Remote_Bridge_Settings{idle_stop_minutes = 120, monthly_hour_limit = 744, concurrency_cap = 10, alert_percent = 99}
	_, lo_err := settings_put(&f.svc, OWNER, lo)
	_, hi_err := settings_put(&f.svc, OWNER, hi)
	testing.expect(t, lo_err.code == .None && hi_err.code == .None, "bounds accepted")
	_, _ = settings_put(&f.svc, OWNER, bad[0])
	cur, _ := settings_get(&f.svc, OWNER)
	testing.expect(t, cur.idle_stop_minutes == 120 && cur.monthly_hour_limit == 744, "a refused update keeps the stored row")
	// Another owner still has the defaults.
	other, _ := settings_get(&f.svc, domain.User_ID("usr_other"))
	testing.expect_value(t, other.monthly_hour_limit, 10)
}
