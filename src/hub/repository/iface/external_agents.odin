package iface

import domain "odin_test:hub/domain"

// External_Agent_Repository stores external instances and their conversation
// links (docs/plans/external-agents.md section 5.2). Every read and write is
// owner-scoped; another owner's row answers Not_Found.
External_Agent_Repository :: struct {
	ctx: rawptr,
	// One savepoint: the agent_instances row (external shape), the side row
	// and the first link history row (X3). A second attached instance for the
	// same owner, agent and chain answers Conflict external_already_attached (X4).
	create:       proc(ctx: rawptr, inst: domain.Agent_Instance, ext: domain.Agent_Instance_External, changed_by: string) -> (domain.Agent_Instance_External, domain.Domain_Error),
	get:          proc(ctx: rawptr, owner, instance_id: string) -> (domain.Agent_Instance_External, bool, domain.Domain_Error),
	list_by_chain: proc(ctx: rawptr, owner, chain_id: string) -> ([]domain.Agent_Instance_External, domain.Domain_Error),
	// Revision-checked; writes a link history row in the same savepoint.
	update_link:  proc(ctx: rawptr, owner, instance_id: string, expected_revision: int, label, url, changed_by, now: string) -> (domain.Agent_Instance_External, domain.Domain_Error),
	list_links:   proc(ctx: rawptr, owner, instance_id: string) -> ([]domain.Agent_Instance_External_Link, domain.Domain_Error),
	// last_seen_at only, attached rows only; never changes the revision.
	touch:        proc(ctx: rawptr, owner, instance_id, now: string) -> domain.Domain_Error,
	// attached -> detached (final, X5); revision + 1.
	detach:       proc(ctx: rawptr, owner, instance_id: string, expected_revision: int, reason, now: string) -> (domain.Agent_Instance_External, domain.Domain_Error),
}

external_agent_get :: proc(repo: ^External_Agent_Repository, owner, instance_id: string) -> (domain.Agent_Instance_External, bool, domain.Domain_Error) {
	if repo == nil || repo.get == nil do return {}, false, domain.domain_error(.Internal_Error, "external agent repository is not configured")
	return repo.get(repo.ctx, owner, instance_id)
}
