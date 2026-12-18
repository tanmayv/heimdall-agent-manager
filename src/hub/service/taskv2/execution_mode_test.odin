package taskv2

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
sbx_chain :: proc(t: ^testing.T, fx: ^Fixture, id: string) -> domain.Task_Chain {
	chain := seed_live_chain(t, fx, id)
	chain.execution_mode = domain.EXECUTION_MODE_SANDBOX
	saved, _, _ := iface.taskchain_save_chain(&fx.repo, chain)
	return saved
}

@(private = "file")
sbx_enable_bridge :: proc(fx: ^Fixture, id: string) {
	b, found, _ := iface.bridge_get_bridge(&fx.bridges, id)
	if !found do return
	b.capabilities_json = strings.concatenate({strings.trim_suffix(b.capabilities_json, "}"), `,"features":["sandbox.podman"]}`})
	_, _, _ = iface.bridge_save_bridge(&fx.bridges, b)
}

@(private = "file")
sbx_holders :: proc(fx: ^Fixture, chain: domain.Task_Chain, task_id: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	leases, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	for l in leases do if string(l.task_id) == task_id do append(&out, l.holder_instance_id)
	return out
}

// REQ-SBX-2: a sandbox chain never places work on a bridge that cannot sandbox;
// the task shows a visible agent_not_running blocker with cause sandbox_unavailable.
@(test)
test_sandbox_chain_without_capable_bridge_blocks_visibly :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_unavailable")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := sbx_chain(t, fx, "chain_sbx_unavailable")
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_1")
	task := publish_task(t, fx, chain, "task_sbx_unavailable")
	testing.expectf(t, strings.contains(task.blocked_on_json, `"kind":"agent_not_running"`) && strings.contains(task.blocked_on_json, `"cause":"sandbox_unavailable"`), "visible sandbox_unavailable blocker, got %s", task.blocked_on_json)
	testing.expect_value(t, len(sbx_holders(fx, chain, "task_sbx_unavailable")), 0)
}

// With a capable bridge the work goes to a (new) sandboxed instance.
@(test)
test_sandbox_chain_with_capable_bridge_grants_work :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_capable")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := sbx_chain(t, fx, "chain_sbx_capable")
	sbx_enable_bridge(fx, "br_1")
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_1")
	task := publish_task(t, fx, chain, "task_sbx_capable")
	testing.expectf(t, task.blocked_on_json == "", "no blocker, got %s", task.blocked_on_json)
	holders := sbx_holders(fx, chain, "task_sbx_capable")
	testing.expect_value(t, len(holders), 1)
	if len(holders) == 1 do testing.expect(t, holders[0] != "inst_coord", "work never goes to the coordinator instance")
}

// Spec §2: a soloist's own task in a sandbox chain goes to a separate sandboxed
// instance of the same agent, never to the coordinating (host-mode) instance.
@(test)
test_sandbox_chain_soloist_task_goes_to_separate_instance :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_soloist")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := sbx_chain(t, fx, "chain_sbx_soloist")
	sbx_enable_bridge(fx, "br_1")
	task := publish_task(t, fx, chain, "task_sbx_soloist", brief = `{"goal":"g","assignee":"agt_c"}`)
	testing.expectf(t, task.blocked_on_json == "", "no blocker, got %s", task.blocked_on_json)
	holders := sbx_holders(fx, chain, "task_sbx_soloist")
	testing.expect_value(t, len(holders), 1)
	if len(holders) == 1 {
		testing.expect(t, holders[0] != "inst_coord", "soloist work goes to another instance")
		inst, found, _ := iface.agent_get_instance(&fx.agents, holders[0])
		testing.expect(t, found && inst.agent_id == "agt_c", "same durable agent")
	}
}

// The grant choke point refuses a host-mode (coordinator) holder in a sandbox
// chain with sandbox_required, and admits it in a host chain.
@(test)
test_sandbox_lease_refusal_for_coordinator_instance :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_refusal")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := sbx_chain(t, fx, "chain_sbx_refusal")
	coord, _, _ := iface.agent_get_instance(&fx.agents, "inst_coord")
	err := sandbox_lease_refusal(&fx.svc, chain, coord)
	testing.expect(t, err.code == .Conflict && strings.contains(err.details_json, `"code":"sandbox_required"`), "coordinator refused in a sandbox chain")
	worker := seed_instance(fx, chain, "inst_sbx_w", "agt_w", "br_1", "idle")
	testing.expect(t, sandbox_lease_refusal(&fx.svc, chain, worker).code == .None, "a sandboxed worker is admitted")
	host := chain
	host.execution_mode = domain.EXECUTION_MODE_HOST
	testing.expect(t, sandbox_lease_refusal(&fx.svc, host, coord).code == .None, "host chains are unchanged")
}

// Default (no mode anywhere) keeps today's behaviour: the coordinator pulls its own agent's work.
@(test)
test_host_chain_soloist_task_still_pulled_by_coordinator :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_host_default")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_sbx_host_default")
	publish_task(t, fx, chain, "task_sbx_host_default", brief = `{"goal":"g","assignee":"agt_c"}`)
	testing.expect_value(t, len(sbx_holders(fx, chain, "task_sbx_host_default")), 0)
}
