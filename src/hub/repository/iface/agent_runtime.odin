package iface

import domain "odin_test:hub/domain"

Agent_Runtime_Busy_Proc :: proc(ctx:rawptr,instance_id:string)->(bool,domain.Domain_Error)
// Checked inside the engine grant UOW so a lifecycle intent cannot race a
// fresh task lease between its own lease check and remote command dispatch.
agent_runtime_busy :: proc(repo:^Agent_Repository,instance_id:string)->(bool,domain.Domain_Error) {
	if repo==nil || repo.runtime_busy==nil do return false,{}
	return repo.runtime_busy(repo.ctx,instance_id)
}

// Launch-mode snapshot (docs/specs/sandboxed-agents.md §2): the execution mode
// a specific instance generation (run_count) was launched in. A row for any
// other generation, or no row, reads as host.
Agent_Set_Launch_Mode_Proc :: proc(ctx: rawptr, owner: domain.User_ID, instance_id, mode: string, run_count: int, now: string) -> domain.Domain_Error
Agent_Get_Launch_Mode_Proc :: proc(ctx: rawptr, instance_id: string) -> (mode: string, run_count: int, found: bool, err: domain.Domain_Error)

agent_set_instance_launch_mode :: proc(repo: ^Agent_Repository, owner: domain.User_ID, instance_id, mode: string, run_count: int, now: string) -> domain.Domain_Error {
	if repo == nil || repo.set_launch_mode == nil do return {}
	return repo.set_launch_mode(repo.ctx, owner, instance_id, mode, run_count, now)
}

// agent_instance_launch_mode returns "sandbox" only when the recorded row is for
// the instance's CURRENT generation; anything else is "host" (fail safe).
agent_instance_launch_mode :: proc(repo: ^Agent_Repository, inst: domain.Agent_Instance) -> string {
	if repo == nil || repo.get_launch_mode == nil do return domain.EXECUTION_MODE_HOST
	mode, run_count, found, err := repo.get_launch_mode(repo.ctx, inst.agent_instance_id)
	if !found || err.code != .None || run_count != inst.run_count || mode != domain.EXECUTION_MODE_SANDBOX do return domain.EXECUTION_MODE_HOST
	return domain.EXECUTION_MODE_SANDBOX
}

// agent_instance_content_origin is the provenance stamp for content `inst`
// writes (M1.9): "sandbox" exactly when agent_instance_launch_mode says so,
// "" otherwise. The only sandbox signal; never taken from the request.
agent_instance_content_origin :: proc(repo: ^Agent_Repository, inst: domain.Agent_Instance) -> string {
	if agent_instance_launch_mode(repo, inst) == domain.EXECUTION_MODE_SANDBOX do return domain.CONTENT_ORIGIN_SANDBOX
	return domain.CONTENT_ORIGIN_HOST
}

// agent_instance_id_content_origin resolves the instance first; an unknown
// instance (or none) reads as host.
agent_instance_id_content_origin :: proc(repo: ^Agent_Repository, instance_id: string) -> string {
	if repo == nil || instance_id == "" do return domain.CONTENT_ORIGIN_HOST
	inst, found, _ := agent_get_instance(repo, instance_id)
	if !found do return domain.CONTENT_ORIGIN_HOST
	return agent_instance_content_origin(repo, inst)
}
