package iface

import domain "odin_test:hub/domain"

Attention_Assignment_Repo :: struct {
	insert: proc(ctx: rawptr, row: domain.Attention_Assignment) -> domain.Domain_Error,
	list: proc(ctx: rawptr, owner: domain.User_ID, key: domain.Attention_Assignment_Key, value: string, open_only: bool) -> ([]domain.Attention_Assignment, domain.Domain_Error),
	update: proc(ctx: rawptr, row: domain.Attention_Assignment) -> domain.Domain_Error,
}

attention_assignment_list :: proc(repo: ^Taskchain_Repository, owner: domain.User_ID, key: domain.Attention_Assignment_Key, value: string, open_only := true) -> ([]domain.Attention_Assignment, domain.Domain_Error) {
	// Lightweight in-memory services have no assignment API wired in.
	if repo == nil || repo.assignments.list == nil do return nil, {}
	return repo.assignments.list(repo.ctx, owner, key, value, open_only)
}
