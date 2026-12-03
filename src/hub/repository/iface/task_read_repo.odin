package iface

import domain "odin_test:hub/domain"

Chain_Member_Read_Row :: struct {
	member: domain.Task_Chain_Member,
	instance_name, agent_name, runtime_status, activity_status: string,
}

Task_Comment_Rollups_Proc :: proc(ctx: rawptr, chain: domain.Task_Chain_ID, owner: domain.User_ID, with_preview: bool) -> (map[domain.Task_ID]domain.Task_Comment_Summary, domain.Domain_Error)
Chain_Member_Read_Proc :: proc(ctx: rawptr, chain: domain.Task_Chain_ID, owner: domain.User_ID) -> ([]Chain_Member_Read_Row, domain.Domain_Error)
Task_Review_List_By_Chain_Proc :: proc(ctx: rawptr, chain: domain.Task_Chain_ID, owner: domain.User_ID, user_approvals_only: bool) -> ([]domain.Task_Review, domain.Domain_Error)
Workflow_Current_States_Proc :: proc(ctx: rawptr, chain: domain.Task_Chain_ID, owner: domain.User_ID) -> (map[domain.Workflow_Run_ID]string, domain.Domain_Error)

taskchain_comment_rollups :: proc(repo: ^Taskchain_Repository, chain: domain.Task_Chain_ID, owner: domain.User_ID, with_preview: bool) -> (map[domain.Task_ID]domain.Task_Comment_Summary, domain.Domain_Error) {
	return repo.comment_rollups(repo.ctx, chain, owner, with_preview)
}

taskchain_read_members :: proc(repo: ^Taskchain_Repository, chain: domain.Task_Chain_ID, owner: domain.User_ID) -> ([]Chain_Member_Read_Row, domain.Domain_Error) {
	return repo.read_members(repo.ctx, chain, owner)
}

taskchain_list_reviews_by_chain :: proc(repo: ^Taskchain_Repository, chain: domain.Task_Chain_ID, owner: domain.User_ID, user_approvals_only: bool) -> ([]domain.Task_Review, domain.Domain_Error) {
	return repo.list_reviews_by_chain(repo.ctx, chain, owner, user_approvals_only)
}

taskchain_workflow_current_states :: proc(repo: ^Taskchain_Repository, chain: domain.Task_Chain_ID, owner: domain.User_ID) -> (map[domain.Workflow_Run_ID]string, domain.Domain_Error) {
	return repo.workflow_current_states(repo.ctx, chain, owner)
}

Chain_Coordinator_Summary :: struct {instance_id, name: string}

Chain_Coordinator_Summaries_Proc :: proc(ctx: rawptr, owner: domain.User_ID) -> (map[string]Chain_Coordinator_Summary, domain.Domain_Error)

taskchain_coordinator_summaries :: proc(repo: ^Taskchain_Repository, owner: domain.User_ID) -> (map[string]Chain_Coordinator_Summary, domain.Domain_Error) {
	if repo == nil || repo.coordinator_summaries == nil do return nil, {}
	return repo.coordinator_summaries(repo.ctx, owner)
}

Task_Read_Event_List_Proc :: proc(ctx: rawptr, chain: domain.Task_Chain_ID, owner: domain.User_ID, focus: domain.Task_ID) -> ([]domain.Task_Event, domain.Domain_Error)

// The lean graph needs only merge events. A focused detail also reads every
// non-comment event on the one task for its requirements history.
taskchain_list_task_read_events :: proc(repo: ^Taskchain_Repository, chain: domain.Task_Chain_ID, owner: domain.User_ID, focus: domain.Task_ID) -> ([]domain.Task_Event, domain.Domain_Error) {
	return repo.list_task_read_events(repo.ctx, chain, owner, focus)
}
