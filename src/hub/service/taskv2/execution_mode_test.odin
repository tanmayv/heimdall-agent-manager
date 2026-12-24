package taskv2

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import agent "odin_test:hub/service/agent"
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
sbx_launch_mode :: proc(fx: ^Fixture, id: string) -> string {
	inst, _, _ := iface.agent_get_instance(&fx.agents, id)
	return iface.agent_instance_launch_mode(&fx.agents, inst)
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

// Acceptance 3 through the real grant paths: the coordinator's `lease next` in a
// sandbox chain is refused and no lease row is created for it.
@(test)
test_sandbox_chain_coordinator_lease_next_gets_nothing :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_coord_next")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := sbx_chain(t, fx, "chain_sbx_coord_next")
	publish_task(t, fx, chain, "task_sbx_coord_next", brief = `{"goal":"g","assignee":"agt_c"}`)
	res, nok, _ := lease_next(&fx.svc, inst_auth("inst_coord"), Lease_Next_Input{})
	testing.expect(t, nok, "lease next answers")
	testing.expect(t, res.status != "granted", "the coordinator is not granted the work")
	_, held := lease_of(fx, "inst_coord")
	testing.expect(t, !held, "no lease row for the coordinator")
}

// A worker process already running on the host (started before the chain was
// switched to sandbox) cannot claim work inline: sandbox_required, no lease row.
@(test)
test_sandbox_chain_live_host_worker_claim_refused :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_host_claim")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_sbx_host_claim")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "running")
	// The user switches the chain to sandbox; br_1 cannot sandbox, so the matcher
	// only blocks (no wake grant) and the live host worker tries to claim.
	chain.execution_mode = domain.EXECUTION_MODE_SANDBOX
	chain, _, _ = iface.taskchain_save_chain(&fx.repo, chain)
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_1")
	task := publish_task(t, fx, chain, "task_sbx_host_claim", bridge_pin = "br_1")
	_, claimed, err := lease_claim(&fx.svc, inst_auth("inst_w1"), Lease_Claim_Input{task_id = task.task_id})
	testing.expectf(t, !claimed && strings.contains(err.details_json, `"code":"sandbox_required"`), "host worker refused, got %v %s", claimed, err.details_json)
	_, held := lease_of(fx, "inst_w1")
	testing.expect(t, !held, "no lease row for the host worker")
}

// A wake of a live host-launched worker in a sandbox chain relaunches it (in the
// sandbox) instead of keeping the host process; the launch mode is recorded.
@(test)
test_sandbox_chain_wake_relaunches_live_host_worker :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_relaunch")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_sbx_relaunch")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "running")
	testing.expect_value(t, sbx_launch_mode(fx, "inst_w1"), domain.EXECUTION_MODE_HOST)
	chain.execution_mode = domain.EXECUTION_MODE_SANDBOX
	chain, _, _ = iface.taskchain_save_chain(&fx.repo, chain)
	sbx_enable_bridge(fx, "br_1")
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_1")
	task := publish_task(t, fx, chain, "task_sbx_relaunch", bridge_pin = "br_1")
	testing.expectf(t, task.blocked_on_json == "", "no blocker, got %s", task.blocked_on_json)
	holders := sbx_holders(fx, chain, "task_sbx_relaunch")
	testing.expect_value(t, len(holders), 1)
	if len(holders) == 1 {
		testing.expect_value(t, sbx_launch_mode(fx, holders[0]), domain.EXECUTION_MODE_SANDBOX)
		testing.expect(t, wake_log_has_run(log, holders[0]), "a new (sandboxed) generation is launched, not a kept host child")
	}
}

// A stopped instance being reused on a bridge that cannot sandbox gets the
// visible sandbox_unavailable blocker too (not a silent ready task).
@(test)
test_sandbox_chain_reused_instance_on_incapable_bridge_blocks_visibly :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_reuse_block")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := sbx_chain(t, fx, "chain_sbx_reuse_block")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "stopped")
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_1")
	task := publish_task(t, fx, chain, "task_sbx_reuse_block", bridge_pin = "br_1")
	testing.expectf(t, strings.contains(task.blocked_on_json, `"cause":"sandbox_unavailable"`), "visible blocker, got %s", task.blocked_on_json)
}

// One fail-closed resolver: an inheriting chain is sandboxed when ANY project
// tied to it is, whatever project a given instance (or the coordinator) carries,
// and also when the chain has no coordinator.
@(test)
test_chain_mode_resolution_fails_closed_across_member_projects :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_resolve")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_sbx_resolve")
	_, _, _ = iface.project_save(&log.projects, domain.Project{project_id = "proj_sbx", owner_user_id = "u1", name = "s", slug = "s", execution_mode = domain.EXECUTION_MODE_SANDBOX})
	_, _, _ = iface.project_save(&log.projects, domain.Project{project_id = "proj_host", owner_user_id = "u1", name = "h", slug = "h"})
	member := seed_instance(fx, chain, "inst_member", "agt_w", "br_1", "idle")
	member.project_id = "proj_sbx"
	_, _, _ = iface.agent_save_instance(&fx.agents, member)
	testing.expect_value(t, chain_execution_mode(&fx.svc, chain, ""), domain.EXECUTION_MODE_SANDBOX)
	testing.expect_value(t, chain_execution_mode(&fx.svc, chain, "proj_host"), domain.EXECUTION_MODE_SANDBOX)
	other := seed_instance(fx, chain, "inst_other", "agt_w", "br_1", "idle")
	testing.expect_value(t, agent.instance_execution_mode(&log.service, other), domain.EXECUTION_MODE_SANDBOX)
	coordless := chain
	coordless.coordinator_agent_instance_id = ""
	testing.expect_value(t, chain_execution_mode(&fx.svc, coordless, ""), domain.EXECUTION_MODE_SANDBOX)
	explicit := chain
	explicit.execution_mode = domain.EXECUTION_MODE_HOST
	testing.expect_value(t, chain_execution_mode(&fx.svc, explicit, "proj_sbx"), domain.EXECUTION_MODE_HOST)
}

