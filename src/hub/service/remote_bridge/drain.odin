// Stopping and holds (C5.2; plan docs/plans/c5-idle-limits-increments.md §3.2-§3.4,
// shared rules docs/plans/cloud-shared-rules.md §2).
//
// drain is the ONLY path that moves connected -> draining and calls worker_stop for a
// connected bridge. stop_unconnected is the only other stop path: a container that
// still runs with no connection (sleeping, or needs_reenroll), stopped with no
// transition. Both record stop_requested_at, so the monitor reads at the prompt pace
// until the container answers stopped, and closes the run at stop_requested_at if the
// stop keeps failing for STOP_FAIL_AFTER_MS (stop_failed_at, never last_error).
//
// Holds (user_stop, limit, paused) are set by drain and read only through admission,
// so a held bridge is never restarted by ensure_started (on_changed, the pending-start
// sweep, the matcher) until its hold is cleared.
package remote_bridge

import "core:fmt"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// STOP_FAIL_AFTER_MS: a hub stop still not confirmed after this long is a stop
// failure (§3.2): the run closes at stop_requested_at and polling ends.
STOP_FAIL_AFTER_MS :: 10 * 60 * 1000

Drain_Reason :: enum u8 {
	Idle,
	Max_Uptime,
	Limit_Reached,
	Paused,
	User_Stop,
	Hub_Paused,     // the kill switch (C5.4), operator-wide: no hold is stored
	Account_Paused, // the kill switch for one account: no hold is stored (pause.odin)
}

DRAIN_REASON_IDS := [Drain_Reason]string{
	.Idle          = "idle",
	.Max_Uptime    = "max_uptime",
	.Limit_Reached = "limit_reached",
	.Paused        = "paused",
	.User_Stop     = "user_stop",
	.Hub_Paused    = "hub_paused",
	.Account_Paused = "account_paused",
}

Stop_Reason :: enum u8 {
	Orphan,
	Held,
	Paused,
	Limit_Reached,
	Reenroll,
	Hub_Paused,
	Account_Paused,
}

STOP_REASON_IDS := [Stop_Reason]string{
	.Orphan        = "orphan",
	.Held          = "held",
	.Paused        = "paused",
	.Limit_Reached = "limit_reached",
	.Reenroll      = "reenroll",
	.Hub_Paused    = "hub_paused",
	.Account_Paused = "account_paused",
}

// HOLD_IDS: the stored hold_reason values (migration remote_bridge_008).
HOLD_IDS := [Hold_Kind]string{
	.User_Stop = "user_stop",
	.Limit     = "limit",
	.Paused    = "paused",
}

hold_from_string :: proc(s: string) -> (Hold_Kind, bool) {
	for id, k in HOLD_IDS do if id == s do return k, true
	return .User_Stop, false
}

// hold_admission_reason: the admission refusal a stored hold gives.
hold_admission_reason :: proc(k: Hold_Kind) -> string {
	switch k {
	case .User_Stop: return ADMISSION_USER_STOP
	case .Limit:     return ADMISSION_LIMIT_REACHED
	case .Paused:    return ADMISSION_PAUSED
	}
	return ADMISSION_USER_STOP
}

// drain_hold: the hold a drain reason sets (none for idle and max uptime).
drain_hold :: proc(r: Drain_Reason) -> (Hold_Kind, bool) {
	#partial switch r {
	case .User_Stop:     return .User_Stop, true
	case .Limit_Reached: return .Limit, true
	case .Paused:        return .Paused, true
	}
	return .User_Stop, false
}

Drain_Result :: enum u8 {
	Drained,     // connected -> draining, then one Worker stop
	Held_Only,   // not connected: the hold was set; the monitor stops a running container
	Still_Busy,  // the idle re-check found work: draining -> connected, no stop
	Nothing,     // disabled or needs_reenroll, or nothing to do
}

// Busy_Check answers whether the bridge has work (idle.odin's is_busy in production;
// a test may install another). Used for the re-check inside drain.
Busy_Check :: proc(svc: ^Service, rec: domain.Remote_Bridge) -> bool

