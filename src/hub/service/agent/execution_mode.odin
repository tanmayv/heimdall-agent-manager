package agent

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// resolve_chain_execution_mode is the ONE resolver of a chain's execution mode
// (REQ-SBX-1, spec §2), shared by launch (start_begin), the lease guard and the
// matcher. The chain's explicit mode wins. Otherwise it inherits from projects,
// and fails closed: if ANY project tied to the chain (its member instances and
// the caller's extra ids) is in sandbox mode, the chain is sandboxed. So no
// instance can opt its chain out by carrying a different or empty project_id.
resolve_chain_execution_mode :: proc(service: ^Agent_Service, chain: domain.Task_Chain, extra_projects: ..domain.Project_ID) -> string {
	if domain.execution_mode_valid(chain.execution_mode) do return chain.execution_mode
	if service == nil || service.projects == nil do return domain.EXECUTION_MODE_HOST
	sandbox_project :: proc(service: ^Agent_Service, id: domain.Project_ID) -> bool {
		if id == "" do return false
		p, ok, _ := iface.project_get(service.projects, id)
		return ok && domain.normalize_project_execution_mode(p.execution_mode) == domain.EXECUTION_MODE_SANDBOX
	}
	for id in extra_projects do if sandbox_project(service, id) do return domain.EXECUTION_MODE_SANDBOX
	if service.agents != nil && chain.chain_id != "" {
		if instances, err := iface.agent_list_instances_by_chain(service.agents, chain.owner_user_id, string(chain.chain_id)); err.code == .None {
			for inst in instances do if sandbox_project(service, inst.project_id) do return domain.EXECUTION_MODE_SANDBOX
		}
	}
	return domain.EXECUTION_MODE_HOST
}

// instance_execution_mode: the mode a (new) launch of this instance must use. In
// a sandbox chain everything but the coordinator instance is sandboxed;
// instances outside a chain run on the host.
instance_execution_mode :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) -> string {
	if service == nil || service.taskchains == nil || inst.chain_id == "" do return domain.EXECUTION_MODE_HOST
	chain, chain_ok, _ := iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(inst.chain_id))
	if !chain_ok do return domain.EXECUTION_MODE_HOST
	resolved := resolve_chain_execution_mode(service, chain, inst.project_id)
	return domain.instance_execution_mode(resolved, chain.coordinator_agent_instance_id, inst.agent_instance_id)
}

chain_resolves_sandbox :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) -> bool {
	if service == nil || service.taskchains == nil || inst.chain_id == "" do return false
	chain, ok, _ := iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(inst.chain_id))
	return ok && resolve_chain_execution_mode(service, chain, inst.project_id) == domain.EXECUTION_MODE_SANDBOX
}

// pin_inherited_sandbox makes an inherited sandbox mode sticky on the chain the
// first time a launch resolves it (spec §2): afterwards only a direct user write
// to the chain can lower it, whatever happens to member instances' projects.
pin_inherited_sandbox :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) {
	if service == nil || service.taskchains == nil || inst.chain_id == "" do return
	chain, ok, _ := iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(inst.chain_id))
	if !ok || domain.execution_mode_valid(chain.execution_mode) do return
	if resolve_chain_execution_mode(service, chain, inst.project_id) != domain.EXECUTION_MODE_SANDBOX do return
	chain.execution_mode = domain.EXECUTION_MODE_SANDBOX
	_, _, _ = iface.taskchain_save_chain(service.taskchains, chain)
}
