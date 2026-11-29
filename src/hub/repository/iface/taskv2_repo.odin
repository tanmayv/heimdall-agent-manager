package iface

import domain "odin_test:hub/domain"

// Task System v2 repository surface. These procs are fields of
// Taskchain_Repository (one vtable, one sqlite connection) so a unit of work
// covers the legacy task/chain rows and the engine rows alike.

Task_Chain_List_Published_Active_Proc :: proc(ctx: rawptr) -> ([]domain.Task_Chain, domain.Domain_Error)
Task_List_By_State_Proc :: proc(ctx: rawptr, state: domain.Task_State) -> ([]domain.Task, domain.Domain_Error)
// Done tasks whose latest completion has no merge outcome (tasks.merge_pending).
Task_List_Merge_Pending_Done_Proc :: proc(ctx: rawptr) -> ([]domain.Task, domain.Domain_Error)
// Take_Boot_Regate_Proc consumes the one-shot "re-evaluate every in-review
// gate at boot" marker a gate-affecting migration leaves; true when it was set.
Take_Boot_Regate_Proc :: proc(ctx: rawptr) -> (bool, domain.Domain_Error)
// SCHED-0a one-shot mapping (migration 259): take the marker, read and clear the
// fleet role snapshot, and collapse a task attempt's agent verdicts to one row
// per agent under domain.SCHED0_REVIEW_ROLE (its review leases move with them).
Take_Sched0_Migration_Proc :: proc(ctx: rawptr) -> (bool, domain.Domain_Error)
Sched0_Fleet_Roles_List_Proc :: proc(ctx: rawptr) -> ([]domain.Sched0_Fleet_Roles, domain.Domain_Error)
Sched0_Fleet_Roles_Clear_Proc :: proc(ctx: rawptr) -> domain.Domain_Error
Sched0_Normalize_Reviews_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, attempt_no: int) -> (int, domain.Domain_Error)
// Owner_Legacy_Frozen_Chains_Proc lists the chains whose hub copy the owner
// legacy source fences made read-only (owner_legacy_migrations.state 'frozen'
// or 'imported'). Empty on a database without the fences.
Owner_Legacy_Frozen_Chains_Proc :: proc(ctx: rawptr) -> ([]domain.Task_Chain_ID, domain.Domain_Error)

Task_Event_Append_Proc :: proc(ctx: rawptr, event: domain.Task_Event) -> (domain.Task_Event, bool, domain.Domain_Error)
Task_Event_Latest_ID_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> (i64, domain.Domain_Error)
Task_Event_List_By_Task_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Event, domain.Domain_Error)
// Task_Event_List_By_Chain_Proc lists the chain's FOLD events (every kind but
// `comment`), ascending event_id: the one batched read after_chain_change
// refolds from. Comment history stays on list_events_by_task.
Task_Event_List_By_Chain_Proc :: proc(ctx: rawptr, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Event, domain.Domain_Error)
// Task_Event_List_Ownership_Stops_Proc lists the owner's ownership_stop_requested/
// ownership_stop_confirmed events (ascending event_id) for tasks of the owner's
// chains: the one read bridge hello and stop confirmation fold pending fences from,
// instead of every event of every task once per instance.
Task_Event_List_Ownership_Stops_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID) -> ([]domain.Task_Event, domain.Domain_Error)

Task_Attempt_Save_Proc :: proc(ctx: rawptr, attempt: domain.Task_Attempt) -> (domain.Task_Attempt, bool, domain.Domain_Error)
Task_Latest_Attempt_Holder_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, owner: domain.User_ID) -> (string, domain.Domain_Error)
Task_Attempt_List_By_Task_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Attempt, domain.Domain_Error)

Task_Attempt_Facet_Save_Proc :: proc(ctx: rawptr, facet: domain.Task_Attempt_Facet) -> (bool, domain.Domain_Error)
Task_Attempt_Facet_Get_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, owner: domain.User_ID, attempt_no: int, kind: string) -> (domain.Task_Attempt_Facet, bool, domain.Domain_Error)
Task_Attempt_Facet_List_By_Task_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Attempt_Facet, domain.Domain_Error)
// The handoff and vcs facets of every task of one chain, in one read (the
// mechanical chain summary).
Task_Attempt_Facet_List_Summary_By_Chain_Proc :: proc(ctx: rawptr, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Attempt_Facet, domain.Domain_Error)

