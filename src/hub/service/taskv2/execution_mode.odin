package taskv2

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"

// chain_execution_mode resolves a chain's execution mode (REQ-SBX-1): its own
// explicit mode, else its project's. project_id is the chain's project as the
// caller knows it (the coordinator's or the instance's).
chain_execution_mode :: proc(svc: ^Service, chain: domain.Task_Chain, project_id: domain.Project_ID) -> string {
	project_mode := domain.EXECUTION_MODE_HOST
	if domain.execution_mode_valid(chain.execution_mode) do return chain.execution_mode
	if svc != nil && svc.agent_service != nil && svc.agent_service.projects != nil && project_id != "" {
		if p, ok, _ := iface.project_get(svc.agent_service.projects, project_id); ok do project_mode = p.execution_mode
	}
	return domain.resolve_execution_mode(chain.execution_mode, project_mode)
}

// sandbox_lease_refusal: in a sandbox chain only sandboxed instances hold work or
// review leases; the coordinator or soloist instance stays on the host to
// coordinate only (spec §2). Returns a non-empty error for a host-mode holder.
sandbox_lease_refusal :: proc(svc: ^Service, chain: domain.Task_Chain, inst: domain.Agent_Instance) -> domain.Domain_Error {
	mode := chain_execution_mode(svc, chain, inst.project_id)
	if domain.instance_execution_mode(mode, chain.coordinator_agent_instance_id, inst.agent_instance_id) == domain.EXECUTION_MODE_SANDBOX do return {}
	if mode != domain.EXECUTION_MODE_SANDBOX do return {}
	return domain.domain_error(.Conflict, "this chain runs work in a sandbox; the coordinator instance only coordinates", `{"code":"sandbox_required"}`)
}

ctx_sandboxed :: proc(svc: ^Service, ctx: ^Match_Context) -> bool {
	project_id := domain.Project_ID("")
	if ctx.has_coordinator do project_id = ctx.coordinator.project_id
	return chain_execution_mode(svc, ctx.chain, project_id) == domain.EXECUTION_MODE_SANDBOX
}

// sandbox_soloist_fleet: the coordinator's own agent has no fleet row (it pulls
// its items inline). In a sandbox chain its items go to one sandboxed instance of
// the same agent, placed on the coordinator's bridge unless the task pins one.
sandbox_soloist_fleet :: proc(ctx: ^Match_Context, agent_id: string) -> (domain.Task_Chain_Fleet, bool) {
	if !ctx.has_coordinator || agent_id != ctx.coordinator.agent_id do return {}, false
	return domain.Task_Chain_Fleet{task_chain_id = ctx.chain.chain_id, agent_id = agent_id, capacity = 1, bridge_id = ctx.coordinator.bridge_id}, true
}

SANDBOX_UNAVAILABLE_TEXT :: "the placement bridge cannot run sandboxed agents (it does not advertise sandbox.podman); this chain never falls back to the host"

// sandbox_placement_failure: a new instance of a sandbox chain needs a bridge that
// can sandbox (REQ-SBX-2). Reported as a visible agent_not_running blocker.
sandbox_placement_failure :: proc(svc: ^Service, ctx: ^Match_Context, placement: Placement) -> Launch_Failure {
	if !ctx_sandboxed(svc, ctx) || placement.bridge_id == "" do return {}
	bridge, found, err := iface.bridge_get_bridge(svc.bridges, placement.bridge_id)
	if err.code != .None || !found do return {}
	defer domain.bridge_destroy(&bridge)
	if placement_bridge_has_sandbox(bridge) do return {}
	return {SANDBOX_UNAVAILABLE_TEXT, SANDBOX_UNAVAILABLE_TEXT}
}

sandbox_cause :: proc(failure: Launch_Failure) -> string {
	if failure.reason == SANDBOX_UNAVAILABLE_TEXT do return domain.EXECUTION_CAUSE_SANDBOX_UNAVAILABLE
	return ""
}

placement_bridge_has_sandbox :: proc(b: domain.Bridge) -> bool {
	features := jsonx.extract_string_array(b.capabilities_json, "features")
	defer {for f in features do delete(f); delete(features)}
	for f in features do if f == contracts.BRIDGE_FEATURE_SANDBOX_PODMAN do return true
	return false
}
