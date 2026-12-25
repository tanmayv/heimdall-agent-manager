package remote_bridge

// C5.3 (plan docs/plans/c5-idle-limits-increments.md §3.4, §3.6; §4 row 5.3): the
// monthly hour limit in admission, the raise, the month rollover, the limit drain
// (behind limit_drains until C3.6) and the 80% alert. Real SQLite, the fixture clock,
// a fake Worker through the send seam (every container answers stopped).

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
LT_T0 :: 1797926400 // 2026-12-22T08:00:00Z

@(private = "file")
Lt_Env :: struct {
	f:        ^Fixture,
	w:        Worker_Client,
	kicks:    int,
	changed:  int,
	alerts:   [dynamic]string, // "<owner> <month> <percent>"
	stops:    int,
}

@(private = "file")
lt_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	e := (^Lt_Env)(ctx)
	if req.path[len(req.path) - 1] == "stop" do e.stops += 1
	return 200, `{"state":"stopped","start_id":"","boot_verifier":"","enrolled":true,"state_lost":false,"last_restore":"none","generation":1}`, true, .None
}

@(private = "file")
lt_env :: proc(t: ^testing.T) -> ^Lt_Env {
	e := new(Lt_Env)
	e.f = fixture(t)
	e.alerts = make([dynamic]string)
	e.w = new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	e.w.send, e.w.send_ctx, e.w.sleep = lt_send, e, proc(ctx: rawptr, ms: int) {}
	with_start_spawn(&e.f.svc, proc(ctx: rawptr, job: ^Start_Job) {(^Lt_Env)(ctx).kicks += 1}, e)
	with_on_changed(&e.f.svc, proc(ctx: rawptr) {(^Lt_Env)(ctx).changed += 1}, e)
	with_usage_alert(&e.f.svc, proc(ctx: rawptr, owner: domain.User_ID, month: string, percent, limit_hours: int) {
		e := (^Lt_Env)(ctx)
		append(&e.alerts, fmt.aprintf("%s %s %d", string(owner), month, percent))
	}, e)
	lt_at(e, 0)
	return e
}

@(private = "file")
lt_env_destroy :: proc(e: ^Lt_Env) {
	monitor_state_destroy(&e.f.svc)
	status_state_destroy(&e.f.svc)
	activity_state_destroy(&e.f.svc)
	start_state_destroy(&e.f.svc)
	worker_client_destroy(&e.w)
	for a in e.alerts do delete(a)
	delete(e.alerts)
	sqlite.close(&e.f.conn)
	free(e)
}

@(private = "file")
lt_at :: proc(e: ^Lt_Env, secs: i64) {
	e.f.now = platform.format_rfc3339_utc(time.unix(LT_T0 + secs, 0))
}

