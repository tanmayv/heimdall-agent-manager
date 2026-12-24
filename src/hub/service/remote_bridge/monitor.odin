// The Worker status monitor (C5.2; plan docs/plans/c5-idle-limits-increments.md §3.1,
// §3.2). Every reaper sweep it reads the Worker status of each owner it must watch,
// at most once per MONITOR_INTERVAL_MS normally and once per STATUS_READ_MIN_GAP_MS
// (10 s, the shared limiter's floor) while PROMPT, and acts on the answer: it opens
// and closes metered runs, moves a lost or wiped state to needs_reenroll, stops
// containers nobody wants, and ends a stop that keeps failing. Its reads are also the
// keepalive for the Worker's hub-silence backstop (it replaces C3's keepalive loop).
//
// WATCHED: a record that is starting, connected or draining; or has an open run; or an
// unexpired enrol marker; or a stop request. A needs_reenroll or disabled record is
// watched only for a marker, an open run or a stop request, and never once the
// container is stopped or its stop failed, so the monitor never keeps an unwanted
// container alive.
//
// PROMPT (read every 10 s) is derived from the record, so no event needs to tell the
// monitor: a stop request is pending; or the record is sleeping with an open run less
// than PROMPT_AFTER_DISCONNECT_MS after it moved there (a disconnect, the end of a
// drain, a failed start); or it is disabled or needs_reenroll with an open run.
package remote_bridge

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

MONITOR_INTERVAL_MS :: 5 * 60 * 1000
PROMPT_AFTER_DISCONNECT_MS :: 2 * 60 * 1000
// A sleeping record whose container still runs this long after the move is an orphan.
ORPHAN_AFTER_MS :: 10 * 60 * 1000
// A disabled record's container (no marker) is metered at most this long.
DISABLED_METER_MS :: 10 * 60 * 1000
// Status reads failing or rate-limited this long close the open run (status_unknown).
STATUS_UNKNOWN_AFTER_MS :: 30 * 60 * 1000
// Reads run on the reaper thread: one attempt, a short timeout, and a sweep stops
// after MONITOR_MAX_FAILED_PER_SWEEP unanswered reads (the next sweep starts after
// the last owner it read, so failing owners never starve the rest).
MONITOR_TIMEOUT_MS :: 5_000
MONITOR_MAX_FAILED_PER_SWEEP :: 2
// DRAIN_UNMARKED_AFTER_MS: a draining record with no stop mark this long after the
// move (the drain's note failed) is stopped by the monitor, which writes the note.
DRAIN_UNMARKED_AFTER_MS :: 60_000

// Monitor_Owner is the monitor's memory of one owner (heap-owned, under monitor_mu).
Monitor_Owner :: struct {
	last_read_ms:    i64, // the last read made (answered or not)
	last_running_ms: i64, // the last answer that said running
	failing_since:   i64, // first of the current run of unanswered/limited reads; 0 when answered
}

// Stop_Failed_Hook is told once when a hub stop failed for STOP_FAIL_AFTER_MS (the
// owner card "Your cloud bridge could not be stopped"; the app raises it).
Stop_Failed_Hook :: proc(ctx: rawptr, owner: domain.User_ID)

with_stop_failed_hook :: proc(svc: ^Service, hook: Stop_Failed_Hook, ctx: rawptr) {
	svc.stop_failed = hook
	svc.stop_failed_ctx = ctx
}

// enrol_marker answers the record's Enable ceremony marker (C6.1, migration
// remote_bridge_007): set when it holds an unexpired nonce. While it is set, the
// monitor only meters a disabled or needs_reenroll record's container: C6.1's cancel,
// takeover and expiry pass own it.
enrol_marker :: proc(svc: ^Service, rec: domain.Remote_Bridge) -> (set: bool, expires_at: string) {
	if !enrol_marker_live(svc, rec) do return false, ""
	return true, rec.enrol_expires_at
}

@(private = "file")
ms_of :: proc(s: string) -> (i64, bool) {
	return platform.rfc3339_to_unix_ms(s)
}

