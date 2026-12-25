// Metering (C5.1; plan docs/plans/c5-idle-limits-increments.md §3.1): the hours an
// owner's cloud container runs, from metered runs in remote_bridge_runs.
//
// A container is RUNNING while the Worker reports starting, running or draining;
// stopped is not running. A run OPENS at the first of: a move into starting, a move
// into connected from sleeping, disabled or needs_reenroll (an enrol-started container
// or a rollout restart), or a status read answering running. A run CLOSES only on
// evidence that the container stopped (a status read answering stopped), or on the two
// bounded fallbacks (run_close_stop_failed, run_close_status_unknown). A disconnect
// alone never closes a run: "sleeping" means no connection, not a stopped container.
//
// usage_seconds sums the overlap of the owner's runs with a UTC calendar month through
// a time-ranged read on the runs table; it never reads the transition list.
//
// Callers (C5.2): transition() calls run_on_transition after every committed move; the
// monitor (monitor.odin) calls run_on_status with every answered read and the two
// bounded closes.
package remote_bridge

import "core:fmt"
import "core:strings"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// STATUS_UNKNOWN_GRACE_S: a run whose status reads failed for 30 min closes at its
// last confirmed running read plus this grace (§3.1).
STATUS_UNKNOWN_GRACE_S :: 5 * 60

// worker_state_running: the Worker states that count as a running container.
worker_state_running :: proc(state: string) -> bool {
	return state == "starting" || state == "running" || state == "draining"
}

@(private = "file")
now_unix_s :: proc(svc: ^Service) -> (string, i64, bool) {
	now := platform.clock_now(svc.clock)
	ms, ok := platform.rfc3339_to_unix_ms(now)
	return now, ms / 1000, ok
}

@(private = "file")
unix_s_to_rfc3339 :: proc(s: i64) -> string {
	return platform.format_rfc3339_utc(time.unix(s, 0))
}

// run_on_transition applies the open rules to one committed lifecycle move.
// opened: this move opened a run (false when one was already open or the move opens
// none). A move never closes a run.
run_on_transition :: proc(svc: ^Service, owner: domain.User_ID, from, to: domain.Remote_Bridge_State) -> (opened: bool, err: domain.Domain_Error) {
	if !is_restart_move(from, to) do return false, {}
	kind: domain.Remote_Bridge_Run_Start_Kind = .Starting if to == .Starting else .Reconnect
	now, unix, ok := now_unix_s(svc)
	if !ok do return false, domain.domain_error(.Internal_Error, "the clock has no time")
	return iface.remote_bridge_run_open(svc.repo, owner, now, unix, kind)
}

// is_restart_move: a move that starts a new container (into starting, or connected
// from a state with no wanted container). The repository clears the stop marks on it.
is_restart_move :: proc(from, to: domain.Remote_Bridge_State) -> bool {
	return to == .Starting || (to == .Connected && (from == .Sleeping || from == .Disabled || from == .Needs_Reenroll))
}

// run_close_restart (C5.2): a restart that lands before the monitor's stopped read
// for the hub's pending stop. The open run belongs to the container before it, so it
// closes at the stop: the move to sleeping (the bridge disconnected), else the stop
// request; never before the run started. The restart's own move then opens the next
// run, so the stopped interval is the only gap. closed: false when no run was open.
run_close_restart :: proc(svc: ^Service, current: domain.Remote_Bridge) -> (bool, domain.Domain_Error) {
	if current.stop_requested_at == "" || current.stop_failed_at != "" do return false, {} // a failed stop closed its run already
	run, has_run, err := iface.remote_bridge_open_run(svc.repo, current.owner_user_id)
	if err.code != .None || !has_run do return false, err
	at := current.updated_at if current.state == .Sleeping else current.stop_requested_at
	at_ms, ok := platform.rfc3339_to_unix_ms(at)
	if !ok do return false, domain.domain_error(.Validation_Failed, "the stop time is not a hub timestamp")
	if at_ms / 1000 < run.started_unix do at, at_ms = run.started_at, run.started_unix * 1000
	return iface.remote_bridge_run_close(svc.repo, current.owner_user_id, at, at_ms / 1000, .Stopped)
}

// Run_Status_Effect is what a status answer did to the owner's runs.
Run_Status_Effect :: enum u8 {
	None,   // running with a run already open, or stopped with none open
	Opened, // running and no run was open
	Closed, // stopped: the open run ended now
}

// run_on_status applies one Worker status answer read now.
run_on_status :: proc(svc: ^Service, owner: domain.User_ID, worker_state: string) -> (Run_Status_Effect, domain.Domain_Error) {
	now, unix, ok := now_unix_s(svc)
	if !ok do return .None, domain.domain_error(.Internal_Error, "the clock has no time")
	if worker_state_running(worker_state) {
		opened, err := iface.remote_bridge_run_open(svc.repo, owner, now, unix, .Status_Running)
		return .Opened if opened else .None, err
	}
	if worker_state != "stopped" do return .None, domain.domain_error(.Validation_Failed, "unknown Worker state")
	closed, err := iface.remote_bridge_run_close(svc.repo, owner, now, unix, .Stopped)
	return .Closed if closed else .None, err
}

