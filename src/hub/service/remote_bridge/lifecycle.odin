// Lifecycle wiring (C1.3, plan docs/plans/c1-remote-bridge-increments.md rev 3): the
// hooks the hub's existing paths call. Every move goes through transition(), so it is
// allowed-table checked, compare-and-set and audited. Liveness stays in bridges.status;
// these hooks only follow the same hello / disconnect events that set it.
//
// All hooks are no-ops for local bridges: they act only when the owner's record names
// the same bridge_id.
package remote_bridge

import "core:fmt"
import "core:sync"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// is_active: the states in which the remote bridge exists and may unlock (vault-wrap),
// be placed and be started. Not disabled, not needs_reenroll.
is_active :: proc(s: domain.Remote_Bridge_State) -> bool {
	#partial switch s {
	case .Sleeping, .Starting, .Connected, .Draining:
		return true
	}
	return false
}

// record_for_bridge returns the record naming bridge_id (false: not a remote bridge).
record_for_bridge :: proc(svc: ^Service, bridge_id: string) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	return iface.remote_bridge_find_by_bridge(svc.repo, bridge_id)
}

// on_enrolled runs after a remote bridge's enrolment or attach COMMITTED: bridges.kind
// becomes 'remote' and the record moves disabled|needs_reenroll -> sleeping naming
// bridge_id. An already-active record for the same bridge is left alone (a retried
// commit); an active record for ANOTHER bridge is refused (one remote bridge per user).
on_enrolled :: proc(svc: ^Service, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error {
	if bridge_id == "" do return domain.domain_error(.Validation_Failed, "bridge_id is required")
	cur, err := get(svc, owner)
	if err.code != .None do return err
	if is_active(cur.state) && cur.bridge_id != bridge_id {
		return domain.domain_error(.Conflict, "this account already has an active remote bridge")
	}
	// The kind is set only once this bridge is the one the record names (or will).
	set, kerr := iface.remote_bridge_set_bridge_kind(svc.repo, owner, bridge_id, true)
	if kerr.code != .None do return kerr
	if !set do return domain.domain_error(.Not_Found, "no such bridge for this owner")
	if is_active(cur.state) do return {}
	_, terr := transition(svc, Transition_Request{
		owner = owner, to = .Sleeping, reason = "enrolled", actor_kind = .System, bridge_id = bridge_id,
		expected_version = cur.state_version,
	})
	return terr
}

Live_Check :: proc(ctx: rawptr, bridge_id: string) -> bool

// sync_with_liveness converges the record naming bridge_id with the bridge's CURRENT
// liveness (the runtime registry), whatever event prompted the call:
//   live      and sleeping|starting  -> connected
//   not live  and connected|draining -> sleeping
// It is called after every admitted hello and every guarded disconnect, and by the
// reaper. Because it reads liveness at the time it runs (under sync_mu), the order in
// which hooks of interleaved connections run does not matter: the last sync after the
// last registry change wins, and the reaper heals anything a crash skipped.
// Disabled and needs_reenroll records are never touched.
sync_with_liveness :: proc(svc: ^Service, bridge_id: string, reason: string) -> domain.Domain_Error {
	if svc.live == nil || bridge_id == "" do return {}
	sync.mutex_lock(&svc.sync_mu)
	defer sync.mutex_unlock(&svc.sync_mu)
	cur, found, err := record_for_bridge(svc, bridge_id)
	if err.code != .None || !found do return err
	live := svc.live(svc.live_ctx, bridge_id)
	to := cur.state
	actor := domain.Remote_Bridge_Actor_Kind.Bridge
	#partial switch cur.state {
	case .Sleeping, .Starting:
		if live do to = .Connected
	case .Connected, .Draining:
		if !live do to = .Sleeping
	}
	if to == cur.state do return {}
	if reason == "reconcile" do actor = .System
	// Quiet: hello and disconnect re-run placement on their own paths (taskv2
	// on_bridge_hello / bridge_offline_publish); reconcile_all notifies once after
	// sync_mu is released.
	_, terr := transition(svc, Transition_Request{
		owner = cur.owner_user_id, to = to, reason = reason, actor_kind = actor, actor_id = bridge_id,
		expected_version = cur.state_version, quiet = true,
	})
	return terr
}

// on_hello: an admitted hello committed. Converges with liveness.
on_hello :: proc(svc: ^Service, bridge_id: string) -> domain.Domain_Error {
	return sync_with_liveness(svc, bridge_id, "hello")
}

