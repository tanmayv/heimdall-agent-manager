package iface

import domain "odin_test:hub/domain"

// Remote bridge lifecycle persistence (migration 395). Every write is one statement:
// create inserts the 'disabled' row (idempotent), transition is a compare-and-set
// UPDATE whose audit row a trigger writes. Returned strings are context.allocator.

Remote_Bridge_Get_Proc :: proc(ctx: rawptr, owner: domain.User_ID) -> (domain.Remote_Bridge, bool, domain.Domain_Error)
// ensure creates the owner's row as 'disabled' when absent and returns the row.
Remote_Bridge_Ensure_Proc :: proc(ctx: rawptr, owner: domain.User_ID, now: string) -> (domain.Remote_Bridge, domain.Domain_Error)
// transition applies one change; false (no error) when the state or version moved
// underneath (a Conflict for the caller to re-read). A transition the allowed table
// refuses is a Validation_Failed error and writes nothing.
Remote_Bridge_Transition_Proc :: proc(ctx: rawptr, change: domain.Remote_Bridge_Change) -> (domain.Remote_Bridge, bool, domain.Domain_Error)
Remote_Bridge_List_Transitions_Proc :: proc(ctx: rawptr, owner: domain.User_ID, limit: int) -> ([]domain.Remote_Bridge_Transition, domain.Domain_Error)
// allowed_transitions reads the SQL allowed table (for the parity test).
Remote_Bridge_Allowed_Proc :: proc(ctx: rawptr) -> ([][2]string, domain.Domain_Error)

// find_by_bridge returns the record that names this bridge id (false when none).
Remote_Bridge_Find_By_Bridge_Proc :: proc(ctx: rawptr, bridge_id: string) -> (domain.Remote_Bridge, bool, domain.Domain_Error)
// list_in_states returns every record in one of the given states (startup reconcile).
Remote_Bridge_List_In_States_Proc :: proc(ctx: rawptr, states: []domain.Remote_Bridge_State) -> ([]domain.Remote_Bridge, domain.Domain_Error)
// set_bridge_kind writes bridges.kind (migration 395) for the owner's bridge; false
// when no such bridge row exists.
Remote_Bridge_Set_Kind_Proc :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string, remote: bool) -> (bool, domain.Domain_Error)

// other_live_family reports whether the bridge holds an unrevoked token family other
// than family_id (then family_id was superseded, e.g. by a re-enrolment attach).
Remote_Bridge_Other_Live_Family_Proc :: proc(ctx: rawptr, bridge_id, family_id: string) -> (bool, domain.Domain_Error)

// bridge_kind reads bridges.kind ('local' or 'remote'); false when no such bridge.
Remote_Bridge_Kind_Proc :: proc(ctx: rawptr, bridge_id: string) -> (string, bool, domain.Domain_Error)

// set_start stores a start id and boot verifier (migration 397) under the answer's
// guard (domain.Remote_Bridge_Start_Guard); false (no error) when the guard no longer
// holds. Never bumps state_version or updated_at. Clearing happens in transition:
// a move to disabled or needs_reenroll clears both columns in the same statement.
Remote_Bridge_Set_Start_Proc :: proc(ctx: rawptr, answer: domain.Remote_Bridge_Start_Answer) -> (bool, domain.Domain_Error)

// set_enrol_marker records the Enable ceremony's marker (migration 402, C6.1) when the
// record is still disabled or needs_reenroll at expected_version; false (no error)
// when it moved. Never bumps state_version or updated_at. Every transition clears it.
Remote_Bridge_Set_Enrol_Marker_Proc :: proc(ctx: rawptr, owner: domain.User_ID, nonce, expires_at: string, expected_version: i64) -> (bool, domain.Domain_Error)

// clear_enrol_marker clears the marker only while it still holds nonce (compare-and-set);
// false (no error) when it moved on or was already clear. No transition, no version bump.
Remote_Bridge_Clear_Enrol_Marker_Proc :: proc(ctx: rawptr, owner: domain.User_ID, nonce: string) -> (bool, domain.Domain_Error)