// run_close_stop_failed closes the open run at stop_requested_at: the hub's stop kept
// failing for 10 min, and the user is not charged past the time the hub asked to stop.
run_close_stop_failed :: proc(svc: ^Service, owner: domain.User_ID, stop_requested_at: string) -> (bool, domain.Domain_Error) {
	ms, ok := platform.rfc3339_to_unix_ms(stop_requested_at)
	if !ok do return false, domain.domain_error(.Validation_Failed, "stop_requested_at is not a hub timestamp")
	return iface.remote_bridge_run_close(svc.repo, owner, stop_requested_at, ms / 1000, .Stop_Failed)
}

// run_close_status_unknown closes the open run at last_running_at + 5 min: status reads
// failed or were rate-limited for 30 min. A later running answer opens a new run.
run_close_status_unknown :: proc(svc: ^Service, owner: domain.User_ID, last_running_at: string) -> (bool, domain.Domain_Error) {
	ms, ok := platform.rfc3339_to_unix_ms(last_running_at)
	if !ok do return false, domain.domain_error(.Validation_Failed, "last_running_at is not a hub timestamp")
	end := ms / 1000 + STATUS_UNKNOWN_GRACE_S
	return iface.remote_bridge_run_close(svc.repo, owner, unix_s_to_rfc3339(end), end, .Status_Unknown)
}

// month_bounds answers [start, end) in unix seconds for a UTC month 'YYYY-MM'.
month_bounds :: proc(month: string) -> (from_unix, to_unix: i64, ok: bool) {
	if len(month) != 7 || month[4] != '-' do return 0, 0, false
	start_ms, s_ok := platform.rfc3339_to_unix_ms(fmt.tprintf("%s-01T00:00:00Z", month))
	if !s_ok do return 0, 0, false
	y, m := 0, 0
	for c in month[0:4] do y = y * 10 + int(c - '0')
	m = int(month[5] - '0') * 10 + int(month[6] - '0')
	if m < 1 || m > 12 do return 0, 0, false
	ny, nm := y, m + 1
	if nm == 13 {ny += 1; nm = 1}
	end_ms, e_ok := platform.rfc3339_to_unix_ms(fmt.tprintf("%04d-%02d-01T00:00:00Z", ny, nm))
	if !e_ok do return 0, 0, false
	return start_ms / 1000, end_ms / 1000, true
}

// current_month answers the UTC month 'YYYY-MM' of the service clock.
current_month :: proc(svc: ^Service) -> (string, bool) {
	now := platform.clock_now(svc.clock)
	if _, ok := platform.rfc3339_to_unix_ms(now); !ok do return "", false
	return strings.clone(now[0:7]), true
}

// usage_seconds sums the overlap of owner's runs with month ('YYYY-MM', UTC). An open
// run counts up to now (never past the month's end).
usage_seconds :: proc(svc: ^Service, owner: domain.User_ID, month: string) -> (i64, domain.Domain_Error) {
	from, to, ok := month_bounds(month)
	if !ok do return 0, domain.domain_error(.Validation_Failed, "month must be YYYY-MM")
	_, now, now_ok := now_unix_s(svc)
	if !now_ok do return 0, domain.domain_error(.Internal_Error, "the clock has no time")
	runs, err := iface.remote_bridge_runs_overlapping(svc.repo, owner, from, to)
	if err.code != .None do return 0, err
	total: i64
	for r in runs {
		end := r.ended_unix if r.ended_at != "" else now
		lo := max(r.started_unix, from)
		hi := min(end, to)
		if hi > lo do total += hi - lo
	}
	return total, {}
}

// Usage is GET /api/v1/remote-bridge/usage's answer for the current UTC month.
Usage :: struct {
	month:           string, // 'YYYY-MM' (UTC)
	seconds:         i64,
	hours:           f64,
	limit_hours:     int,
	percent:         int, // floor(seconds / limit), 0..; may pass 100
	active_leases:   int,
	concurrency_cap: int,
	alerted:         bool, // the month's alert was raised (C5.3)
}

// usage_report answers the owner's usage for the month of the service clock.
usage_report :: proc(svc: ^Service, owner: domain.User_ID) -> (Usage, domain.Domain_Error) {
	month, ok := current_month(svc)
	if !ok do return {}, domain.domain_error(.Internal_Error, "the clock has no time")
	secs, err := usage_seconds(svc, owner, month)
	if err.code != .None do return {}, err
	s, serr := settings_get(svc, owner)
	if serr.code != .None do return {}, serr
	out := Usage{
		month = month, seconds = secs, hours = f64(secs) / 3600, limit_hours = s.monthly_hour_limit,
		concurrency_cap = s.concurrency_cap, alerted = s.alerted_month == month,
	}
	if s.monthly_hour_limit > 0 do out.percent = int(secs * 100 / (i64(s.monthly_hour_limit) * 3600))
	rec, found, rerr := iface.remote_bridge_get(svc.repo, owner)
	if rerr.code != .None do return {}, rerr
	if found && rec.bridge_id != "" {
		n, lerr := iface.remote_bridge_active_leases(svc.repo, owner, rec.bridge_id)
		if lerr.code != .None do return {}, lerr
		out.active_leases = n
	}
	return out, {}
}
