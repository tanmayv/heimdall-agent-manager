package taskv2

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import project "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"

// A Hub restart with an unconfirmed wake (N1). The stored bridge status still
// reads online, no bridge is connected and no process is observed yet; a send
// to a disconnected bridge fails, as the real sink does.

@(private = "file")
restart_seed :: proc(t: ^testing.T, fx: ^Fixture, chain_id: string, kept: bool) -> (domain.Task_Lease, bool) {
	chain := seed_live_chain(t, fx, chain_id)
	seed_fleet(fx, chain, "agt_w")
	inst := seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "running" if kept else "stopped")
	inst.run_count = 7
	_, _, _ = iface.agent_save_instance(&fx.agents, inst)
	_ = publish_task(t, fx, chain, "task_1")
	lease, held := lease_of(fx, "inst_w1")
	return lease, testing.expect(t, held && lease.confirmed_at == "" && lease.phase == domain.LEASE_PHASE_ACTIVE, "unconfirmed wake")
}

@(private = "file")
restart_send :: proc(ctx: rawptr, cmd: project.Runtime_Command) -> (bool, domain.Domain_Error) {
	if project.bridge_runtime_registry_has_live((^project.Bridge_Runtime_Registry)(ctx), cmd.bridge_id) do return true, {}
	return false, domain.domain_error(.Bridge_Offline, "bridge is not connected")
}

@(private = "file")
restart_hub :: proc(fx: ^Fixture, log: ^Wake_Log) {
	project.bridge_runtime_registry_mark_offline(&log.registry, "br_1", 0)
	sink := project.Bridge_Command_Sink{ctx = &log.registry, send_runtime_command = restart_send}
	fx.svc.bridge_command_sink = sink
	log.service.bridge_command_sink = sink
	for &timer in fx.svc.timers.heap do timer_destroy(&timer)
	clear(&fx.svc.timers.heap)
	fx.svc.fixture_process_fact = proc(_: domain.Agent_Instance) -> agent.Agent_Liveness { return {reason = .not_observed} }
	// The agent service reads its real (cold) cache: lease_fixture fakes both.
	log.service.fixture_start_fact = nil
	wake_log_reset(log)
	boot(&fx.svc)
}

@(private = "file")
restart_reconnect :: proc(fx: ^Fixture, log: ^Wake_Log) {
	_, _, _ = project.bridge_runtime_registry_accept_live(&log.registry, "br_1", false, "", "u1")
	wake_log_reset(log)
	on_bridge_hello(&fx.svc, "br_1", nil)
}

@(private = "file")
restart_fire :: proc(fx: ^Fixture, seconds: i64) {
	fixture_advance(fx, seconds)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
}

@(private = "file")
restart_expect_kept :: proc(t: ^testing.T, fx: ^Fixture, lease: domain.Task_Lease, run_count: int, what: string) {
	current, held := lease_of(fx, "inst_w1")
	testing.expectf(t, held && current.lease_id == lease.lease_id && current.phase == domain.LEASE_PHASE_ACTIVE, "%s: same active lease", what)
	testing.expectf(t, get_task(fx, "task_1").state == .In_Progress, "%s: ticket not parked", what)
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	testing.expectf(t, inst.run_count == run_count, "%s: run_count %d want %d", what, inst.run_count, run_count)
	testing.expectf(t, count_events(fx, "task_1", EV_BLOCKED) == 0, "%s: never blocked", what)
}

@(private = "file")
restart_block_cause :: proc(fx: ^Fixture) -> (cause: string, blocked: bool) {
	raw := get_task(fx, "task_1").blocked_on_json
	return jsonx.extract_string(raw, "cause", "", true, context.temp_allocator), is_agent_not_running_block(raw)
}

