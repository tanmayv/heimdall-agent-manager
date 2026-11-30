package agent

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"

// apply_chain_row_runtime: saving a chain fleet row whose runtime changed acts
// as a Fleet Apply for that agent (user decision 2026-11-28, Q1a). Runtime
// edits reach a row only on bridges without Fleet settings (a managed bridge
// refuses them, fleet_settings.guard_legacy_write), so this is the Apply for
// those bridges.
//
// Each existing managed instance of the agent in the chain whose own runtime
// differs from what the row now resolves to (new_instance_runtime) is updated
// the way Fleet Apply updates it:
//   - stopped (exited or never started, user stops included): the new
//     selection is saved, fenced on the generation that was read, and its
//     next start launches it (launch_selection);
//   - live and ready (not user-stopped): an instance reconfiguration
//     relaunches it with the new runtime.
// Instances in any other state (starting, liveness unknown) or with a
// reconfiguration in flight are left alone, as Fleet Apply leaves them.
//
// Runs after the row's commit, never inside a transaction: it may probe
// bridges. Returns the ids of stopped instances whose saved runtime changed
// (temp allocator) and how many relaunches were accepted.
apply_chain_row_runtime :: proc(service: ^Agent_Service, owner: domain.User_ID, chain_id, agent_id: string) -> (saved: []string, relaunched: int) {
	if service == nil || service.agents == nil do return
	instances, err := iface.agent_list_instances_by_chain(service.agents, owner, chain_id)
	if err.code != .None do return
	defer {for &inst in instances do domain.agent_instance_destroy(&inst); delete(instances)}
	out := make([dynamic]string, context.temp_allocator)
	for inst in instances {
		if inst.agent_id != agent_id || inst.owner_user_id != owner || inst.chain_id != chain_id do continue
		managed, scope_err := iface.fleet_scope_get(service.bridges, inst)
		if scope_err.code != .None || !managed do continue
		own := domain.Fleet_Runtime{inst.provider, inst.provider_profile, inst.model}
		desired, desired_err := new_instance_runtime(service, owner, chain_id, inst.bridge_id, agent_id, own)
		if desired_err.code != .None do continue
		defer domain.fleet_runtime_destroy(desired)
		if desired.provider == "" || desired.model == "" || domain.fleet_runtime_equal(own, desired) do continue
		if service.agents.reconfiguration_list != nil {
			ops, list_err := iface.instance_reconfiguration_list(service.agents, "", inst.agent_instance_id, true)
			busy := len(ops) > 0
			for &op in ops do domain.instance_reconfiguration_destroy(&op)
			delete(ops)
			if list_err.code != .None || busy do continue
		}
		fact := agent_liveness(service, inst)
		if inst.stopped_by == "" && fact.state == .Alive && fact.ready {
			auth := contracts.Auth_Context{kind = .Internal_User, user_id = string(owner)}
			key := platform.generate_id(service.ids, "fleet_row_")
			op, accepted, _ := begin_instance_reconfiguration(service, auth, inst.agent_instance_id, {
				bridge_id = inst.bridge_id, project_id = string(inst.project_id),
				provider = desired.provider, provider_profile = desired.provider_profile, model = desired.model,
				idempotency_key = key,
				expected_revision = inst.configuration_revision,
			})
			if accepted {relaunched += 1; domain.instance_reconfiguration_destroy(&op)}
		} else if fact.state == .Exited || fact.reason == .never_started {
			next := inst
			next.provider, next.provider_profile, next.model = desired.provider, domain.profile_effective_id(desired.provider, desired.provider_profile), desired.model
			next.updated_at = platform.clock_now(service.clock)
			row, ok, _ := iface.agent_save_instance_guarded(service.agents, next, inst.run_count, inst.launch_epoch, inst.configuration_revision)
			if ok {
				// The saved row borrows next's strings; only its transport is its own.
				if row.runtime_transport != next.runtime_transport do delete(row.runtime_transport)
				append(&out, strings.clone(inst.agent_instance_id, context.temp_allocator))
			}
		}
	}
	return out[:], relaunched
}