// lt_owner enrols owner (sleeping) with a limit of hours and walks it through steps.
@(private = "file")
lt_owner :: proc(t: ^testing.T, e: ^Lt_Env, owner: domain.User_ID, hours: int, steps: ..domain.Remote_Bridge_State) {
	bridge_id := strings.concatenate({"brg_", string(owner)})
	q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('%s', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", bridge_id, string(owner))
	testing.expect(t, sqlite.exec(&e.f.conn, q), "insert bridge")
	testing.expect_value(t, on_enrolled(&e.f.svc, owner, bridge_id).code, domain.Error_Code.None)
	s := domain.REMOTE_BRIDGE_DEFAULT_SETTINGS
	s.monthly_hour_limit = hours
	_, err := settings_put(&e.f.svc, owner, s)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	for to in steps do lt_move(t, e, owner, to)
}

@(private = "file")
lt_move :: proc(t: ^testing.T, e: ^Lt_Env, owner: domain.User_ID, to: domain.Remote_Bridge_State) {
	_, err := transition(&e.f.svc, {owner = owner, to = to, reason = "test", actor_kind = .System})
	testing.expectf(t, err.code == .None, "move %v: %v", to, err.message)
}

@(private = "file")
lt_rec :: proc(e: ^Lt_Env, owner: domain.User_ID) -> domain.Remote_Bridge {
	r, _, _ := iface.remote_bridge_get(&e.f.repo, owner)
	return r
}

@(private = "file")
lt_limit :: proc(t: ^testing.T, e: ^Lt_Env, owner: domain.User_ID, hours: int) {
	s, _ := settings_get(&e.f.svc, owner)
	s.monthly_hour_limit = hours
	_, err := settings_put(&e.f.svc, owner, s)
	testing.expect_value(t, err.code, domain.Error_Code.None)
}

// Every start path (C4's pending start and sweep, C6's Enable start, the login
// start, Retry, C7b's MCP routing) reaches the Worker only through ensure_started,
// which consults admission first; so no retry mode starts over the limit.
@(test)
test_no_caller_of_ensure_started_starts_over_the_limit :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := lt_env(t)
	defer lt_env_destroy(e)
	O :: domain.User_ID("usr_l_start")
	lt_owner(t, e, O, 1, .Starting, .Connected) // the run opens at 0
	lt_at(e, 3600)
	_, _ = run_on_status(&e.f.svc, O, "stopped") // one hour used
	lt_move(t, e, O, .Sleeping)
	adm, aerr := admission(&e.f.svc, O)
	testing.expect(t, aerr.code == .None && !adm.ok && adm.reason == ADMISSION_LIMIT_REACHED, "admission refuses at the limit")
	for retry in Start_Retry {
		st, err := ensure_started(&e.f.svc, O, &e.w, retry)
		testing.expectf(t, err.code == .None && st.kind == .Refused && st.failure == ADMISSION_LIMIT_REACHED, "%v: %v %v", retry, st, err.message)
	}
	testing.expect_value(t, e.kicks, 0)
	testing.expect_value(t, lt_rec(e, O).state, domain.Remote_Bridge_State.Sleeping)
	// Under the limit (a minute short) it starts.
	P :: domain.User_ID("usr_l_start_ok")
	lt_owner(t, e, P, 1, .Starting, .Connected)
	lt_at(e, 3600 + 3540)
	_, _ = run_on_status(&e.f.svc, P, "stopped")
	lt_move(t, e, P, .Sleeping)
	st, _ := ensure_started(&e.f.svc, P, &e.w, .Now)
	testing.expect(t, st.kind == .Starting && e.kicks == 1, "under the limit it starts")
}

// Until C3.6 (drain-time WIP push) is merged the limit refuses new work only: a
// running bridge at the limit keeps going, unheld, until its idle stop. With
// limit_drains set the sweep drains it with the limit hold.
@(test)
test_a_running_task_is_not_stopped_by_the_limit_until_the_drain :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := lt_env(t)
	defer lt_env_destroy(e)
	O :: domain.User_ID("usr_l_running")
	lt_owner(t, e, O, 1, .Starting, .Connected)
	lt_at(e, 3600 + 60) // over the limit, still running
	n, err := limits_all(&e.f.svc, &e.w)
	testing.expect(t, err.code == .None && n == 0, "refuse-only: no drain")
	rec := lt_rec(e, O)
	testing.expect(t, rec.state == .Connected && rec.hold_reason == "", "still connected, no hold")
	testing.expect_value(t, e.stops, 0)
	adm, _ := admission(&e.f.svc, O)
	testing.expect(t, !adm.ok && adm.reason == ADMISSION_LIMIT_REACHED, "new work is refused")
	// The drain mode (C3.6 merged): drained once, held, one Worker stop.
	e.f.svc.limit_drains = true
	n, _ = limits_all(&e.f.svc, &e.w)
	testing.expect_value(t, n, 1)
	rec = lt_rec(e, O)
	testing.expect(t, rec.state == .Draining && rec.hold_reason == HOLD_IDS[.Limit] && rec.stop_requested_at != "", "drained with the limit hold")
	testing.expect_value(t, e.stops, 1)
	n, _ = limits_all(&e.f.svc, &e.w)
	testing.expect_value(t, n, 0) // once
}