@(test)
test_hub_restart_resends_unconfirmed_wake_once_on_reconnect :: proc(t: ^testing.T) {
	for kept in ([]bool{false, true}) {
		fx, log, ok := lease_fixture(t, "t_restart_wake")
		defer lease_fixture_close(fx, log)
		if !ok do return
		lease, seeded := restart_seed(t, fx, "chain_restart_wake", kept)
		if !seeded do return
		run_count := 7 if kept else 8
		restart_hub(fx, log)
		testing.expect(t, bridge_online(&fx.svc, "br_1"), "the stored status survives the restart")
		testing.expect_value(t, len(log.cmds), 0)
		restart_expect_kept(t, fx, lease, run_count, "boot")
		restart_fire(fx, 30)
		testing.expect_value(t, len(log.cmds), 0)
		restart_reconnect(fx, log)
		if testing.expect_value(t, len(log.cmds), 1) {
			testing.expect(t, wake_log_has_run(log, "inst_w1"), "the wake is re-sent")
			testing.expect(t, strings.contains(log.cmds[0].body_json, lease.lease_id), "on the same lease")
			testing.expect(t, strings.contains(log.cmds[0].body_json, fmt.tprintf(`"run_count":%d`, run_count)), "on the same generation")
		}
		restart_expect_kept(t, fx, lease, run_count, "reconnect")
		inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
		on_start_success(&fx.svc, inst)
		confirmed, _ := lease_of(fx, "inst_w1")
		testing.expect(t, confirmed.confirmed_at != "", "the live agent confirms")
		restart_fire(fx, GRANT_UNCONFIRMED_SECONDS * 3)
		restart_expect_kept(t, fx, lease, run_count, "confirmed")
	}
}

// The delivery retry was already spent and the Hub was down past the deadline:
// the overdue timer neither sends nor parks before the bridge is back, and the
// reconnect leaves the holder a full window.
@(test)
test_hub_restart_overdue_wake_timer_waits_for_reconnect :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_restart_timer")
	defer lease_fixture_close(fx, log)
	if !ok do return
	lease, seeded := restart_seed(t, fx, "chain_restart_timer", true)
	if !seeded do return
	restart_fire(fx, GRANT_UNCONFIRMED_SECONDS + 1)
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_RESENT), 1)
	fixture_advance(fx, GRANT_UNCONFIRMED_SECONDS * 2)
	restart_hub(fx, log)
	restart_fire(fx, 1)
	restart_expect_kept(t, fx, lease, 7, "first tick")
	restart_fire(fx, GRANT_UNCONFIRMED_SECONDS + 1)
	testing.expect_value(t, len(log.cmds), 0)
	restart_expect_kept(t, fx, lease, 7, "due while away")
	restart_fire(fx, GRANT_UNCONFIRMED_SECONDS - 5)
	restart_reconnect(fx, log)
	testing.expect_value(t, len(log.cmds), 1)
	restart_fire(fx, 10)
	restart_expect_kept(t, fx, lease, 7, "just reconnected")
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_RESENT), 1)
	// A holder that still says nothing on a connected bridge is parked.
	restart_fire(fx, GRANT_UNCONFIRMED_SECONDS + 1)
	cause, blocked := restart_block_cause(fx)
	testing.expect(t, blocked && cause == "", "silent holder is parked")
}

@(test)
test_hub_restart_absent_bridge_blocks_until_reconnect :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_restart_away")
	defer lease_fixture_close(fx, log)
	if !ok do return
	fx.svc.recovery_tasks = true
	lease, seeded := restart_seed(t, fx, "chain_restart_away", true)
	if !seeded do return
	restart_hub(fx, log)
	restart_fire(fx, GRANT_UNCONFIRMED_SECONDS + 1)
	restart_expect_kept(t, fx, lease, 7, "one window")
	restart_fire(fx, GRANT_UNCONFIRMED_SECONDS + 1)
	cause, blocked := restart_block_cause(fx)
	testing.expect(t, blocked && cause == "bridge_offline", "parked on the bridge's absence")
	testing.expect_value(t, len(log.cmds), 0)
	// Recovery must not take the stored status for a reconnect either.
	for _ in 0 ..< 4 do restart_fire(fx, RECOVERY_GRACE_SECONDS + 1)
	cause, blocked = restart_block_cause(fx)
	testing.expect(t, blocked && cause == "bridge_offline", "stays parked while the bridge is away")
	testing.expect_value(t, len(log.cmds), 0)
	fx.svc.fixture_process_fact = fixture_process_fact
	restart_reconnect(fx, log)
	_, blocked = restart_block_cause(fx)
	testing.expect(t, !blocked, "the reconnect clears it")
	again, held := lease_of(fx, "inst_w1")
	testing.expect(t, held && again.phase == domain.LEASE_PHASE_ACTIVE, "the same agent holds the ticket")
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.In_Progress)
}

