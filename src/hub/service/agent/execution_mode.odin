package agent

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// instance_execution_mode resolves the mode an instance launches in (spec
// docs/specs/sandboxed-agents.md §5.1): the chain's explicit mode, else its
// project's, and in a sandbox chain everything but the coordinator instance is
// sandboxed. Instances outside a chain run on the host.
instance_execution_mode :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) -> string {
	if service == nil || service.taskchains == nil || inst.chain_id == "" do return domain.EXECUTION_MODE_HOST
	chain, chain_ok, _ := iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(inst.chain_id))
	if !chain_ok do return domain.EXECUTION_MODE_HOST
	project_mode := domain.EXECUTION_MODE_HOST
	if service.projects != nil && inst.project_id != "" {
		if project, project_ok, _ := iface.project_get(service.projects, inst.project_id); project_ok do project_mode = project.execution_mode
	}
	resolved := domain.resolve_execution_mode(chain.execution_mode, project_mode)
	return domain.instance_execution_mode(resolved, chain.coordinator_agent_instance_id, inst.agent_instance_id)
}
