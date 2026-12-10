package iface

import domain "odin_test:hub/domain"

// Chain_Lists_Repository serves the grouped chain lists (by project, live
// agents, pending delivery) and the replay records of owner workflow actions
// (send for review, complete).
Chain_Lists_Repository :: struct {
	ctx: rawptr,
	groups: proc(ctx: rawptr, owner: string, q: domain.Work_Group_Query, limit: int) -> ([]domain.Work_Group_Result, domain.Domain_Error),
	group_page: proc(ctx: rawptr, owner, key: string, q: domain.Work_Group_Query, page: domain.Work_Page_Request) -> (domain.Work_Group_Result, domain.Domain_Error),
	indicators: proc(ctx: rawptr, owner: string, chain_ids: []string) -> ([]domain.Chain_Indicators, domain.Domain_Error),
	sidebar_agents: proc(ctx: rawptr, owner, chain_id: string) -> ([]domain.Chain_Sidebar_Agent, domain.Domain_Error),
	action_find: proc(ctx: rawptr, key: domain.Work_Action_Receipt) -> (domain.Work_Action_Receipt, bool, domain.Domain_Error),
	action_reserve: proc(ctx: rawptr, receipt: domain.Work_Action_Receipt) -> (bool, domain.Domain_Error),
	action_finish: proc(ctx: rawptr, receipt: domain.Work_Action_Receipt, result: string) -> domain.Domain_Error,
}
