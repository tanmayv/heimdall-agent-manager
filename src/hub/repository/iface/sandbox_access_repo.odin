package iface

import domain "odin_test:hub/domain"

// Remembered boundary_access decisions (sandbox_access_decisions,
// docs/specs/sandboxed-agents.md §5.12). Every read and write is owner-scoped.
// Returned strings are owned by the caller (context.allocator).

// insert stores a new live decision; any live decision for the same
// (owner, project, chain, resource, target_key) is revoked in the same statement.
Sandbox_Access_Insert_Proc :: proc(ctx: rawptr, d: domain.Sandbox_Access_Decision) -> domain.Domain_Error
// lookup returns the newest live decision for exactly that key (chain_id '' = project scope).
Sandbox_Access_Lookup_Proc :: proc(ctx: rawptr, owner: domain.User_ID, project_id, chain_id, resource, target_key: string) -> (domain.Sandbox_Access_Decision, bool, domain.Domain_Error)
// list_by_project returns newest first; revoked rows only when include_revoked.
Sandbox_Access_List_Proc :: proc(ctx: rawptr, owner: domain.User_ID, project_id: string, include_revoked: bool, limit: int) -> ([]domain.Sandbox_Access_Decision, domain.Domain_Error)
// revoke sets revoked_at on the owner's live decision and returns the row; false when
// there is no such decision (unknown, foreign or already revoked).
Sandbox_Access_Revoke_Proc :: proc(ctx: rawptr, owner: domain.User_ID, decision_id, revoked_at: string) -> (domain.Sandbox_Access_Decision, bool, domain.Domain_Error)

Sandbox_Access_Repository :: struct {
	ctx:             rawptr,
	insert:          Sandbox_Access_Insert_Proc,
	lookup:          Sandbox_Access_Lookup_Proc,
	list_by_project: Sandbox_Access_List_Proc,
	revoke:          Sandbox_Access_Revoke_Proc,
}

@(private = "file")
sandbox_access_unconfigured :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "sandbox access repository is not configured")
}

sandbox_access_insert :: proc(repo: ^Sandbox_Access_Repository, d: domain.Sandbox_Access_Decision) -> domain.Domain_Error {
	if repo == nil || repo.insert == nil do return sandbox_access_unconfigured()
	return repo.insert(repo.ctx, d)
}

sandbox_access_lookup :: proc(repo: ^Sandbox_Access_Repository, owner: domain.User_ID, project_id, chain_id, resource, target_key: string) -> (domain.Sandbox_Access_Decision, bool, domain.Domain_Error) {
	if repo == nil || repo.lookup == nil do return {}, false, sandbox_access_unconfigured()
	return repo.lookup(repo.ctx, owner, project_id, chain_id, resource, target_key)
}

sandbox_access_list_by_project :: proc(repo: ^Sandbox_Access_Repository, owner: domain.User_ID, project_id: string, include_revoked: bool, limit: int) -> ([]domain.Sandbox_Access_Decision, domain.Domain_Error) {
	if repo == nil || repo.list_by_project == nil do return nil, sandbox_access_unconfigured()
	return repo.list_by_project(repo.ctx, owner, project_id, include_revoked, limit)
}

sandbox_access_revoke :: proc(repo: ^Sandbox_Access_Repository, owner: domain.User_ID, decision_id, revoked_at: string) -> (domain.Sandbox_Access_Decision, bool, domain.Domain_Error) {
	if repo == nil || repo.revoke == nil do return {}, false, sandbox_access_unconfigured()
	return repo.revoke(repo.ctx, owner, decision_id, revoked_at)
}
