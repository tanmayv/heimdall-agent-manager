package iface

import domain "odin_test:hub/domain"

// Pending starts (C4.2a, migration 399): agent_instances.pending_start_reason records a
// start the owner asked for on a remote bridge that is not live yet. The instance row
// keeps its stopped state; instance saves never write the column.
//
//   set:   only while unset (changed=false: already pending, so the caller answers the
//          same 202 without a second kick).
//   take:  the launcher's compare-and-set: clears it only while still set, the instance
//          not running or stopped by its owner, and its chain (if any) not closed.
//          taken=false: nothing to launch.
//   clear: unconditional (stop, the sweep, a failed launch); changed=false: it was unset.
Agent_Pending_Start :: struct {
	agent_instance_id: string,
	owner_user_id:     domain.User_ID,
	bridge_id:         string,
	chain_id:          string,
	reason:            string,
	set_at:            string, // hub clock when recorded
}

Agent_Pending_Start_Set_Proc :: proc(ctx: rawptr, instance_id, reason, now: string) -> (changed: bool, err: domain.Domain_Error)
Agent_Pending_Start_Get_Proc :: proc(ctx: rawptr, instance_id: string) -> (reason: string, err: domain.Domain_Error)
Agent_Pending_Start_Take_Proc :: proc(ctx: rawptr, instance_id: string) -> (taken: bool, err: domain.Domain_Error)
Agent_Pending_Start_Clear_Proc :: proc(ctx: rawptr, instance_id: string) -> (changed: bool, err: domain.Domain_Error)
// bridge_id "" lists every pending start (the sweep).
Agent_Pending_Start_List_Proc :: proc(ctx: rawptr, bridge_id: string) -> ([]Agent_Pending_Start, domain.Domain_Error)
Agent_Pending_Start_Clear_Chain_Proc :: proc(ctx: rawptr, chain_id: string) -> (int, domain.Domain_Error)

agent_pending_start_set :: proc(repo: ^Agent_Repository, instance_id, reason, now: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.pending_start_set == nil do return false, domain.domain_error(.Internal_Error, "pending starts are not configured")
	return repo.pending_start_set(repo.ctx, instance_id, reason, now)
}

agent_pending_start_get :: proc(repo: ^Agent_Repository, instance_id: string) -> (string, domain.Domain_Error) {
	if repo == nil || repo.pending_start_get == nil do return "", {}
	return repo.pending_start_get(repo.ctx, instance_id)
}

agent_pending_start_take :: proc(repo: ^Agent_Repository, instance_id: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.pending_start_take == nil do return false, {}
	return repo.pending_start_take(repo.ctx, instance_id)
}

agent_pending_start_clear :: proc(repo: ^Agent_Repository, instance_id: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.pending_start_clear == nil do return false, {}
	return repo.pending_start_clear(repo.ctx, instance_id)
}

agent_pending_start_list :: proc(repo: ^Agent_Repository, bridge_id: string) -> ([]Agent_Pending_Start, domain.Domain_Error) {
	if repo == nil || repo.pending_start_list == nil do return nil, {}
	return repo.pending_start_list(repo.ctx, bridge_id)
}

agent_pending_start_clear_chain :: proc(repo: ^Agent_Repository, chain_id: string) -> (int, domain.Domain_Error) {
	if repo == nil || repo.pending_start_clear_chain == nil || chain_id == "" do return 0, {}
	return repo.pending_start_clear_chain(repo.ctx, chain_id)
}