// on_disconnect: a guarded disconnect committed. Converges with liveness.
on_disconnect :: proc(svc: ^Service, bridge_id: string) -> domain.Domain_Error {
	return sync_with_liveness(svc, bridge_id, "disconnect")
}

// reconcile_all converges every active record with liveness (reaper: at startup and
// on every sweep). Returns how many moved.
reconcile_all :: proc(svc: ^Service) -> (int, domain.Domain_Error) {
	rows, err := iface.remote_bridge_list_in_states(svc.repo, []domain.Remote_Bridge_State{.Sleeping, .Starting, .Connected, .Draining})
	if err.code != .None do return 0, err
	moved := 0
	for r in rows {
		if r.bridge_id == "" do continue
		before := r.state
		if serr := sync_with_liveness(svc, r.bridge_id, "reconcile"); serr.code != .None do continue
		expire_start(svc, r.bridge_id)
		after, found, _ := record_for_bridge(svc, r.bridge_id)
		if found && after.state != before do moved += 1
	}
	if moved > 0 && svc.on_changed != nil do svc.on_changed(svc.on_changed_ctx)
	return moved, {}
}

// expire_start moves a starting record back to sleeping (last_error start_timeout) when
// no kick is in flight for it, it has no live connection, and it has been starting for
// longer than REMOTE_START_TIMEOUT (C7a). After a hub restart the in-flight set is
// empty, so a start the old process never finished is moved back here.
@(private = "file")
expire_start :: proc(svc: ^Service, bridge_id: string) {
	sync.mutex_lock(&svc.sync_mu)
	defer sync.mutex_unlock(&svc.sync_mu)
	cur, found, err := record_for_bridge(svc, bridge_id)
	if err.code != .None || !found || !start_deadline_passed(svc, cur) do return
	if svc.live != nil && svc.live(svc.live_ctx, bridge_id) do return
	_, _ = transition(svc, Transition_Request{
		owner = cur.owner_user_id, to = .Sleeping, reason = START_FAILURE_TIMEOUT, actor_kind = .System,
		actor_id = bridge_id, last_error = START_FAILURE_TIMEOUT, expected_version = cur.state_version, quiet = true,
	})
}

// mark_needs_reenroll moves the record naming bridge_id to needs_reenroll from any
// active state (a disabled record stays disabled).
mark_needs_reenroll :: proc(svc: ^Service, bridge_id, reason: string) -> domain.Domain_Error {
	cur, found, err := record_for_bridge(svc, bridge_id)
	if err.code != .None || !found do return err
	if !is_active(cur.state) do return {}
	_, terr := transition(svc, Transition_Request{
		owner = cur.owner_user_id, to = .Needs_Reenroll, reason = reason, actor_kind = .System, actor_id = bridge_id,
		expected_version = cur.state_version,
	})
	return terr
}

// on_family_revoked: a refresh found family_id revoked (theft detection, or a replayed
// token of a revoked family). A family superseded by a re-enrolment (the bridge holds
// another live family) is ignored: a stale old container must not undo the re-enrolment.
on_family_revoked :: proc(svc: ^Service, bridge_id, family_id: string) -> domain.Domain_Error {
	cur, found, err := record_for_bridge(svc, bridge_id)
	if err.code != .None || !found || !is_active(cur.state) do return err
	other, oerr := iface.remote_bridge_other_live_family(svc.repo, bridge_id, family_id)
	if oerr.code != .None do return oerr
	if other do return {}
	return mark_needs_reenroll(svc, bridge_id, "token_family_revoked")
}

// on_state_undecryptable: the service transition for an authenticated report that the
// bridge's state does not decrypt (report.odin authenticates it, C3.2). reason is the
// audited reason: one of the fixed REPORT_REASONS words, never caller text.
on_state_undecryptable :: proc(svc: ^Service, bridge_id: string, reason := REPORT_REASON_STATE_UNDECRYPTABLE) -> domain.Domain_Error {
	return mark_needs_reenroll(svc, bridge_id, reason)
}