// Evidence that the launched child exited outranks the reconnect: nothing is
// sent, and the block is not the bridge's, so no reconnect clears it.
@(test)
test_hub_restart_still_parks_a_dead_agent :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_restart_dead")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_, seeded := restart_seed(t, fx, "chain_restart_dead", false)
	if !seeded do return
	testing.expect(t, exec_ok(t, fx, "UPDATE agent_instances SET runtime_status='failed',status_message='pty_child_exited',stopped_at='2026-11-30T00:00:00Z' WHERE agent_instance_id='inst_w1';"))
	restart_hub(fx, log)
	testing.expect_value(t, len(log.cmds), 0)
	restart_reconnect(fx, log)
	testing.expect(t, !wake_log_has_run(log, "inst_w1"), "an ended generation is not re-sent")
	cause, blocked := restart_block_cause(fx)
	testing.expect(t, blocked && cause == "", "dead agent parked")
	restart_reconnect(fx, log)
	_, blocked = restart_block_cause(fx)
	testing.expect(t, blocked, "another reconnect does not clear it")
}

// A send that fails because the bridge is gone is the bridge's absence even
// when the stored status reads online.
@(test)
test_failed_send_to_disconnected_bridge_blocks_until_reconnect :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_restart_cause")
	defer lease_fixture_close(fx, log)
	if !ok do return
	lease, seeded := restart_seed(t, fx, "chain_restart_cause", true)
	if !seeded do return
	restart_hub(fx, log)
	on_dispatch_failed(&fx.svc, lease.lease_id, "bridge is not connected")
	cause, blocked := restart_block_cause(fx)
	testing.expect(t, blocked && cause == "bridge_offline", cause)
	fx.svc.fixture_process_fact = fixture_process_fact
	restart_reconnect(fx, log)
	_, blocked = restart_block_cause(fx)
	testing.expect(t, !blocked, "the reconnect clears it")
}

// The boot match with no connected bridge sends nothing, parks nothing and
// grants nothing; the reconnect grants the ready ticket.
@(test)
test_hub_restart_boot_match_sends_nothing_before_reconnect :: proc(t: ^testing.T) {
	for status in ([]string{"running", "stopped"}) {
		fx, log, ok := lease_fixture(t, "t_restart_match")
		defer lease_fixture_close(fx, log)
		if !ok do return
		chain := seed_live_chain(t, fx, "chain_restart_match")
		_ = publish_task(t, fx, chain, "task_1")
		seed_fleet(fx, chain, "agt_w")
		inst := seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", status)
		inst.run_count = 7
		if status == "stopped" { inst.status_message = "pty_stop_confirmed"; inst.stopped_at = inst.created_at }
		_, _, _ = iface.agent_save_instance(&fx.agents, inst)
		restart_hub(fx, log)
		fx.svc.fixture_process_fact = nil // the real cache: only durable stop evidence is known
		testing.expect_value(t, len(log.cmds), 0)
		_, held := lease_of(fx, "inst_w1")
		testing.expectf(t, !held, "%s: no grant", status)
		testing.expectf(t, get_task(fx, "task_1").state == .Ready, "%s: still ready", status)
		testing.expect_value(t, count_events(fx, "task_1", EV_BLOCKED), 0)
		// Once more with the evidence the Hub really has at boot.
		boot(&fx.svc)
		testing.expect_value(t, len(log.cmds), 0)
		_, held = lease_of(fx, "inst_w1")
		testing.expectf(t, !held, "%s: no grant on real evidence", status)
		testing.expect_value(t, count_events(fx, "task_1", EV_BLOCKED), 0)
		fx.svc.fixture_process_fact = fixture_process_fact
		restart_reconnect(fx, log)
		testing.expectf(t, wake_log_has_run(log, "inst_w1"), "%s: granted on reconnect", status)
	}
}
