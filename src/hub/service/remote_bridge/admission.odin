// Admission and holds (shared rules docs/plans/cloud-shared-rules.md §2-§3; C4 plan
// rev 3 §3.1). admission is the single check every NEW remote placement consults,
// whatever the record's state: ensure_started calls it first, and C4's choose_bridge,
// the placement preview, start_begin and the matcher grant path call it too. Running
// work is never affected: stopping it is a drain (C5.2), not a refusal.
//
// C4.1 ships the hook allowing everything and clear_hold as a no-op. C5.1 adds
// remote_bridges.hold_reason; C5.2 makes clear_hold and the hold check real; C5.3 adds the usage limit and C5.4
// the operator pause. Callers are written against this contract now, so C5 changes
// only this file.
package remote_bridge

import "core:encoding/json"
import domain "odin_test:hub/domain"

// Admission reasons (a refusal surfaces as the placement reason "remote_<reason>").
ADMISSION_LIMIT_REACHED :: "limit_reached"
ADMISSION_PAUSED :: "paused"
ADMISSION_USER_STOP :: "user_stop"
// The owner's plan does not include the cloud bridge (the cloud_bridge_enabled
// entitlement: Hobbyist, not free). Derived live from the entitlement, never stored:
// a downgrade keeps the record and its state but admits nothing; re-subscribing
// admits again with nothing to clear. No automatic path can lift it.
ADMISSION_PLAN_REQUIRED :: "plan_required"
// The entitlement's name in plan-limit details (domain.plan_limit_error).
ENTITLEMENT_CLOUD_BRIDGE :: "cloud_bridge_enabled"

Admission :: struct {
	ok:     bool,
	reason: string, // one of the ADMISSION_* constants when !ok
}

// Hold_Kind names a hold on the owner's record (shared rules §2): user_stop (cleared
// only by an owner browser-session action), limit, paused.
Hold_Kind :: enum u8 {
	User_Stop,
	Limit,
	Paused,
}

// Admission_Check replaces the default answer. Tests use it to drive a refusal before
// C5 exists; production leaves it nil until C5.2 and C5.3 fill admission's body.
Admission_Check :: proc(ctx: rawptr, owner: domain.User_ID) -> Admission

with_admission_check :: proc(svc: ^Service, check: Admission_Check, ctx: rawptr) {
	svc.admission_check = check
	svc.admission_ctx = ctx
}

// admission answers whether NEW work may be placed on the owner's remote bridge.
// C5.2: refused while the owner's record holds a hold; C5.3: while the month's usage
// is at the limit (then a test check, if one is installed). Never has a side effect.
admission :: proc(svc: ^Service, owner: domain.User_ID) -> (Admission, domain.Domain_Error) {
	allowed, perr := plan_allows(svc, owner)
	if perr.code != .None do return {}, perr
	if !allowed do return {ok = false, reason = ADMISSION_PLAN_REQUIRED}, {}
	if svc == nil do return {ok = true}, {}
	// C5.4: the kill switch, operator-wide or this account (a failed read fails closed).
	paused, perr2 := pause_admission(svc, owner)
	if perr2.code != .None do return {}, perr2
	if paused != "" do return {ok = false, reason = paused}, {}
	// C5.2: a stored hold (user_stop, limit, paused) refuses every new start.
	held, herr := hold_admission(svc, owner)
	if herr.code != .None do return {}, herr
	if held != "" do return {ok = false, reason = held}, {}
	// C5.3: the month's usage at monthly_hour_limit refuses new work (limits.odin).
	limited, lerr := limit_admission(svc, owner)
	if lerr.code != .None do return {}, lerr
	if limited != "" do return {ok = false, reason = limited}, {}
	if svc.admission_check != nil do return svc.admission_check(svc.admission_ctx, owner), {}
	return {ok = true}, {}
}

// plan_allows answers whether the owner's effective plan includes the cloud bridge.
// Without an entitlement source (self-hosted hubs without plan limits, isolated
// tests) every owner is allowed. A failed read fails closed with its error.
plan_allows :: proc(svc: ^Service, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	if svc == nil do return true, {}
	ents, err := domain.lookup_entitlements(svc.entitlements, string(owner))
	if err.code != .None do return false, err
	return ents.cloud_bridge_enabled, {}
}

// plan_refusal is the refusal for an owner whose plan lacks the cloud bridge: the
// account-wide plan-limit shape (402, details.limit and the plan label, so the
// UI's upgrade prompt applies), with details.reason and cause = plan_required like
// every other Enable refusal.
plan_refusal :: proc(svc: ^Service, owner: domain.User_ID) -> domain.Domain_Error {
	source: domain.Entitlement_Lookup
	if svc != nil do source = svc.entitlements
	e := domain.entitlement_limit_error(source, string(owner), ENTITLEMENT_CLOUD_BRIDGE, 0, 0)
	e.message = "the cloud bridge is part of the Hobbyist plan; upgrade to use it"
	e.details_json = plan_refusal_details(e.details_json)
	e.cause = ADMISSION_PLAN_REQUIRED
	return e
}

// The plan-limit details with reason added (temp arena, like other domain errors).
@(private = "file")
plan_refusal_details :: proc(plan_details: string) -> string {
	Details :: struct {limit: string, allowed: int, current: int, plan_label: string, upgrade_path: string, reason: string}
	d: Details
	_ = json.unmarshal_string(plan_details, &d, allocator = context.temp_allocator)
	d.limit, d.reason = ENTITLEMENT_CLOUD_BRIDGE, ADMISSION_PLAN_REQUIRED
	if d.upgrade_path == "" do d.upgrade_path = "/settings/account"
	encoded, _ := json.marshal(d, allocator = context.temp_allocator)
	return string(encoded)
}

// clear_hold clears the owner's hold of kind, answering whether one was cleared.
// Order for an owner UI action is clear-then-admit: the route calls this first, then
// choose_bridge / start_begin / ensure_started(.Now), which call admission.
// C5.2: a compare-and-set on the stored hold, audited, then on_changed re-runs
// placement (drain.odin hold_clear_real).
clear_hold :: proc(svc: ^Service, owner: domain.User_ID, kind: Hold_Kind) -> (bool, domain.Domain_Error) {
	if svc == nil do return false, {}
	if svc.hold_clear != nil do return svc.hold_clear(svc.hold_clear_ctx, owner, kind), {}
	return hold_clear_real(svc, owner, kind)
}

// Hold_Clear replaces clear_hold's no-op body. Tests use it with an Admission_Check to
// stand in for C5.2's holds (an owner UI launch clears user_stop, then is admitted);
// production leaves it nil (clear_hold is real from C5.2).
Hold_Clear :: proc(ctx: rawptr, owner: domain.User_ID, kind: Hold_Kind) -> bool

with_hold_clear :: proc(svc: ^Service, clear: Hold_Clear, ctx: rawptr) {
	svc.hold_clear = clear
	svc.hold_clear_ctx = ctx
}