// drain stops the owner's remote bridge for reason (shared rules §2). The hold the
// reason carries is set first, whatever the state, so nothing restarts it. A connected
// record is moved to draining (CAS); for an idle drain, busy is checked again after
// the CAS and, if work arrived, the record moves back to connected and nothing stops.
// Then one Worker stop is made and stop_requested_at recorded. A failed Worker stop is
// retried by the monitor (prompt reads, then stop_unconnected after the disconnect).
drain :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, reason: Drain_Reason, actor_kind := domain.Remote_Bridge_Actor_Kind.Hub, actor_id := "") -> (Drain_Result, domain.Domain_Error) {
	cur, err := get(svc, owner)
	if err.code != .None do return .Nothing, err
	if hold, has := drain_hold(reason); has && is_active(cur.state) {
		if _, herr := set_hold(svc, owner, hold, actor_kind, actor_id); herr.code != .None do return .Nothing, herr
	}
	if cur.state != .Connected do return .Held_Only if is_active(cur.state) else .Nothing, {}
	moved, terr := transition(svc, Transition_Request{
		owner = owner, to = .Draining, reason = DRAIN_REASON_IDS[reason], actor_kind = actor_kind, actor_id = actor_id,
		expected_version = cur.state_version, quiet = true,
	})
	if terr.code != .None do return .Nothing, terr
	// The idle decision is only safe with this re-check after the CAS: a grant that
	// committed before it is seen here; one after it reads draining and is refused.
	if reason == .Idle && svc.busy_check != nil && svc.busy_check(svc, moved) {
		_, rerr := transition(svc, Transition_Request{
			owner = owner, to = .Connected, reason = "busy", actor_kind = .Hub,
			expected_version = moved.state_version, quiet = true,
		})
		return .Still_Busy, rerr
	}
	// The stop is made even when the note fails: the monitor stops a draining record
	// with no stop mark (DRAIN_UNMARKED_AFTER_MS) and the note is written then.
	now := platform.clock_now(svc.clock)
	nerr := iface.remote_bridge_note_stop(svc.repo, owner, DRAIN_REASON_IDS[reason], now)
	if worker != nil && worker.enabled {
		if _, wres := worker_stop(worker, string(owner)); wres.err != .None {
			fmt.eprintfln("hub: remote bridge drain (%s): worker stop failed: %v; the monitor retries", DRAIN_REASON_IDS[reason], wres.err)
		}
	}
	return .Drained, nerr
}

// stop_unconnected stops a container that runs while its record has no connection
// (shared rules §2): worker_stop, no transition, an audit row 'stop:<reason>', and
// stop_requested_at (set once; the monitor retries each sweep until stopped or until
// STOP_FAIL_AFTER_MS). Only the monitor calls it, never for a live enrol marker.
stop_unconnected :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, reason: Stop_Reason) -> domain.Domain_Error {
	now := platform.clock_now(svc.clock)
	if err := iface.remote_bridge_note_stop(svc.repo, owner, STOP_REASON_IDS[reason], now); err.code != .None do return err
	if worker == nil || !worker.enabled do return {}
	if _, wres := worker_stop(worker, string(owner)); wres.err != .None {
		fmt.eprintfln("hub: remote bridge stop (%s): worker stop failed: %v; retried next sweep", STOP_REASON_IDS[reason], wres.err)
	}
	return {}
}

// set_hold stores a hold (audited 'hold:<kind>'); answers whether it changed.
set_hold :: proc(svc: ^Service, owner: domain.User_ID, kind: Hold_Kind, actor_kind := domain.Remote_Bridge_Actor_Kind.Hub, actor_id := "") -> (bool, domain.Domain_Error) {
	return iface.remote_bridge_set_hold(svc.repo, owner, HOLD_IDS[kind], actor_kind, actor_id, platform.clock_now(svc.clock))
}

// hold_clear_real is clear_hold's body from C5.2: a compare-and-set on the stored hold,
// audited 'unhold:<kind>', then placement re-runs (on_changed) so waiting work starts.
@(private)
hold_clear_real :: proc(svc: ^Service, owner: domain.User_ID, kind: Hold_Kind) -> (bool, domain.Domain_Error) {
	cleared, err := iface.remote_bridge_clear_hold(svc.repo, owner, HOLD_IDS[kind], .User if kind == .User_Stop else .System, string(owner) if kind == .User_Stop else "", platform.clock_now(svc.clock))
	if err.code != .None || !cleared do return cleared, err
	if svc.on_changed != nil do svc.on_changed(svc.on_changed_ctx)
	return true, {}
}

// hold_admission: the refusal the owner's stored hold gives ('' when none).
hold_admission :: proc(svc: ^Service, owner: domain.User_ID) -> (string, domain.Domain_Error) {
	if svc.repo == nil do return "", {} // no store wired (unit fixtures): nothing can be held
	rec, found, err := iface.remote_bridge_get(svc.repo, owner)
	if err.code != .None || !found do return "", err
	if rec.hold_reason == "" do return "", {}
	kind, ok := hold_from_string(rec.hold_reason)
	if !ok do return ADMISSION_USER_STOP, {} // fail closed on an unknown stored hold
	return hold_admission_reason(kind), {}
}