// Default (no mode anywhere) keeps today's behaviour: the coordinator pulls its own agent's work.
@(test)
test_host_chain_soloist_task_still_pulled_by_coordinator :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_host_default")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_sbx_host_default")
	// Off by default (merge to main): nothing set on the chain or a project
	// resolves to host, so local launches are unchanged.
	testing.expect_value(t, chain.execution_mode, "")
	testing.expect_value(t, chain_execution_mode(&fx.svc, chain, ""), domain.EXECUTION_MODE_HOST)
	publish_task(t, fx, chain, "task_sbx_host_default", brief = `{"goal":"g","assignee":"agt_c"}`)
	testing.expect_value(t, len(sbx_holders(fx, chain, "task_sbx_host_default")), 0)
}

// The launch-mode row is bound to a generation: a row for an older run_count
// reads as host, and a start that fails before its row is saved never relabels
// the live host process (review round 2, blocker).
@(test)
test_launch_mode_is_bound_to_generation_and_failed_start_keeps_host :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_generation")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := sbx_chain(t, fx, "chain_sbx_generation")
	w := seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "running")
	// A relaunch that fails (bridge cannot sandbox) leaves the live host process host.
	_, err := agent.start_begin(&log.service, user_auth(), "inst_w1", {if_live = .Relaunch, reason = .User_Restart})
	testing.expect(t, err.code != .None, "start refused on an incapable bridge")
	testing.expect_value(t, sbx_launch_mode(fx, "inst_w1"), domain.EXECUTION_MODE_HOST)
	// A sandbox row for this generation reads sandbox; the next generation does not inherit it.
	_ = iface.agent_set_instance_launch_mode(&fx.agents, "u1", "inst_w1", domain.EXECUTION_MODE_SANDBOX, w.run_count, "now")
	testing.expect_value(t, sbx_launch_mode(fx, "inst_w1"), domain.EXECUTION_MODE_SANDBOX)
	w.run_count += 1
	_, _, _ = iface.agent_save_instance(&fx.agents, w)
	testing.expect_value(t, sbx_launch_mode(fx, "inst_w1"), domain.EXECUTION_MODE_HOST)
}

// Review round 2, major: a connector or agent cannot lower a sandboxed chain by
// moving its only member to a host project; an inherited sandbox is pinned on
// the chain at the first launch.
@(test)
test_sandbox_chain_cannot_be_lowered_by_instance_project_change :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "sbx_lower")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_sbx_lower")
	_, _, _ = iface.project_save(&log.projects, domain.Project{project_id = "proj_sbx2", owner_user_id = "u1", name = "s", slug = "s2", execution_mode = domain.EXECUTION_MODE_SANDBOX})
	coord, _, _ := iface.agent_get_instance(&fx.agents, "inst_coord")
	coord.project_id = "proj_sbx2"
	_, _, _ = iface.agent_save_instance(&fx.agents, coord)
	testing.expect_value(t, chain_execution_mode(&fx.svc, chain, ""), domain.EXECUTION_MODE_SANDBOX)
	connector := contracts.Auth_Context{kind = .Internal_User, user_id = "u1", mcp_grant_id = "grant_x"}
	_, rok, rerr := agent.begin_instance_reconfiguration(&log.service, connector, "inst_coord", agent.Reconfigure_Operation_Input{bridge_id = "br_1", project_id = "", provider = "claude", model = "claude-opus-5-5", idempotency_key = "k1"})
	testing.expect(t, !rok && rerr.code == .Forbidden && strings.contains(rerr.details_json, `"code":"user_only"`), "connector cannot move the only member out of the sandbox project")
	agent_auth := inst_auth("inst_coord")
	_, aok, aerr := agent.begin_instance_reconfiguration(&log.service, agent_auth, "inst_coord", agent.Reconfigure_Operation_Input{bridge_id = "br_1", project_id = "", provider = "claude", model = "claude-opus-5-5", idempotency_key = "k2"})
	testing.expect(t, !aok && aerr.code == .Forbidden, "the agent itself cannot either")
	// The first launch pins the inherited sandbox mode onto the chain.
	w := seed_instance(fx, chain, "inst_pin", "agt_w", "br_1", "stopped")
	_, _ = agent.start_begin(&log.service, user_auth(), w.agent_instance_id, {if_live = .Relaunch, reason = .User_Restart})
	pinned, _, _ := iface.taskchain_get_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, pinned.execution_mode, domain.EXECUTION_MODE_SANDBOX)
}
