package iface

import domain "odin_test:hub/domain"

Work_Delivery_Repository :: struct {
	ctx: rawptr,
	report: proc(ctx: rawptr, owner, bridge: string, report: domain.Work_Report, fetched_at: i64, integration: ^domain.Work_Integration_Batch) -> domain.Domain_Error,
	link_integration: proc(ctx: rawptr, owner, chain, original, integrate: string) -> domain.Domain_Error,
	chain_delivery: proc(ctx: rawptr, owner, chain: string, page: domain.Work_Page_Request) -> (domain.Work_Chain_Delivery, domain.Work_Page, domain.Domain_Error),
	home_rollups: proc(ctx: rawptr, owner: string) -> (map[string]domain.Work_Rollup, domain.Domain_Error),
	chain_overview: proc(ctx: rawptr, owner, chain: string) -> (domain.Work_Chain_Overview, domain.Domain_Error),
	directory_details: proc(ctx: rawptr, owner, chain, directory, bridge, task: string) -> (domain.Work_Detail_Saved, domain.Domain_Error),
	task_delivery: proc(ctx: rawptr, owner, task: string, page: domain.Work_Page_Request) -> (domain.Work_Task_Delivery, domain.Work_Page, domain.Domain_Error),
	pending_chains: proc(ctx: rawptr, owner: string, page: domain.Work_Page_Request) -> ([]domain.Work_Pending_Chain, domain.Work_Page, domain.Domain_Error),
	pending_tasks: proc(ctx: rawptr, owner, chain: string, page: domain.Work_Page_Request) -> ([]domain.Work_Read_Task, domain.Work_Page, domain.Domain_Error),
	groups: proc(ctx: rawptr, owner: string, q: domain.Work_Group_Query, limit: int) -> ([]domain.Work_Group_Result, domain.Domain_Error),
	group_page: proc(ctx: rawptr, owner, key: string, q: domain.Work_Group_Query, page: domain.Work_Page_Request) -> (domain.Work_Group_Result, domain.Domain_Error),
	inventory: proc(ctx: rawptr, owner, bridge: string, q: domain.Work_Inventory_Request) -> (domain.Work_Inventory, domain.Work_Inventory_Key, domain.Domain_Error),
	register: proc(ctx: rawptr, owner, bridge, task: string, registration: domain.Work_Registration) -> domain.Domain_Error,
	find_worktree: proc(ctx: rawptr, owner, task, bridge: string) -> (domain.Work_Ref_Placement, domain.Domain_Error),
	action_placement: proc(ctx: rawptr, owner, task: string) -> (domain.Work_Action_Placement, domain.Domain_Error),
	action_find: proc(ctx: rawptr, key: domain.Work_Action_Receipt) -> (domain.Work_Action_Receipt, bool, domain.Domain_Error),
	action_reserve: proc(ctx: rawptr, receipt: domain.Work_Action_Receipt) -> (bool, domain.Domain_Error),
	action_finish: proc(ctx: rawptr, receipt: domain.Work_Action_Receipt, result: string) -> domain.Domain_Error,
	checkpoint: proc(ctx: rawptr, input: domain.Work_Checkpoint_Input) -> domain.Domain_Error,
}