// A raise above the month's usage clears the limit hold, re-runs placement (waiting
// tasks dispatch through on_changed) and admits again; a raise still under the usage
// keeps the hold.
@(test)
test_raising_the_limit_clears_the_hold_and_dispatches_waiting_tasks :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := lt_env(t)
	defer lt_env_destroy(e)
	O :: domain.User_ID("usr_l_raise")
	lt_owner(t, e, O, 1, .Starting, .Connected)
	e.f.svc.limit_drains = true
	lt_at(e, 2 * 3600 + 60) // 2 h 1 min used
	_, _ = limits_all(&e.f.svc, &e.w)
	lt_at(e, 2 * 3600 + 70)
	_, _ = run_on_status(&e.f.svc, O, "stopped")
	lt_move(t, e, O, .Sleeping)
	testing.expect_value(t, lt_rec(e, O).hold_reason, HOLD_IDS[.Limit])
	before := e.changed
	lt_limit(t, e, O, 2) // still under the usage
	testing.expect_value(t, lt_rec(e, O).hold_reason, HOLD_IDS[.Limit])
	adm, _ := admission(&e.f.svc, O)
	testing.expect(t, !adm.ok, "still refused")
	lt_limit(t, e, O, 5)
	testing.expect_value(t, lt_rec(e, O).hold_reason, "")
	testing.expect(t, e.changed > before, "placement re-runs")
	adm, _ = admission(&e.f.svc, O)
	testing.expect(t, adm.ok, "admitted again")
	audits, _ := iface.remote_bridge_list_transitions(&e.f.repo, O, 0)
	unheld := 0
	for a in audits do if a.reason == "unhold:limit" do unheld += 1
	testing.expect_value(t, unheld, 1)
	// A lowered limit changes no hold and re-runs nothing.
	before = e.changed
	lt_limit(t, e, O, 3)
	testing.expect_value(t, e.changed, before)
}

@(test)
test_a_new_month_clears_the_limit_hold :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := lt_env(t)
	defer lt_env_destroy(e)
	O :: domain.User_ID("usr_l_month")
	lt_owner(t, e, O, 1, .Starting, .Connected)
	e.f.svc.limit_drains = true
	lt_at(e, 3600 + 60)
	_, _ = limits_all(&e.f.svc, &e.w)
	_, _ = run_on_status(&e.f.svc, O, "stopped")
	lt_move(t, e, O, .Sleeping)
	testing.expect_value(t, lt_rec(e, O).hold_reason, HOLD_IDS[.Limit])
	// Still December: the hold stays.
	lt_at(e, 5 * 86_400)
	_, _ = limits_all(&e.f.svc, &e.w)
	testing.expect_value(t, lt_rec(e, O).hold_reason, HOLD_IDS[.Limit])
	// The first sweep of January (2027-01-01T00:00:10Z) clears it.
	jan := i64(1798761600 + 10) - LT_T0
	before := e.changed
	lt_at(e, jan)
	_, _ = limits_all(&e.f.svc, &e.w)
	testing.expect_value(t, lt_rec(e, O).hold_reason, "")
	testing.expect(t, e.changed > before, "placement re-runs")
	adm, _ := admission(&e.f.svc, O)
	testing.expect(t, adm.ok, "admitted in the new month")
}

// limit_reached while running (drain mode): drained and held; admission then gives
// the reason C4's placement shows as remote_limit_reached (Raise limit / Wait).
@(test)
test_limit_reached_while_running_drains_and_holds :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := lt_env(t)
	defer lt_env_destroy(e)
	O :: domain.User_ID("usr_l_drain")
	lt_owner(t, e, O, 1, .Starting, .Connected)
	e.f.svc.limit_drains = true
	lt_at(e, 3600)
	n, _ := limits_all(&e.f.svc, &e.w)
	testing.expect_value(t, n, 1)
	rec := lt_rec(e, O)
	testing.expect(t, rec.state == .Draining && rec.hold_reason == HOLD_IDS[.Limit], "drained and held")
	adm, _ := admission(&e.f.svc, O)
	testing.expect(t, !adm.ok && adm.reason == ADMISSION_LIMIT_REACHED, adm.reason)
	// The drained bridge sleeps; on_changed does not restart it (held).
	lt_at(e, 3605)
	lt_move(t, e, O, .Sleeping)
	st, _ := ensure_started(&e.f.svc, O, &e.w, .Never_After_Failure)
	testing.expect(t, st.kind == .Refused && e.kicks == 0, "not restarted")
}

