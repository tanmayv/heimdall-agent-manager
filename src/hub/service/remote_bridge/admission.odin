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

import domain "odin_test:hub/domain"

// Admission reasons (a refusal surfaces as the placement reason "remote_<reason>").
ADMISSION_LIMIT_REACHED :: "limit_reached"
ADMISSION_PAUSED :: "paused"
ADMISSION_USER_STOP :: "user_stop"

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
// C4.1: always ok (unless a test check is installed). Never has a side effect.
admission :: proc(svc: ^Service, owner: domain.User_ID) -> (Admission, domain.Domain_Error) {
	if svc != nil && svc.admission_check != nil do return svc.admission_check(svc.admission_ctx, owner), {}
	return {ok = true}, {}
}

// clear_hold clears the owner's hold of kind, answering whether one was cleared.
// Order for an owner UI action is clear-then-admit: the route calls this first, then
// choose_bridge / start_begin / ensure_started(.Now), which call admission.
// C4.1: a no-op (holds are real from C5.2), so it never clears anything and never
// writes.
clear_hold :: proc(svc: ^Service, owner: domain.User_ID, kind: Hold_Kind) -> (bool, domain.Domain_Error) {
	if svc != nil && svc.hold_clear != nil do return svc.hold_clear(svc.hold_clear_ctx, owner, kind), {}
	return false, {}
}

// Hold_Clear replaces clear_hold's no-op body. Tests use it with an Admission_Check to
// stand in for C5.2's holds (an owner UI launch clears user_stop, then is admitted);
// production leaves it nil until C5.2 makes clear_hold real.
Hold_Clear :: proc(ctx: rawptr, owner: domain.User_ID, kind: Hold_Kind) -> bool

with_hold_clear :: proc(svc: ^Service, clear: Hold_Clear, ctx: rawptr) {
	svc.hold_clear = clear
	svc.hold_clear_ctx = ctx
}
