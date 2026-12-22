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

Remote_Bridge_Repository :: struct {
	ctx:              rawptr,
	get:              Remote_Bridge_Get_Proc,
	ensure:           Remote_Bridge_Ensure_Proc,
	transition:       Remote_Bridge_Transition_Proc,
	list_transitions: Remote_Bridge_List_Transitions_Proc,
	allowed:          Remote_Bridge_Allowed_Proc,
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