// monitor_watched: whether the monitor reads this owner at all (see the header).
monitor_watched :: proc(svc: ^Service, rec: domain.Remote_Bridge, has_run: bool) -> bool {
	// A stop that failed for STOP_FAIL_AFTER_MS ends polling in every state: its run
	// was closed at the stop request and is not reopened (the user is not charged for a
	// hub-side stop failure); the Worker's hub-silence backstop stops the container. A
	// restart clears the mark (transition), and polling resumes with it.
	if rec.stop_failed_at != "" do return false
	marker, _ := enrol_marker(svc, rec)
	stop_pending := rec.stop_requested_at != "" && rec.stop_failed_at == ""
	#partial switch rec.state {
	case .Starting, .Connected, .Draining:
		return true
	case .Disabled, .Needs_Reenroll:
		return marker || has_run || stop_pending
	}
	return has_run || marker || stop_pending
}

// monitor_prompt: whether this owner is read at the prompt pace (see the header).
monitor_prompt :: proc(rec: domain.Remote_Bridge, has_run: bool, now: i64, paused := false) -> bool {
	if rec.stop_requested_at != "" && rec.stop_failed_at == "" do return true
	// Held or paused (C5.4): a record with a container is stopped within a tick.
	held_or_paused := rec.hold_reason != "" || paused
	#partial switch rec.state {
	case .Starting, .Connected:
		return held_or_paused // a held or paused record that connects is drained at once
	case .Draining:
		return true // the stop is in flight (or its note is missing: DRAIN_UNMARKED_AFTER_MS)
	case .Sleeping:
		if held_or_paused && has_run do return true
		moved, ok := ms_of(rec.updated_at)
		return has_run && ok && now - moved < PROMPT_AFTER_DISCONNECT_MS
	case .Disabled, .Needs_Reenroll:
		return has_run
	}
	return false
}

// monitor_all runs one monitor sweep (reaper: every sweep, after reconcile_all).
// Returns the reads made.
monitor_all :: proc(svc: ^Service, worker: ^Worker_Client) -> (int, domain.Domain_Error) {
	if worker == nil || !worker.enabled do return 0, {}
	now, ok := ms_of(platform.clock_now(svc.clock))
	if !ok do return 0, {}
	rows, err := iface.remote_bridge_list_in_states(svc.repo, []domain.Remote_Bridge_State{.Starting, .Connected, .Draining, .Sleeping, .Needs_Reenroll, .Disabled})
	if err.code != .None do return 0, err
	quick := worker^ // shares the key and URL; never destroyed
	quick.max_attempts = 1
	quick.timeout_ms = MONITOR_TIMEOUT_MS
	// C5.4: the kill switch, read once per sweep (a CLI change re-runs placement).
	pauses := pause_sweep(svc)
	reads, failed := 0, 0
	// The sweep starts where the last one ended early, so owners whose reads keep
	// failing cannot keep every later owner unread (each sweep reads past them).
	start := monitor_cursor_take(svc, len(rows))
	for i in 0 ..< len(rows) {
		rec := rows[(start + i) % len(rows)]
		if failed >= MONITOR_MAX_FAILED_PER_SWEEP {
			monitor_cursor_store(svc, (start + i) % len(rows))
			break
		}
		run, has_run, rerr := iface.remote_bridge_open_run(svc.repo, rec.owner_user_id)
		if rerr.code != .None do continue
		if !monitor_watched(svc, rec, has_run) {
			monitor_forget(svc, rec.owner_user_id)
			continue
		}
		// A disabled record's container with no marker: metered for DISABLED_METER_MS
		// at most, from the latest of the disable, the marker's expiry and the run's
		// start. Then its run closes at that time and polling ends (C6.1's expiry pass
		// keeps retrying the destroy; the monitor makes no Worker call for it).
		if rec.state == .Disabled && has_run {
			if marker, _ := enrol_marker(svc, rec); !marker {
				bound := disabled_bound(rec, run)
				if bound_ms, bok := ms_of(bound); bok && now - bound_ms >= DISABLED_METER_MS {
					_, _ = run_close_stop_failed(svc, rec.owner_user_id, bound)
					monitor_forget(svc, rec.owner_user_id)
					continue
				}
			}
		}
		// C5.4: a connected record under a pause is drained without waiting for an
		// answered status read (a drain needs none), so an unreachable or rate-limited
		// Worker never keeps it connected under the kill switch.
		if rec.state == .Connected && rec.stop_requested_at == "" {
			if p, by_hub := pause_view_covers(pauses, rec.owner_user_id); p {
				_, _ = drain(svc, rec.owner_user_id, &quick, .Hub_Paused if by_hub else .Account_Paused)
				continue
			}
		}
		st := monitor_state(svc, rec.owner_user_id)
		rec_paused, _ := pause_view_covers(pauses, rec.owner_user_id)
		gap := i64(STATUS_READ_MIN_GAP_MS) if monitor_prompt(rec, has_run, now, rec_paused) else i64(MONITOR_INTERVAL_MS)
		if st.last_read_ms != 0 && now - st.last_read_ms < gap do continue
		status, answered, limited := read_status(svc, rec.owner_user_id, &quick, .Monitor)
		if !limited {
			reads += 1
			st.last_read_ms = now
		}
		if !answered {
			if !limited do failed += 1
			if st.failing_since == 0 do st.failing_since = now
			if has_run && now - st.failing_since >= STATUS_UNKNOWN_AFTER_MS {
				last := st.last_running_ms if st.last_running_ms > 0 else run.started_unix * 1000
				_, _ = run_close_status_unknown(svc, rec.owner_user_id, platform.format_rfc3339_utc(unix_ms_time(last)))
				st.failing_since = 0
			}
			monitor_store(svc, rec.owner_user_id, st)
			continue
		}
		st.failing_since = 0
		if worker_state_running(status.state) do st.last_running_ms = now
		monitor_store(svc, rec.owner_user_id, st)
		monitor_answer(svc, &quick, rec, status, now, pauses)
	}
	return reads, {}
}

