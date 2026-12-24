package iface

import domain "odin_test:hub/domain"

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): `ham-ctl agent sleep`
// (migration agent_sleep_001). agent_instances.sleep_wake_on is the JSON array of
// event types that wake the instance and sleep_until the RFC 3339 UTC time the
// reaper wakes it at; both '' when it is not asleep. Instance saves never write
// them; a start that launches (run_count increases) and a user stop clear both
// (triggers).
//
//   set:      records the sleep of a live instance (changed=false: no such instance).
//   clear_if: compare-and-clear, only while both columns still hold these values
//             (a sleep whose stop failed withdraws itself, never a later sleep).
//   due:      every instance whose sleep_until is set and not after `now`.
Agent_Sleep :: struct {
	agent_instance_id: string,
	owner_user_id:     domain.User_ID,
	wake_on:           string,
	until:             string,
}

Agent_Set_Sleep_Proc :: proc(ctx: rawptr, instance_id, wake_on, until: string) -> (changed: bool, err: domain.Domain_Error)
Agent_Clear_Sleep_If_Proc :: proc(ctx: rawptr, instance_id, wake_on, until: string) -> (changed: bool, err: domain.Domain_Error)
Agent_Get_Sleep_Proc :: proc(ctx: rawptr, instance_id: string) -> (sleep: Agent_Sleep, found: bool, err: domain.Domain_Error)
Agent_List_Sleep_Due_Proc :: proc(ctx: rawptr, now: string) -> ([]Agent_Sleep, domain.Domain_Error)

agent_sleep_destroy :: proc(s: ^Agent_Sleep) {
	delete(s.agent_instance_id); delete(string(s.owner_user_id)); delete(s.wake_on); delete(s.until)
	s^ = {}
}

agent_set_sleep :: proc(repo: ^Agent_Repository, instance_id, wake_on, until: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.set_sleep == nil do return false, domain.domain_error(.Internal_Error, "agent sleep is not configured")
	return repo.set_sleep(repo.ctx, instance_id, wake_on, until)
}

agent_clear_sleep_if :: proc(repo: ^Agent_Repository, instance_id, wake_on, until: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.clear_sleep_if == nil do return false, {}
	return repo.clear_sleep_if(repo.ctx, instance_id, wake_on, until)
}

agent_get_sleep :: proc(repo: ^Agent_Repository, instance_id: string) -> (Agent_Sleep, bool, domain.Domain_Error) {
	if repo == nil || repo.get_sleep == nil do return {}, false, {}
	return repo.get_sleep(repo.ctx, instance_id)
}

agent_list_sleep_due :: proc(repo: ^Agent_Repository, now: string) -> ([]Agent_Sleep, domain.Domain_Error) {
	if repo == nil || repo.list_sleep_due == nil do return nil, {}
	return repo.list_sleep_due(repo.ctx, now)
}