Remote_Bridge_Repository :: struct {
	ctx:              rawptr,
	get:              Remote_Bridge_Get_Proc,
	ensure:           Remote_Bridge_Ensure_Proc,
	transition:       Remote_Bridge_Transition_Proc,
	list_transitions: Remote_Bridge_List_Transitions_Proc,
	allowed:          Remote_Bridge_Allowed_Proc,
	find_by_bridge:   Remote_Bridge_Find_By_Bridge_Proc,
	list_in_states:   Remote_Bridge_List_In_States_Proc,
	set_bridge_kind:  Remote_Bridge_Set_Kind_Proc,
	other_live_family: Remote_Bridge_Other_Live_Family_Proc,
	bridge_kind:       Remote_Bridge_Kind_Proc,
	set_start:         Remote_Bridge_Set_Start_Proc,
	set_enrol_marker:  Remote_Bridge_Set_Enrol_Marker_Proc,
	clear_enrol_marker: Remote_Bridge_Clear_Enrol_Marker_Proc,
}

remote_bridge_bridge_kind :: proc(repo: ^Remote_Bridge_Repository, bridge_id: string) -> (string, bool, domain.Domain_Error) {
	if repo == nil || repo.bridge_kind == nil do return "", false, remote_bridge_unconfigured()
	return repo.bridge_kind(repo.ctx, bridge_id)
}

@(private = "file")
remote_bridge_unconfigured :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "remote bridge repository is not configured")
}

remote_bridge_get :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	if repo == nil || repo.get == nil do return {}, false, remote_bridge_unconfigured()
	return repo.get(repo.ctx, owner)
}

remote_bridge_ensure :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, now: string) -> (domain.Remote_Bridge, domain.Domain_Error) {
	if repo == nil || repo.ensure == nil do return {}, remote_bridge_unconfigured()
	return repo.ensure(repo.ctx, owner, now)
}

remote_bridge_transition :: proc(repo: ^Remote_Bridge_Repository, change: domain.Remote_Bridge_Change) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	if repo == nil || repo.transition == nil do return {}, false, remote_bridge_unconfigured()
	return repo.transition(repo.ctx, change)
}

remote_bridge_list_transitions :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, limit: int) -> ([]domain.Remote_Bridge_Transition, domain.Domain_Error) {
	if repo == nil || repo.list_transitions == nil do return nil, remote_bridge_unconfigured()
	return repo.list_transitions(repo.ctx, owner, limit)
}

remote_bridge_allowed :: proc(repo: ^Remote_Bridge_Repository) -> ([][2]string, domain.Domain_Error) {
	if repo == nil || repo.allowed == nil do return nil, remote_bridge_unconfigured()
	return repo.allowed(repo.ctx)
}

remote_bridge_find_by_bridge :: proc(repo: ^Remote_Bridge_Repository, bridge_id: string) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	if repo == nil || repo.find_by_bridge == nil do return {}, false, remote_bridge_unconfigured()
	return repo.find_by_bridge(repo.ctx, bridge_id)
}

remote_bridge_list_in_states :: proc(repo: ^Remote_Bridge_Repository, states: []domain.Remote_Bridge_State) -> ([]domain.Remote_Bridge, domain.Domain_Error) {
	if repo == nil || repo.list_in_states == nil do return nil, remote_bridge_unconfigured()
	return repo.list_in_states(repo.ctx, states)
}

remote_bridge_set_bridge_kind :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, bridge_id: string, remote: bool) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.set_bridge_kind == nil do return false, remote_bridge_unconfigured()
	return repo.set_bridge_kind(repo.ctx, owner, bridge_id, remote)
}

remote_bridge_other_live_family :: proc(repo: ^Remote_Bridge_Repository, bridge_id, family_id: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.other_live_family == nil do return false, remote_bridge_unconfigured()
	return repo.other_live_family(repo.ctx, bridge_id, family_id)
}

remote_bridge_set_start :: proc(repo: ^Remote_Bridge_Repository, answer: domain.Remote_Bridge_Start_Answer) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.set_start == nil do return false, remote_bridge_unconfigured()
	return repo.set_start(repo.ctx, answer)
}

remote_bridge_set_enrol_marker :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, nonce, expires_at: string, expected_version: i64) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.set_enrol_marker == nil do return false, remote_bridge_unconfigured()
	return repo.set_enrol_marker(repo.ctx, owner, nonce, expires_at, expected_version)
}

remote_bridge_clear_enrol_marker :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, nonce: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.clear_enrol_marker == nil do return false, remote_bridge_unconfigured()
	return repo.clear_enrol_marker(repo.ctx, owner, nonce)
}