Task_Lease_Save_Proc :: proc(ctx: rawptr, lease: domain.Task_Lease) -> (domain.Task_Lease, bool, domain.Domain_Error)
Task_Lease_Get_Proc :: proc(ctx: rawptr, lease_id: string) -> (domain.Task_Lease, bool, domain.Domain_Error)
Task_Lease_Get_By_Holder_Proc :: proc(ctx: rawptr, holder_instance_id: string) -> (domain.Task_Lease, bool, domain.Domain_Error)
Task_Lease_List_By_Task_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID) -> ([]domain.Task_Lease, domain.Domain_Error)
Task_Lease_List_By_Chain_Proc :: proc(ctx: rawptr, chain_id: domain.Task_Chain_ID) -> ([]domain.Task_Lease, domain.Domain_Error)
Task_Lease_List_All_Proc :: proc(ctx: rawptr) -> ([]domain.Task_Lease, domain.Domain_Error)
Task_Lease_Delete_Proc :: proc(ctx: rawptr, lease_id: string) -> (bool, domain.Domain_Error)

// `lease next` lookups (spec SCHED 10.1, REQ-SCHED-38): bounded by the
// caller's own work, served by the SCHED-0a projections, never a chain scan.
// Task_List_Owed_Reviews_Proc: in-review, non-gate tasks of the chain that list
// `agent_id` as a reviewer (task_reviewers), on whose current attempt the agent
// has posted no agent verdict and whose current attempt it did not author;
// priority, then ready_since (empty last), created_at, task_id; at most `limit`.
Task_List_Owed_Reviews_Proc :: proc(ctx: rawptr, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID, agent_id: string, limit: int) -> ([]domain.Task, domain.Domain_Error)
// Task_List_Assigned_Ready_Proc: ready, non-gate tasks of the chain whose
// assignee is `agent_id` (idx_tasks_chain_assignee_state); rework (attempt_no > 0)
// first, then priority, ready_since (empty last), created_at, task_id; at most `limit`.
Task_List_Assigned_Ready_Proc :: proc(ctx: rawptr, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID, agent_id: string, limit: int) -> ([]domain.Task, domain.Domain_Error)
// Task_Dependency_List_By_Task_Proc: the legacy depends_on edges of ONE dependent task.
Task_Dependency_List_By_Task_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Dependency, domain.Domain_Error)

Task_Review_Save_Proc :: proc(ctx: rawptr, review: domain.Task_Review) -> (domain.Task_Review, bool, domain.Domain_Error)
Task_Review_List_By_Attempt_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, owner: domain.User_ID, attempt: int) -> ([]domain.Task_Review, domain.Domain_Error)
Task_Review_List_By_Task_Proc :: proc(ctx: rawptr, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Review, domain.Domain_Error)

Chain_Summary_Get_Proc :: proc(ctx: rawptr, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID) -> (domain.Chain_Summary, bool, domain.Domain_Error)
Chain_Summary_Save_Proc :: proc(ctx: rawptr, summary: domain.Chain_Summary) -> (domain.Chain_Summary, bool, domain.Domain_Error)

Workflow_Definition_Save_Proc :: proc(ctx: rawptr, def: domain.Workflow_Definition) -> (domain.Workflow_Definition, bool, domain.Domain_Error)
Workflow_Definition_Get_Proc :: proc(ctx: rawptr, def_id: string, owner_user_id: domain.User_ID) -> (domain.Workflow_Definition, bool, domain.Domain_Error)
Workflow_Definition_List_By_Owner_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID) -> ([]domain.Workflow_Definition, domain.Domain_Error)

@(private = "file")
NOT_CONFIGURED :: "taskchain repository is not configured"

taskchain_list_published_active_chains :: proc(repo: ^Taskchain_Repository) -> ([]domain.Task_Chain, domain.Domain_Error) {
	if repo == nil || repo.list_published_active_chains == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_published_active_chains(repo.ctx)
}

taskchain_list_tasks_by_state :: proc(repo: ^Taskchain_Repository, state: domain.Task_State) -> ([]domain.Task, domain.Domain_Error) {
	if repo == nil || repo.list_tasks_by_state == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_tasks_by_state(repo.ctx, state)
}

taskchain_list_merge_pending_done_tasks :: proc(repo: ^Taskchain_Repository) -> ([]domain.Task, domain.Domain_Error) {
	if repo == nil || repo.list_merge_pending_done_tasks == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_merge_pending_done_tasks(repo.ctx)
}

taskchain_take_boot_regate :: proc(repo: ^Taskchain_Repository) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.take_boot_regate == nil do return false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.take_boot_regate(repo.ctx)
}

taskchain_take_sched0_migration :: proc(repo: ^Taskchain_Repository) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.take_sched0_migration == nil do return false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.take_sched0_migration(repo.ctx)
}

taskchain_list_sched0_fleet_roles :: proc(repo: ^Taskchain_Repository) -> ([]domain.Sched0_Fleet_Roles, domain.Domain_Error) {
	if repo == nil || repo.list_sched0_fleet_roles == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_sched0_fleet_roles(repo.ctx)
}

