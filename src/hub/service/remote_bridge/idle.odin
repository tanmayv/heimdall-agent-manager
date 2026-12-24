// Idle stop and max uptime (C5.2; plan docs/plans/c5-idle-limits-increments.md §3.3).
//
// BUSY means any of: a task lease in an active work or review phase on the bridge; a
// signal the app reports through Busy_Signals (a pending start or a grant being sent,
// an open shell stream or agent pane stream, a Claude login in progress, an MCP request
// in the window); or recent activity from an instance on the bridge, which calls
// note_activity and bumps last_busy_at. A bridge that is not busy for the owner's
// idle_stop_minutes is drained (reason idle). last_busy_at restarts on every move into
// starting or connected, so a bridge that just connected gets the full window.
//
// The decision is atomic with the grant side: drain CASes connected -> draining, then
// re-checks busy (is_busy) and moves back if work arrived; C4's grant path re-reads the
// record inside its write unit of work and refuses a draining bridge.
//
// MAX UPTIME: a run older than MAX_UPTIME_MS is drained (reason max_uptime) even when
// busy; C3.6 pushes the WIP on the drain.
package remote_bridge

import "base:runtime"
import "core:strings"
import "core:sync"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

MAX_UPTIME_MS :: 12 * 60 * 60 * 1000
// note_activity writes the idle clock at most this often per bridge.
ACTIVITY_WRITE_GAP_MS :: 15_000

// Busy_Signals answers the app's busy signals for a remote bridge (nil: none).
Busy_Signals :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> bool

with_busy_signals :: proc(svc: ^Service, signals: Busy_Signals, ctx: rawptr) {
	svc.busy_signals = signals
	svc.busy_signals_ctx = ctx
}

// busy_now: a busy signal holds right now (leases, the app's signals).
busy_now :: proc(svc: ^Service, rec: domain.Remote_Bridge) -> bool {
	if rec.bridge_id == "" do return false
	if n, err := iface.remote_bridge_active_leases(svc.repo, rec.owner_user_id, rec.bridge_id); err.code != .None || n > 0 do return true // fail busy
	if streams_open(svc, rec.bridge_id) do return true
	if svc.busy_signals != nil && svc.busy_signals(svc.busy_signals_ctx, rec.owner_user_id, rec.bridge_id) do return true
	return false
}

// idle_window_ms: the owner's idle_stop_minutes.
idle_window_ms :: proc(svc: ^Service, owner: domain.User_ID) -> i64 {
	s, err := settings_get(svc, owner)
	if err.code != .None do return i64(domain.REMOTE_BRIDGE_DEFAULT_SETTINGS.idle_stop_minutes) * 60_000
	return i64(s.idle_stop_minutes) * 60_000
}

// is_busy is drain's re-check (Service.busy_check): busy now, or activity within the
// idle window (a notice delivered between the decision and the CAS counts).
is_busy :: proc(svc: ^Service, rec: domain.Remote_Bridge) -> bool {
	if busy_now(svc, rec) do return true
	fresh, found, err := iface.remote_bridge_get(svc.repo, rec.owner_user_id)
	if err.code != .None || !found do return true // fail busy: never stop on a failed read
	now, now_ok := platform.rfc3339_to_unix_ms(platform.clock_now(svc.clock))
	busy, busy_ok := platform.rfc3339_to_unix_ms(fresh.last_busy_at)
	return now_ok && busy_ok && now - busy < idle_window_ms(svc, rec.owner_user_id)
}

// note_activity bumps the idle clock of the remote bridge bridge_id (no-op for a local
// bridge): a chat message delivered to or sent by an instance on it, an agent REST relay
// call from it, an agent runtime activity event. Throttled per bridge.
note_activity :: proc(svc: ^Service, bridge_id: string) {
	if svc == nil || svc.repo == nil || bridge_id == "" do return
	now_s := platform.clock_now(svc.clock)
	now, ok := platform.rfc3339_to_unix_ms(now_s)
	if !ok do return
	{
		sync.mutex_lock(&svc.activity_mu)
		defer sync.mutex_unlock(&svc.activity_mu)
		heap := runtime.heap_allocator()
		if svc.activity_at == nil do svc.activity_at = make(map[string]i64, 8, heap)
		if at, found := svc.activity_at[bridge_id]; found {
			if now - at < ACTIVITY_WRITE_GAP_MS && now >= at do return
			svc.activity_at[bridge_id] = now
		} else {
			svc.activity_at[strings.clone(bridge_id, heap)] = now
		}
	}
	rec, found, err := iface.remote_bridge_find_by_bridge(svc.repo, bridge_id)
	if err.code != .None || !found || !is_active(rec.state) do return
	_ = iface.remote_bridge_set_last_busy(svc.repo, rec.owner_user_id, now_s)
}

