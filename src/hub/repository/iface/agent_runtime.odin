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
// the instance's current generation was launched in. Absent means host.
Agent_Set_Launch_Mode_Proc :: proc(ctx: rawptr, owner: domain.User_ID, instance_id, mode, launch_epoch, now: string) -> domain.Domain_Error
Agent_Get_Launch_Mode_Proc :: proc(ctx: rawptr, instance_id: string) -> (string, bool, domain.Domain_Error)

agent_set_instance_launch_mode :: proc(repo: ^Agent_Repository, owner: domain.User_ID, instance_id, mode, launch_epoch, now: string) -> domain.Domain_Error {
	if repo == nil || repo.set_launch_mode == nil do return {}
	return repo.set_launch_mode(repo.ctx, owner, instance_id, mode, launch_epoch, now)
}

// agent_instance_launch_mode returns "host" when nothing was recorded.
agent_instance_launch_mode :: proc(repo: ^Agent_Repository, instance_id: string) -> string {
	if repo == nil || repo.get_launch_mode == nil do return domain.EXECUTION_MODE_HOST
	mode, found, err := repo.get_launch_mode(repo.ctx, instance_id)
	if !found || err.code != .None || mode != domain.EXECUTION_MODE_SANDBOX do return domain.EXECUTION_MODE_HOST
	return domain.EXECUTION_MODE_SANDBOX
}