taskchain_clear_sched0_fleet_roles :: proc(repo: ^Taskchain_Repository) -> domain.Domain_Error {
	if repo == nil || repo.clear_sched0_fleet_roles == nil do return domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.clear_sched0_fleet_roles(repo.ctx)
}

// taskchain_sched0_normalize_reviews returns how many rows it changed or removed.
taskchain_sched0_normalize_reviews :: proc(repo: ^Taskchain_Repository, task_id: domain.Task_ID, attempt_no: int) -> (int, domain.Domain_Error) {
	if repo == nil || repo.sched0_normalize_reviews == nil do return 0, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.sched0_normalize_reviews(repo.ctx, task_id, attempt_no)
}

// taskchain_list_owner_legacy_frozen_chains: a repository without the proc has
// no owner legacy fences, so nothing is frozen.
taskchain_list_owner_legacy_frozen_chains :: proc(repo: ^Taskchain_Repository) -> ([]domain.Task_Chain_ID, domain.Domain_Error) {
	if repo == nil || repo.list_owner_legacy_frozen_chains == nil do return nil, {}
	return repo.list_owner_legacy_frozen_chains(repo.ctx)
}

taskchain_append_event :: proc(repo: ^Taskchain_Repository, event: domain.Task_Event) -> (domain.Task_Event, bool, domain.Domain_Error) {
	if repo == nil || repo.append_event == nil do return domain.Task_Event{}, false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.append_event(repo.ctx, event)
}

// Scalar generation lookup; a missing adapter is an error, never an empty history.
taskchain_latest_event_id :: proc(repo: ^Taskchain_Repository, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> (i64, domain.Domain_Error) {
 if repo == nil || repo.latest_event_id == nil do return 0, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
 return repo.latest_event_id(repo.ctx, task_id, owner_user_id)
}

taskchain_list_events_by_task :: proc(repo: ^Taskchain_Repository, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Event, domain.Domain_Error) {
	if repo == nil || repo.list_events_by_task == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_events_by_task(repo.ctx, task_id, owner_user_id)
}

taskchain_list_fold_events_by_chain :: proc(repo: ^Taskchain_Repository, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Event, domain.Domain_Error) {
	if repo == nil || repo.list_fold_events_by_chain == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_fold_events_by_chain(repo.ctx, chain_id, owner_user_id)
}

taskchain_list_ownership_stop_events :: proc(repo: ^Taskchain_Repository, owner_user_id: domain.User_ID) -> ([]domain.Task_Event, domain.Domain_Error) {
	if repo == nil || repo.list_ownership_stop_events == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_ownership_stop_events(repo.ctx, owner_user_id)
}

taskchain_save_attempt :: proc(repo: ^Taskchain_Repository, attempt: domain.Task_Attempt) -> (domain.Task_Attempt, bool, domain.Domain_Error) {
	if repo == nil || repo.save_attempt == nil do return domain.Task_Attempt{}, false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.save_attempt(repo.ctx, attempt)
}

taskchain_list_attempts_by_task :: proc(repo: ^Taskchain_Repository, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Attempt, domain.Domain_Error) {
	if repo == nil || repo.list_attempts_by_task == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_attempts_by_task(repo.ctx, task_id, owner_user_id)
}

taskchain_save_facet :: proc(repo: ^Taskchain_Repository, facet: domain.Task_Attempt_Facet) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.save_facet == nil do return false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.save_facet(repo.ctx, facet)
}

taskchain_list_facets_by_task :: proc(repo: ^Taskchain_Repository, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Attempt_Facet, domain.Domain_Error) {
	if repo == nil || repo.list_facets_by_task == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_facets_by_task(repo.ctx, task_id, owner_user_id)
}

// taskchain_list_summary_facets_by_chain: ok=false when the repository does
// not provide the batched read (callers fall back to per-task reads).
taskchain_list_summary_facets_by_chain :: proc(repo: ^Taskchain_Repository, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Attempt_Facet, bool, domain.Domain_Error) {
	if repo == nil || repo.list_summary_facets_by_chain == nil do return nil, false, {}
	out, err := repo.list_summary_facets_by_chain(repo.ctx, chain_id, owner_user_id)
	return out, err.code == .None, err
}

taskchain_save_lease :: proc(repo: ^Taskchain_Repository, lease: domain.Task_Lease) -> (domain.Task_Lease, bool, domain.Domain_Error) {
	if repo == nil || repo.save_lease == nil do return domain.Task_Lease{}, false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.save_lease(repo.ctx, lease)
}

