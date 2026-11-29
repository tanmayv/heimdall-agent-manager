package taskv2

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import project "odin_test:hub/service/project"

@(private = "file")
idle_marker_reason :: proc(fx: ^Fixture, id: string) -> string {
	inst, _, _ := iface.agent_get_instance(&fx.agents, id)
	return inst.stop_reason
}

@(private = "file")
idle_marker_seed :: proc(t: ^testing.T, fx: ^Fixture, tag: string) -> domain.Task_Chain {
	chain := seed_live_chain(t, fx, tag)
	seed_fleet(fx, chain, "agt_w", idle_ttl = 120)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	inst.run_count = 4
	_, _, _ = iface.agent_save_instance(&fx.agents, inst)
	mark_instance_idle_for_test(fx, "inst_w1")
	return chain
}

@(private = "file")
mark_instance_idle_for_test :: proc(fx: ^Fixture, id: string) {
	u, ok, _ := begin_uow(&fx.svc)
	if !ok do return
	mark_instance_idle(&fx.svc, &u, id, fx.clock.now(fx.clock.ctx))
	_, _ = end_uow(&fx.svc, &u, true)
}

// Hub boot, 2026-11-29 08:48 UTC: the stored bridge status still read online,
// no bridge was connected and nothing was observed yet. The idle timer must
// not record a stop it cannot deliver.
@(test)
test_idle_ttl_records_no_stop_for_a_disconnected_bridge :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_idle_boot")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = idle_marker_seed(t, fx, "chain_idle_boot")
	fx.svc.fixture_process_fact = proc(_: domain.Agent_Instance) -> agent.Agent_Liveness { return {reason = .not_observed} }
	project.bridge_runtime_registry_mark_offline(&log.registry, "br_1", 0)
	testing.expect(t, bridge_online(&fx.svc, "br_1"), "the stored status survives the restart")
	rebuild_timers(&fx.svc)
	wake_log_reset(log)
	fixture_advance(fx, 121)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"))
	testing.expect_value(t, idle_marker_reason(fx, "inst_w1"), "")
	// Connected again, the same window still ends in a stop.
	set_bridge_status(fx, "br_1", true)
	rebuild_timers(&fx.svc)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect(t, wake_log_has_stop(log, "inst_w1"))
	testing.expect_value(t, idle_marker_reason(fx, "inst_w1"), "idle_ttl")
}

// A stop that never reached its bridge leaves no idle marker; one that may have
// been delivered keeps it, and so does a completion fence.
@(test)
test_undelivered_idle_stop_withdraws_its_marker :: proc(t: ^testing.T) {
	Case :: struct { tag: string, reason: agent.Stop_Reason, code: domain.Error_Code, want: string }
	for c in ([]Case{
		{"t_idle_offline", agent.STOP_IDLE_TTL, .Bridge_Offline, ""},
		{"t_idle_ambiguous", agent.STOP_IDLE_TTL, .Bridge_Timeout, "idle_ttl"},
		{"t_done_offline", agent.STOP_TASK_COMPLETED, .Bridge_Offline, "task_completed"},
	}) {
		fx, log, ok := lease_fixture(t, c.tag)
		defer lease_fixture_close(fx, log)
		if !ok do return
		_ = idle_marker_seed(t, fx, c.tag)
		code := c.code
		fx.svc.bridge_command_sink = {ctx = &code, send_runtime_command = proc(ctx: rawptr, _: project.Runtime_Command) -> (bool, domain.Domain_Error) {
			return false, domain.domain_error((^domain.Error_Code)(ctx)^, "not sent")
		}}
		inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
		u, begun, _ := begin_uow(&fx.svc)
		if !testing.expect(t, begun) do return
		queued, _ := stop_instance_in_uow(&fx.svc, &u, inst, inst.chain_id, c.reason, reported_live = true)
		testing.expect(t, queued)
		_, _ = end_uow(&fx.svc, &u, true)
		testing.expectf(t, idle_marker_reason(fx, "inst_w1") == c.want, "%s: stop_reason=%q want %q", c.tag, idle_marker_reason(fx, "inst_w1"), c.want)
	}
}
