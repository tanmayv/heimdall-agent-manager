package agent

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import providergroup "odin_test:hub/service/providergroup"

// The one decision of which runtime an agent instance launches with (G7).
//
//   - A NEW Fleet-managed instance, created to fill a lease or Fleet slot,
//     takes the Fleet default at creation time: new_instance_runtime, called
//     by prepare_instance for fleet_scope "chain".
//   - From then on the instance's own saved provider, profile and model are
//     its launch runtime: launch_selection. Every start uses it (user start
//     and restart, lease wake, bridge, coordinator and event wakes), so a user
//     restart and a lease wake of the same instance launch the same runtime.
//   - Fleet Apply is what changes a managed instance's runtime: it relaunches
//     live instances through an instance reconfiguration and saves the new
//     selection on stopped ones (fleet_application.apply).
//
// The transport is not chosen separately: each start freezes it from the
// selection and the instance's transport override (freeze_runtime_transport).

// new_instance_runtime: the Fleet default for a new managed instance.
// `candidate` is the caller's explicit or legacy selection, used where the
// bridge has no Fleet settings. Caller owns the result (fleet_runtime_destroy).
new_instance_runtime :: proc(service: ^Agent_Service, owner: domain.User_ID, chain_id, bridge_id, agent_id: string, candidate: domain.Fleet_Runtime) -> (domain.Fleet_Runtime, domain.Domain_Error) {
	return chain_fleet_runtime(service, owner, chain_id, bridge_id, agent_id, candidate)
}

// launch_selection: the provider, profile and model an existing instance
// launches with, which is its own saved selection. Only a managed instance
// saved without a complete selection (legacy rows) resolves it as a new one
// would. The saved profile is returned as stored ("" is the provider's
// default account). Caller owns the result (fleet_runtime_destroy).
launch_selection :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) -> (domain.Fleet_Runtime, domain.Domain_Error) {
	own := domain.fleet_runtime_of_instance(inst)
	if inst.provider != "" && inst.model != "" do return domain.fleet_runtime_clone(own), {}
	managed, scope_err := iface.fleet_scope_get(service.bridges, inst)
	if scope_err.code != .None do return {}, scope_err
	if !managed do return domain.fleet_runtime_clone(own), {}
	return new_instance_runtime(service, inst.owner_user_id, inst.chain_id, inst.bridge_id, inst.agent_id, own)
}

// launch_selection_launchable: launch_selection and whether the instance's
// bridge can launch it now, by the check its start makes
// (validate_pinned_provider_model). Diagnostics name a stale pinned runtime
// with it instead of the Fleet placement a new instance would get. Caller
// owns the selection (fleet_runtime_destroy), also on error.
launch_selection_launchable :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) -> (domain.Fleet_Runtime, domain.Domain_Error) {
	selection, err := launch_selection(service, inst)
	if err.code != .None do return selection, err
	ps := agent_placement(service)
	_, ok, launch_err := agent_launchable(&ps, inst.agent_id, inst.bridge_id, selection.provider, selection.model, selection.provider_profile)
	if ok do return selection, {}
	// A grouped instance is not pinned to its last entry: its next launch
	// selects again, so it stays launchable while any entry of the group is.
	if inst.provider_group_id != "" && service.provider_groups != nil {
		ref := instance_group_ref(inst)
		p, profile, model, gerr := providergroup.representative(service.provider_groups, string(inst.owner_user_id), inst.agent_id, inst.bridge_id, ref, context.temp_allocator)
		if gerr.code == .None {
			domain.fleet_runtime_destroy(selection)
			return domain.fleet_runtime_clone({p, profile, model, inst.provider_group_id, inst.provider_group_strategy}), {}
		}
	}
	return selection, launch_err
}
