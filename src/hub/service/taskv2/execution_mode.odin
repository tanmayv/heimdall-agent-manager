package taskv2

import contracts "odin_test:contracts"
import agent "odin_test:hub/service/agent"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"

// chain_execution_mode resolves a chain's execution mode through the single
// shared resolver (agent.resolve_chain_execution_mode); project_id is one more
// project to consider (fail closed), never the only source.
chain_execution_mode :: proc(svc: ^Service, chain: domain.Task_Chain, project_id: domain.Project_ID) -> string {
	if svc == nil || svc.agent_service == nil {
		if domain.execution_mode_valid(chain.execution_mode) do return chain.execution_mode
		return domain.EXECUTION_MODE_HOST
	}
	return agent.resolve_chain_execution_mode(svc.agent_service, chain, project_id)
}

// instance_needs_sandbox_relaunch: in a sandbox chain, a live generation that
// was not launched sandboxed must be relaunched, never kept (spec §2).
instance_needs_sandbox_relaunch :: proc(svc: ^Service, chain: domain.Task_Chain, inst: domain.Agent_Instance) -> bool {
	if chain_execution_mode(svc, chain, inst.project_id) != domain.EXECUTION_MODE_SANDBOX do return false
	return iface.agent_instance_launch_mode(svc.agents, inst) != domain.EXECUTION_MODE_SANDBOX
}

// sandbox_lease_refusal: in a sandbox chain only sandboxed processes hold work or
// review leases (spec §2). The coordinator (or soloist) instance only coordinates
// and is always refused. Any other instance is refused for an inline grant (its
// live process asked) unless its current generation was launched sandboxed; a
// wake grant relaunches it in the sandbox instead (see grant_attempt_in_uow).
sandbox_lease_refusal :: proc(svc: ^Service, chain: domain.Task_Chain, inst: domain.Agent_Instance, delivery: string) -> domain.Domain_Error {
	mode := chain_execution_mode(svc, chain, inst.project_id)
	if mode != domain.EXECUTION_MODE_SANDBOX do return {}
	refused := domain.domain_error(.Conflict, "this chain runs work in a sandbox; this instance is not running sandboxed", `{"code":"sandbox_required"}`)
	if inst.agent_instance_id != "" && inst.agent_instance_id == chain.coordinator_agent_instance_id do return refused
	if delivery != domain.LEASE_DELIVERY_WAKE && iface.agent_instance_launch_mode(svc.agents, inst) != domain.EXECUTION_MODE_SANDBOX do return refused
	return {}
}

ctx_sandboxed :: proc(svc: ^Service, ctx: ^Match_Context) -> bool {
	if ctx.sandbox_resolved do return ctx.sandboxed
	ctx.sandbox_resolved = true
	if domain.execution_mode_valid(ctx.chain.execution_mode) {
		ctx.sandboxed = ctx.chain.execution_mode == domain.EXECUTION_MODE_SANDBOX
		return ctx.sandboxed
	}
	// Same fail-closed rule as agent.resolve_chain_execution_mode, over the
	// members this pass already loaded (no extra instance listing).
	if svc != nil && svc.agent_service != nil && svc.agent_service.projects != nil {
		seen := make(map[domain.Project_ID]bool, context.temp_allocator)
		check :: proc(svc: ^Service, seen: ^map[domain.Project_ID]bool, id: domain.Project_ID) -> bool {
			if id == "" || id in seen^ do return false
			seen^[id] = true
			p, ok, _ := iface.project_get(svc.agent_service.projects, id)
			return ok && domain.normalize_project_execution_mode(p.execution_mode) == domain.EXECUTION_MODE_SANDBOX
		}
		if ctx.has_coordinator && check(svc, &seen, ctx.coordinator.project_id) do ctx.sandboxed = true
		for inst in ctx.instances do if !ctx.sandboxed && check(svc, &seen, inst.project_id) do ctx.sandboxed = true
	}
	return ctx.sandboxed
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