// monitor_answer acts on one answered read (plan §3.2's table).
@(private = "file")
monitor_answer :: proc(svc: ^Service, worker: ^Worker_Client, rec: domain.Remote_Bridge, status: Worker_Status, now: i64, pauses: Pause_View = {}) {
	paused, by_hub := pause_view_covers(pauses, rec.owner_user_id)
	owner := rec.owner_user_id
	if status.state_lost && rec.bridge_id != "" && is_active(rec.state) {
		_ = mark_needs_reenroll(svc, rec.bridge_id, "state_lost")
		return
	}
	if !status.enrolled && rec.bridge_id != "" && is_active(rec.state) {
		_ = mark_needs_reenroll(svc, rec.bridge_id, "state_wiped")
		return
	}
	if !worker_state_running(status.state) {
		if status.state == "stopped" {
			_, _ = run_on_status(svc, owner, "stopped")
			if rec.stop_requested_at != "" || rec.stop_failed_at != "" do _ = iface.remote_bridge_clear_stop(svc.repo, owner)
		}
		return
	}
	_, _ = run_on_status(svc, owner, status.state)
	marker, _ := enrol_marker(svc, rec)
	if marker && (rec.state == .Disabled || rec.state == .Needs_Reenroll) do return // meter only
	// A hub stop that is pending: retry it, or end it after STOP_FAIL_AFTER_MS.
	if rec.stop_requested_at != "" {
		if rec.stop_failed_at != "" do return
		requested, ok := ms_of(rec.stop_requested_at)
		if ok && now - requested >= STOP_FAIL_AFTER_MS {
			_ = iface.remote_bridge_set_stop_failed(svc.repo, owner, platform.clock_now(svc.clock))
			_, _ = run_close_stop_failed(svc, owner, rec.stop_requested_at)
			fmt.eprintfln("hub: remote bridge of %s could not be stopped for %d min; its run is closed and polling ends", string(owner), STOP_FAIL_AFTER_MS / 60_000)
			if svc.stop_failed != nil do svc.stop_failed(svc.stop_failed_ctx, owner)
			return
		}
		if rec.state != .Disabled && rec.state != .Connected && rec.state != .Starting {
			_, _ = worker_stop(worker, string(owner))
		}
		return
	}
	hold, held := hold_from_string(rec.hold_reason)
	#partial switch rec.state {
	case .Draining:
		// A drain whose stop note failed: no mark, so nothing else retries the stop.
		if moved, ok := ms_of(rec.updated_at); ok && now - moved >= DRAIN_UNMARKED_AFTER_MS {
			_ = iface.remote_bridge_note_stop(svc.repo, owner, "drain", platform.clock_now(svc.clock))
			_, _ = worker_stop(worker, string(owner))
		}
	case .Needs_Reenroll:
		_ = stop_unconnected(svc, owner, worker, .Reenroll)
	case .Sleeping:
		if held && rec.hold_reason != "" {
			_ = stop_unconnected(svc, owner, worker, hold_stop_reason(hold))
		} else if paused {
			_ = stop_unconnected(svc, owner, worker, .Hub_Paused if by_hub else .Account_Paused)
		} else if moved, ok := ms_of(rec.updated_at); ok && now - moved > ORPHAN_AFTER_MS {
			_ = stop_unconnected(svc, owner, worker, .Orphan)
		}
	case .Connected:
		if held && rec.hold_reason != "" {
			_, _ = drain(svc, owner, worker, hold_drain_reason(hold))
		} else if paused {
			_, _ = drain(svc, owner, worker, .Hub_Paused if by_hub else .Account_Paused) // no hold stored
		}
	}
	// Disabled (no marker): no Worker call (C6.1's expiry pass owns the destroy retry).
	// Starting while held or paused: drained when it connects (the Connected case above).
}