taskchain_get_lease :: proc(repo: ^Taskchain_Repository, lease_id: string) -> (domain.Task_Lease, bool, domain.Domain_Error) {
	if repo == nil || repo.get_lease == nil do return domain.Task_Lease{}, false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.get_lease(repo.ctx, lease_id)
}

taskchain_get_lease_by_holder :: proc(repo: ^Taskchain_Repository, holder_instance_id: string) -> (domain.Task_Lease, bool, domain.Domain_Error) {
	if repo == nil || repo.get_lease_by_holder == nil do return domain.Task_Lease{}, false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.get_lease_by_holder(repo.ctx, holder_instance_id)
}

taskchain_list_leases_by_task :: proc(repo: ^Taskchain_Repository, task_id: domain.Task_ID) -> ([]domain.Task_Lease, domain.Domain_Error) {
	if repo == nil || repo.list_leases_by_task == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_leases_by_task(repo.ctx, task_id)
}

taskchain_list_leases_by_chain :: proc(repo: ^Taskchain_Repository, chain_id: domain.Task_Chain_ID) -> ([]domain.Task_Lease, domain.Domain_Error) {
	if repo == nil || repo.list_leases_by_chain == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_leases_by_chain(repo.ctx, chain_id)
}

taskchain_list_all_leases :: proc(repo: ^Taskchain_Repository) -> ([]domain.Task_Lease, domain.Domain_Error) {
	if repo == nil || repo.list_all_leases == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_all_leases(repo.ctx)
}

taskchain_delete_lease :: proc(repo: ^Taskchain_Repository, lease_id: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.delete_lease == nil do return false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.delete_lease(repo.ctx, lease_id)
}

taskchain_save_review :: proc(repo: ^Taskchain_Repository, review: domain.Task_Review) -> (domain.Task_Review, bool, domain.Domain_Error) {
	if repo == nil || repo.save_review == nil do return domain.Task_Review{}, false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.save_review(repo.ctx, review)
}

taskchain_list_reviews_by_task :: proc(repo: ^Taskchain_Repository, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Review, domain.Domain_Error) {
	if repo == nil || repo.list_reviews_by_task == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_reviews_by_task(repo.ctx, task_id, owner_user_id)
}

taskchain_get_chain_summary :: proc(repo: ^Taskchain_Repository, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID) -> (domain.Chain_Summary, bool, domain.Domain_Error) {
	if repo == nil || repo.get_chain_summary == nil do return domain.Chain_Summary{}, false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.get_chain_summary(repo.ctx, chain_id, owner_user_id)
}

taskchain_save_chain_summary :: proc(repo: ^Taskchain_Repository, summary: domain.Chain_Summary) -> (domain.Chain_Summary, bool, domain.Domain_Error) {
	if repo == nil || repo.save_chain_summary == nil do return domain.Chain_Summary{}, false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.save_chain_summary(repo.ctx, summary)
}

taskchain_save_workflow_definition :: proc(repo: ^Taskchain_Repository, def: domain.Workflow_Definition) -> (domain.Workflow_Definition, bool, domain.Domain_Error) {
	if repo == nil || repo.save_workflow_definition == nil do return domain.Workflow_Definition{}, false, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.save_workflow_definition(repo.ctx, def)
}

taskchain_list_workflow_definitions_by_owner :: proc(repo: ^Taskchain_Repository, owner_user_id: domain.User_ID) -> ([]domain.Workflow_Definition, domain.Domain_Error) {
	if repo == nil || repo.list_workflow_definitions_by_owner == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_workflow_definitions_by_owner(repo.ctx, owner_user_id)
}

taskchain_list_owed_reviews :: proc(repo: ^Taskchain_Repository, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID, agent_id: string, limit: int) -> ([]domain.Task, domain.Domain_Error) {
	if repo == nil || repo.list_owed_reviews == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_owed_reviews(repo.ctx, chain_id, owner_user_id, agent_id, limit)
}

taskchain_list_assigned_ready :: proc(repo: ^Taskchain_Repository, chain_id: domain.Task_Chain_ID, owner_user_id: domain.User_ID, agent_id: string, limit: int) -> ([]domain.Task, domain.Domain_Error) {
	if repo == nil || repo.list_assigned_ready == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_assigned_ready(repo.ctx, chain_id, owner_user_id, agent_id, limit)
}

taskchain_list_dependencies_by_task :: proc(repo: ^Taskchain_Repository, task_id: domain.Task_ID, owner_user_id: domain.User_ID) -> ([]domain.Task_Dependency, domain.Domain_Error) {
	if repo == nil || repo.list_dependencies_by_task == nil do return nil, domain.domain_error(.Internal_Error, NOT_CONFIGURED)
	return repo.list_dependencies_by_task(repo.ctx, task_id, owner_user_id)
}