// idle_all is the idle and max-uptime sweep over connected records (reaper, after the
// monitor). Returns the drains it made.
idle_all :: proc(svc: ^Service, worker: ^Worker_Client) -> (int, domain.Domain_Error) {
	now_s := platform.clock_now(svc.clock)
	now, ok := platform.rfc3339_to_unix_ms(now_s)
	if !ok do return 0, {}
	rows, err := iface.remote_bridge_list_in_states(svc.repo, []domain.Remote_Bridge_State{.Connected})
	if err.code != .None do return 0, err
	drains := 0
	for rec in rows {
		if rec.bridge_id == "" do continue
		if run, has_run, _ := iface.remote_bridge_open_run(svc.repo, rec.owner_user_id); has_run && now - run.started_unix * 1000 >= MAX_UPTIME_MS {
			if res, _ := drain(svc, rec.owner_user_id, worker, .Max_Uptime); res == .Drained do drains += 1
			continue
		}
		if busy_now(svc, rec) {
			_ = iface.remote_bridge_set_last_busy(svc.repo, rec.owner_user_id, now_s)
			continue
		}
		busy, busy_ok := platform.rfc3339_to_unix_ms(rec.last_busy_at)
		if !busy_ok {
			_ = iface.remote_bridge_set_last_busy(svc.repo, rec.owner_user_id, now_s) // no clock yet: start one
			continue
		}
		if now - busy < idle_window_ms(svc, rec.owner_user_id) do continue
		if res, _ := drain(svc, rec.owner_user_id, worker, .Idle); res == .Drained do drains += 1
	}
	return drains, {}
}

// activity_state_destroy frees the activity throttle (tests; production keeps it).
activity_state_destroy :: proc(svc: ^Service) {
	sync.mutex_lock(&svc.activity_mu)
	defer sync.mutex_unlock(&svc.activity_mu)
	for k in svc.activity_at do delete(k, runtime.heap_allocator())
	delete(svc.activity_at)
	svc.activity_at = nil
	for k in svc.open_streams do delete(k, runtime.heap_allocator())
	delete(svc.open_streams)
	svc.open_streams = nil
}

// stream_open / stream_close count the open shell streams and agent pane streams on a
// bridge (an open terminal keeps a remote bridge busy, even with no output). Both are
// no-ops for a nil service; close never goes below zero.
stream_open :: proc(svc: ^Service, bridge_id: string) {
	if svc == nil || bridge_id == "" do return
	sync.mutex_lock(&svc.activity_mu)
	defer sync.mutex_unlock(&svc.activity_mu)
	heap := runtime.heap_allocator()
	if svc.open_streams == nil do svc.open_streams = make(map[string]int, 8, heap)
	if _, found := svc.open_streams[bridge_id]; found {
		svc.open_streams[bridge_id] += 1
		return
	}
	svc.open_streams[strings.clone(bridge_id, heap)] = 1
}

stream_close :: proc(svc: ^Service, bridge_id: string) {
	if svc == nil || bridge_id == "" do return
	sync.mutex_lock(&svc.activity_mu)
	defer sync.mutex_unlock(&svc.activity_mu)
	if n, found := svc.open_streams[bridge_id]; found && n > 0 do svc.open_streams[bridge_id] = n - 1
}

streams_open :: proc(svc: ^Service, bridge_id: string) -> bool {
	sync.mutex_lock(&svc.activity_mu)
	defer sync.mutex_unlock(&svc.activity_mu)
	return svc.open_streams[bridge_id] > 0
}
