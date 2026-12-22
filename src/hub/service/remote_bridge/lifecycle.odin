// Lifecycle wiring (C1.3, plan docs/plans/c1-remote-bridge-increments.md rev 3): the
// hooks the hub's existing paths call. Every move goes through transition(), so it is
// allowed-table checked, compare-and-set and audited. Liveness stays in bridges.status;
// these hooks only follow the same hello / disconnect events that set it.
//
// All hooks are no-ops for local bridges: they act only when the owner's record names
// the same bridge_id.
package remote_bridge

import "core:fmt"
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
	set, kerr := iface.remote_bridge_set_bridge_kind(svc.repo, owner, bridge_id, true)
	if kerr.code != .None do return kerr
	if !set do return domain.domain_error(.Not_Found, "no such bridge for this owner")
	cur, err := get(svc, owner)
	if err.code != .None do return err
	if is_active(cur.state) {
		if cur.bridge_id == bridge_id do return {}
		return domain.domain_error(.Conflict, "this account already has an active remote bridge")
	}
	_, terr := transition(svc, Transition_Request{
		owner = owner, to = .Sleeping, reason = "enrolled", actor_kind = .System, bridge_id = bridge_id,
		expected_version = cur.state_version,
	})
	return terr
}

// on_hello: the bridge's hello was admitted. sleeping|starting|draining -> connected.
on_hello :: proc(svc: ^Service, bridge_id: string) -> domain.Domain_Error {
	cur, found, err := record_for_bridge(svc, bridge_id)
	if err.code != .None || !found do return err
	owner := cur.owner_user_id
	#partial switch cur.state {
	case .Sleeping, .Starting, .Draining:
		_, terr := transition(svc, Transition_Request{
			owner = owner, to = .Connected, reason = "hello", actor_kind = .Bridge, actor_id = bridge_id,
			expected_version = cur.state_version,
		})
		return terr
	}
	return {}
}

// on_disconnect: the bridge's CURRENT connection ended (callers pass only disconnects
// that won the connection-generation guard). connected|draining -> sleeping.
on_disconnect :: proc(svc: ^Service, bridge_id: string) -> domain.Domain_Error {
	cur, found, err := record_for_bridge(svc, bridge_id)
	if err.code != .None || !found do return err
	owner := cur.owner_user_id
	#partial switch cur.state {
	case .Connected, .Draining:
		_, terr := transition(svc, Transition_Request{
			owner = owner, to = .Sleeping, reason = "disconnect", actor_kind = .Bridge, actor_id = bridge_id,
			expected_version = cur.state_version,
		})
		return terr
	}
	return {}
}

Live_Check :: proc(ctx: rawptr, bridge_id: string) -> bool

// reconcile_at_startup moves starting|connected|draining records whose bridge has no
// live connection to sleeping (system). Returns how many moved.
reconcile_at_startup :: proc(svc: ^Service, live: Live_Check, live_ctx: rawptr) -> (int, domain.Domain_Error) {
	rows, err := iface.remote_bridge_list_in_states(svc.repo, []domain.Remote_Bridge_State{.Starting, .Connected, .Draining})
	if err.code != .None do return 0, err
	moved := 0
	for r in rows {
		if r.bridge_id != "" && live != nil && live(live_ctx, r.bridge_id) do continue
		_, terr := transition(svc, Transition_Request{
			owner = r.owner_user_id, to = .Sleeping, reason = "startup_reconcile", actor_kind = .System,
			expected_version = r.state_version,
		})
		if terr.code == .None do moved += 1
	}
	return moved, {}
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
// bridge's state does not decrypt. Its endpoint and authentication are C3.
on_state_undecryptable :: proc(svc: ^Service, bridge_id: string) -> domain.Domain_Error {
	return mark_needs_reenroll(svc, bridge_id, "state_undecryptable")
}

// unlock_allowed: GET /api/v1/bridge/self/vault-wrap releases only to the bridge the
// owner's record names, in an active state.
unlock_allowed :: proc(svc: ^Service, owner: domain.User_ID, bridge_id: string) -> (bool, domain.Domain_Error) {
	cur, found, err := iface.remote_bridge_get(svc.repo, owner)
	if err.code != .None || !found do return false, err
	return cur.bridge_id == bridge_id && bridge_id != "" && is_active(cur.state), {}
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

// disable switches the owner's remote bridge off. Order: the Worker destroys the
// container (best effort: a Worker outage must not keep the bridge enabled); the record
// moves to disabled with the destroy outcome in its audited reason and last_error, so
// unlock and placement refuse from here on; then the token families are revoked and
// the vault identity retired (hub half deleted). The bridges row is KEPT, so re-enable
// is an attach to the same bridge_id. A repeat on a disabled record redoes the destroy
// and the revocations (all idempotent) without a new transition.
disable :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, deps: Disable_Deps, actor_id: string) -> domain.Domain_Error {
	cur, err := get(svc, owner)
	if err.code != .None do return err
	reason := "disabled; worker_destroy=ok"
	last_error := ""
	if cur.bridge_id != "" || cur.state != .Disabled {
		_, wres := worker_destroy(worker, string(owner))
		if wres.err != .None {
			reason = fmt.tprintf("disabled; worker_destroy=failed:%v", wres.err)
			last_error = wres.message // never carries the key (worker_client)
		}
	}
	if cur.state != .Disabled {
		_, terr := transition(svc, Transition_Request{
			owner = owner, to = .Disabled, reason = reason, actor_kind = .User, actor_id = actor_id,
			last_error = last_error, expected_version = cur.state_version,
		})
		if terr.code != .None do return terr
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
