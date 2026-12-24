package iface

import domain "odin_test:hub/domain"

// Sandbox audit events (sandbox_events). Writes come from one background writer
// (service/sandbox_events); reads from the per-instance owner API.
Sandbox_Event_Insert_Batch_Proc :: proc(ctx: rawptr, events: []domain.Sandbox_Event) -> (int, domain.Domain_Error)
// list_by_instance returns newest first, only events reported by bridges of `owner`;
// before_id <= 0 means "from the newest".
Sandbox_Event_List_By_Instance_Proc :: proc(ctx: rawptr, owner: domain.User_ID, instance_id: string, limit: int, before_id: i64) -> ([]domain.Sandbox_Event, domain.Domain_Error)

// prune_before deletes events received before the cutoff (unix ms); returns the count.
Sandbox_Event_Prune_Before_Proc :: proc(ctx: rawptr, received_before_ms: i64) -> (int, domain.Domain_Error)

Sandbox_Event_Repository :: struct {
	ctx:              rawptr,
	insert_batch:     Sandbox_Event_Insert_Batch_Proc,
	list_by_instance: Sandbox_Event_List_By_Instance_Proc,
	prune_before:     Sandbox_Event_Prune_Before_Proc,
}

sandbox_event_prune_before :: proc(repo: ^Sandbox_Event_Repository, received_before_ms: i64) -> (int, domain.Domain_Error) {
	if repo == nil || repo.prune_before == nil do return 0, domain.domain_error(.Internal_Error, "sandbox event repository is not configured")
	return repo.prune_before(repo.ctx, received_before_ms)
}

sandbox_event_insert_batch :: proc(repo: ^Sandbox_Event_Repository, events: []domain.Sandbox_Event) -> (int, domain.Domain_Error) {
	if repo == nil || repo.insert_batch == nil do return 0, domain.domain_error(.Internal_Error, "sandbox event repository is not configured")
	return repo.insert_batch(repo.ctx, events)
}

sandbox_event_list_by_instance :: proc(repo: ^Sandbox_Event_Repository, owner: domain.User_ID, instance_id: string, limit: int, before_id: i64) -> ([]domain.Sandbox_Event, domain.Domain_Error) {
	if repo == nil || repo.list_by_instance == nil do return nil, domain.domain_error(.Internal_Error, "sandbox event repository is not configured")
	return repo.list_by_instance(repo.ctx, owner, instance_id, limit, before_id)
}