@(test)
test_80_percent_alert_once_per_month_re_armed_by_a_raise :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := lt_env(t)
	defer lt_env_destroy(e)
	O :: domain.User_ID("usr_l_alert")
	lt_owner(t, e, O, 10, .Starting, .Connected)
	for secs: i64 = 600; secs < 8 * 3600; secs += 600 {
		lt_at(e, secs)
		_, _ = limits_all(&e.f.svc, &e.w)
	}
	testing.expect_value(t, len(e.alerts), 0) // under 80 %
	for secs: i64 = 8 * 3600; secs <= 9 * 3600; secs += 600 {
		lt_at(e, secs)
		_, _ = limits_all(&e.f.svc, &e.w)
	}
	testing.expect_value(t, len(e.alerts), 1)
	if len(e.alerts) == 1 do testing.expect_value(t, e.alerts[0], "usr_l_alert 2026-12 80")
	u, _ := usage_report(&e.f.svc, O)
	testing.expect(t, u.alerted, "usage reports the month's alert")
	// A raise re-arms it: still over 80 % of 11 h, so the next sweep alerts again.
	lt_limit(t, e, O, 11)
	testing.expect(t, !settings_alerted(e, O), "re-armed")
	_, _ = limits_all(&e.f.svc, &e.w)
	testing.expect_value(t, len(e.alerts), 2)
	_, _ = limits_all(&e.f.svc, &e.w)
	testing.expect_value(t, len(e.alerts), 2)
	// A new month alerts again once usage crosses 80 % of it.
	jan := i64(1798761600) - LT_T0
	lt_at(e, jan + 60)
	_, _ = limits_all(&e.f.svc, &e.w) // the December run is split at the month; January has 60 s
	testing.expect_value(t, len(e.alerts), 2)
	lt_at(e, jan + 9 * 3600)
	_, _ = limits_all(&e.f.svc, &e.w)
	testing.expect_value(t, len(e.alerts), 3)
	if len(e.alerts) == 3 do testing.expect_value(t, e.alerts[2], "usr_l_alert 2027-01 81")
}

@(private = "file")
settings_alerted :: proc(e: ^Lt_Env, owner: domain.User_ID) -> bool {
	s, _ := settings_get(&e.f.svc, owner)
	return s.alerted_month != ""
}

// lt_owner_defaults enrols owner without storing settings (the usual production case:
// an owner on the defaults has no remote_bridge_settings row) and walks it to connected.
@(private = "file")
lt_owner_defaults :: proc(t: ^testing.T, e: ^Lt_Env, owner: domain.User_ID) {
	bridge_id := strings.concatenate({"brg_", string(owner)})
	q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('%s', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", bridge_id, string(owner))
	testing.expect(t, sqlite.exec(&e.f.conn, q), "insert bridge")
	testing.expect_value(t, on_enrolled(&e.f.svc, owner, bridge_id).code, domain.Error_Code.None)
	lt_move(t, e, owner, .Starting)
	lt_move(t, e, owner, .Connected)
}

// lt_sweep_to runs the monitor's limit sweep every ten minutes from `from` to `to`.
@(private = "file")
lt_sweep_to :: proc(e: ^Lt_Env, from, to: i64) {
	for secs := from; secs <= to; secs += 600 {
		lt_at(e, secs)
		_, _ = limits_all(&e.f.svc, &e.w)
	}
}

@(test)
test_the_alert_for_an_owner_on_the_defaults_inserts_the_alert_month :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := lt_env(t)
	defer lt_env_destroy(e)
	O :: domain.User_ID("usr_l_defaults")
	lt_owner_defaults(t, e, O)
	_, found, _ := iface.remote_bridge_settings_get(&e.f.repo, O)
	testing.expect(t, !found, "no settings row before the alert")
	lt_sweep_to(e, 600, 8 * 3600 + 600) // 80 % of the default 10 h
	testing.expect_value(t, len(e.alerts), 1)
	lt_sweep_to(e, 8 * 3600 + 1200, 9 * 3600)
	testing.expect_value(t, len(e.alerts), 1)
	s, _ := settings_get(&e.f.svc, O)
	testing.expect_value(t, s.alerted_month, "2026-12")
	s.alerted_month, s.updated_at = "", ""
	testing.expect_value(t, s, domain.REMOTE_BRIDGE_DEFAULT_SETTINGS)
}

@(test)
test_without_an_alert_hook_the_month_alert_is_not_spent :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := lt_env(t)
	defer lt_env_destroy(e)
	hook, ctx := e.f.svc.usage_alert, e.f.svc.usage_alert_ctx
	e.f.svc.usage_alert, e.f.svc.usage_alert_ctx = nil, nil
	O :: domain.User_ID("usr_l_nohook")
	lt_owner(t, e, O, 10, .Starting, .Connected)
	lt_sweep_to(e, 600, 9 * 3600)
	testing.expect(t, !settings_alerted(e, O), "nothing stored while nobody can be told")
	// Once a hook is wired, the month's alert still fires, once.
	with_usage_alert(&e.f.svc, hook, ctx)
	lt_sweep_to(e, 9 * 3600 + 600, 9 * 3600 + 1200)
	testing.expect_value(t, len(e.alerts), 1)
	testing.expect(t, settings_alerted(e, O), "stored with the alert")
}