// unlock_allowed: GET /api/v1/bridge/self/vault-wrap releases to a REMOTE bridge only
// when the owner's record names it in an active state. Whether a bridge is remote is
// decided from the bridge itself (bridges.kind or its vault identity kind), never from
// the record, so a remote bridge the record does not name is refused.
unlock_allowed :: proc(svc: ^Service, owner: domain.User_ID, bridge_id: string) -> (bool, domain.Domain_Error) {
	cur, found, err := iface.remote_bridge_get(svc.repo, owner)
	if err.code != .None || !found do return false, err
	return cur.bridge_id == bridge_id && bridge_id != "" && is_active(cur.state), {}
}

// is_remote_bridge decides from the bridge itself: bridges.kind = 'remote', or a vault
// identity of kind remote_bridge (identity_kind, from the caller; covers an enrolment
// whose lifecycle update failed before the kind was written).
is_remote_bridge :: proc(svc: ^Service, bridge_id, identity_kind: string) -> (bool, domain.Domain_Error) {
	if identity_kind == "remote_bridge" do return true, {}
	kind, found, err := iface.remote_bridge_bridge_kind(svc.repo, bridge_id)
	if err.code != .None do return false, err
	return found && kind == "remote", {}
}

// Disable_Deps are the hub actions disable needs from other services (seams; this
// package must not import them).
Disable_Deps :: struct {
	ctx:              rawptr,
	// Revoke every token family of the bridge and close its socket. Keeps the row.
	revoke_tokens:    proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error,
	// Retire the bridge's vault identities (deletes the hub half, C11.4).
	retire_identity:  proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error,
}

// disable switches the owner's remote bridge off. If the Worker destroy fails, nothing
// here retries it: the container is cut off (tokens revoked, unlock refused) and the
// Worker's own HUB_SILENCE_LIMIT backstop stops it once the hub stops polling it (C2);
// C5's monitoring owns retrying destroy for disabled records with last_error set. Order: the Worker destroys the
// container (best effort: a Worker outage must not keep the bridge enabled); the record
// moves to disabled with the destroy outcome in its audited reason and last_error, so
// unlock and placement refuse from here on; then the token families are revoked and
// the vault identity retired (hub half deleted). The bridges row is KEPT, so re-enable
// is an attach to the same bridge_id. A repeat on a disabled record redoes the destroy
// and the revocations (all idempotent) without a new transition. An Enable ceremony
// in progress (C6.1 marker) is ended too, also on an already-disabled record with no
// bridge (a first enrolment): marker cleared, container destroyed.
disable :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, deps: Disable_Deps, actor_id: string) -> domain.Domain_Error {
	cur, err := get(svc, owner)
	if err.code != .None do return err
	reason := "disabled; worker_destroy=ok"
	last_error := ""
	// An Enable ceremony in progress (C6.1 marker; on a first enrolment the record is
	// already disabled and names no bridge): end it. The marker is cleared FIRST, by
	// compare-and-set on its nonce, so the approval commit (which requires an
	// unexpired marker) is refused from here on; then the container the browser had
	// the Worker start is destroyed below. A transition also clears the marker.
	if cur.enrol_nonce != "" {
		if _, cerr := iface.remote_bridge_clear_enrol_marker(svc.repo, owner, cur.enrol_nonce); cerr.code != .None do return cerr
	}
	if cur.bridge_id != "" || cur.state != .Disabled || cur.enrol_nonce != "" {
		_, wres := worker_destroy(worker, string(owner))
		if wres.err != .None {
			reason = fmt.tprintf("disabled; worker_destroy=failed:%v", wres.err)
			last_error = wres.message // never carries the key (worker_client)
		}
	}
	// A concurrent hello/disconnect can move state_version between the read and the
	// transition; re-read and retry so it can never keep the bridge enabled.
	for attempt := 0; cur.state != .Disabled; attempt += 1 {
		_, terr := transition(svc, Transition_Request{
			owner = owner, to = .Disabled, reason = reason, actor_kind = .User, actor_id = actor_id,
			last_error = last_error, expected_version = cur.state_version,
		})
		if terr.code == .None do break
		if terr.code != .Conflict || attempt >= 4 do return terr
		cur, err = get(svc, owner)
		if err.code != .None do return err
	}
	if cur.bridge_id == "" do return {}
	if deps.revoke_tokens != nil {
		if rerr := deps.revoke_tokens(deps.ctx, owner, cur.bridge_id); rerr.code != .None do return rerr
	}
	if deps.retire_identity != nil {
		if rerr := deps.retire_identity(deps.ctx, owner, cur.bridge_id); rerr.code != .None do return rerr
	}
	return {}
}