hold_stop_reason :: proc(k: Hold_Kind) -> Stop_Reason {
	switch k {
	case .User_Stop: return .Held
	case .Limit:     return .Limit_Reached
	case .Paused:    return .Paused
	}
	return .Held
}

hold_drain_reason :: proc(k: Hold_Kind) -> Drain_Reason {
	switch k {
	case .User_Stop: return .User_Stop
	case .Limit:     return .Limit_Reached
	case .Paused:    return .Paused
	}
	return .User_Stop
}

// disabled_bound: the latest of the move to disabled, the marker's expiry and the open
// run's start (so a run never ends before it started).
disabled_bound :: proc(rec: domain.Remote_Bridge, run: domain.Remote_Bridge_Run) -> string {
	best := rec.updated_at
	best_ms, _ := ms_of(best)
	for c in ([]string{rec.enrol_expires_at, run.started_at}) {
		if ms, ok := ms_of(c); ok && ms > best_ms {best, best_ms = c, ms}
	}
	return best
}

@(private = "file")
unix_ms_time :: proc(ms: i64) -> time.Time {
	return time.unix(ms / 1000, 0)
}

@(private = "file")
monitor_state :: proc(svc: ^Service, owner: domain.User_ID) -> Monitor_Owner {
	sync.mutex_lock(&svc.monitor_mu)
	defer sync.mutex_unlock(&svc.monitor_mu)
	return svc.monitor_owners[string(owner)]
}

@(private = "file")
monitor_store :: proc(svc: ^Service, owner: domain.User_ID, st: Monitor_Owner) {
	sync.mutex_lock(&svc.monitor_mu)
	defer sync.mutex_unlock(&svc.monitor_mu)
	heap := runtime.heap_allocator()
	if svc.monitor_owners == nil do svc.monitor_owners = make(map[string]Monitor_Owner, 8, heap)
	if _, found := svc.monitor_owners[string(owner)]; found {
		svc.monitor_owners[string(owner)] = st
		return
	}
	svc.monitor_owners[strings.clone(string(owner), heap)] = st
}

// monitor_forget drops an owner the monitor no longer watches, so one that comes back
// is read at once and the map stays bounded.
@(private = "file")
monitor_cursor_take :: proc(svc: ^Service, n: int) -> int {
	sync.mutex_lock(&svc.monitor_mu)
	defer sync.mutex_unlock(&svc.monitor_mu)
	c := svc.monitor_cursor
	svc.monitor_cursor = 0
	return c % n if n > 0 && c > 0 else 0
}

@(private = "file")
monitor_cursor_store :: proc(svc: ^Service, c: int) {
	sync.mutex_lock(&svc.monitor_mu)
	defer sync.mutex_unlock(&svc.monitor_mu)
	svc.monitor_cursor = c
}

@(private = "file")
monitor_forget :: proc(svc: ^Service, owner: domain.User_ID) {
	sync.mutex_lock(&svc.monitor_mu)
	defer sync.mutex_unlock(&svc.monitor_mu)
	if svc.monitor_owners == nil do return
	for k in svc.monitor_owners {
		if k != string(owner) do continue
		delete_key(&svc.monitor_owners, k)
		delete(k, runtime.heap_allocator())
		return
	}
}

// monitor_state_destroy frees the monitor state (tests; production keeps it).
monitor_state_destroy :: proc(svc: ^Service) {
	sync.mutex_lock(&svc.monitor_mu)
	defer sync.mutex_unlock(&svc.monitor_mu)
	for k in svc.monitor_owners do delete(k, runtime.heap_allocator())
	delete(svc.monitor_owners)
	svc.monitor_owners = nil
}
