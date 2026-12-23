package taskv2

import "core:fmt"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import project "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"

// Bridge roster-loss hints (agent/roster_loss_hint.odin, drain_roster_loss_hints): a hint only
// asks for the existing generation-bound probe; only the probe's absence answer projects a row.

@(private = "file")
Roster_Probe :: struct {
	state:     string, // "absent" | "alive" | anything else: no answer
	run_count: int,    // the run the bridge answers for
	epoch:     string,
	calls:     int,
	terminals: int,
}

@(private = "file")
roster_probe_send :: proc(ctx: rawptr, command: project.Runtime_Command, _: int) -> (string, bool, domain.Domain_Error) {
	p := (^Roster_Probe)(ctx)
	p.calls += 1
	id := jsonx.extract_string(command.body_json, "agent_instance_id", "", true, context.temp_allocator)
	switch p.state {
	case "absent":
		return fmt.aprintf(`{{"command_id":"%s","ok":true,"payload":{{"result":{{"agent_instance_id":"%s","state":"absent","source":"os_identity_gone","pid":0,"run_count":%d,"launch_epoch":"%s"}}}}}}`, command.command_id, id, p.run_count, p.epoch), true, {}
	case "alive":
		return fmt.aprintf(`{{"command_id":"%s","ok":true,"payload":{{"result":{{"agent_instance_id":"%s","state":"alive","pid":42,"run_count":%d,"launch_epoch":"%s"}}}}}}`, command.command_id, id, p.run_count, p.epoch), true, {}
	}
	return "", false, domain.domain_error(.Bridge_Timeout, "mock timeout")
}

@(private = "file")
roster_probe_service :: proc(fx: ^Fixture, probe: ^Roster_Probe) -> agent.Agent_Service {
	return agent.Agent_Service{
		ids = &fx.ids, agents = &fx.agents, clock = &fx.clock,
		bridge_command_sink = {ctx = probe, send_runtime_command_wait = roster_probe_send},
		hooks = {ctx = probe, on_terminal = proc(ctx: rawptr, _: string) { (^Roster_Probe)(ctx).terminals += 1 }},
	}
}

// Lets the same run be hinted again (the rate limit is covered in the agent package).
@(private = "file")
roster_hints_age :: proc(service: ^agent.Agent_Service) {
	for &row in service.roster_loss_hints.seen do if row.used do row.at._nsec -= i64(agent.ROSTER_LOSS_HINT_INTERVAL) + 1
}

@(private = "file")
roster_row :: proc(fx: ^Fixture, id: string) -> (status, message: string, run: int, stopped: bool) {
	inst, found, _ := iface.agent_get_instance(&fx.agents, id)
	if !found do return
	defer domain.agent_instance_destroy(&inst)
	return fmt.tprint(inst.runtime_status), fmt.tprint(inst.status_message), inst.run_count, inst.stopped_at != ""
}

// The saved row shares the read row's strings; the fixture's existing tests leave both to it.
@(private = "file")
roster_set_run :: proc(fx: ^Fixture, id: string, run: int) {
	inst, found, _ := iface.agent_get_instance(&fx.agents, id)
	if !found do return
	inst.run_count = run
	_, _, _ = iface.agent_save_instance(&fx.agents, inst)
}

@(test)
test_roster_loss_hint_projects_an_unleased_run_only_through_the_probe :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "roster_loss")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_rl")
	seed_instance(fx, chain, "inst_rl", "agt_w", "br_1", "running")
	roster_set_run(fx, "inst_rl", 2)
	probe := Roster_Probe{run_count = 2}
	service := roster_probe_service(fx, &probe)
	fx.svc.agent_service = &service
	defer agent.roster_loss_hints_destroy(&service)
	Q :: agent.Roster_Loss_Hint_Result.Queued

	// A live child: the probe runs, nothing changes.
	probe.state = "alive"
	testing.expect_value(t, agent.note_roster_loss_hint(&service, "br_1", "inst_rl", 2), Q)
	drain_roster_loss_hints(&fx.svc)
	testing.expect_value(t, probe.calls, 1)
	status, message, _, stopped := roster_row(fx, "inst_rl")
	testing.expect(t, status == "running" && !stopped, status)

	// No answer, or an absence the bridge reports for another run: nothing changes.
	for state in ([]string{"timeout", "absent"}) {
		probe.state = state
		probe.run_count = 1 if state == "absent" else 2
		roster_hints_age(&service)
		testing.expect_value(t, agent.note_roster_loss_hint(&service, "br_1", "inst_rl", 2), Q)
		drain_roster_loss_hints(&fx.svc)
		status, _, _, stopped = roster_row(fx, "inst_rl")
		testing.expect(t, status == "running" && !stopped, state)
	}
	testing.expect_value(t, probe.calls, 3)
	probe.run_count = 2

	// Hints for an older or newer run, or from another bridge, are dropped; a hint the row
	// outgrew before the drain asks nothing.
	testing.expect_value(t, agent.note_roster_loss_hint(&service, "br_1", "inst_rl", 1), agent.Roster_Loss_Hint_Result.Ignored)
	testing.expect_value(t, agent.note_roster_loss_hint(&service, "br_1", "inst_rl", 3), agent.Roster_Loss_Hint_Result.Ignored)
	testing.expect_value(t, agent.note_roster_loss_hint(&service, "br_2", "inst_rl", 2), agent.Roster_Loss_Hint_Result.Ignored)
	roster_hints_age(&service)
	testing.expect_value(t, agent.note_roster_loss_hint(&service, "br_1", "inst_rl", 2), Q)
	roster_set_run(fx, "inst_rl", 3)
	drain_roster_loss_hints(&fx.svc)
	testing.expect_value(t, probe.calls, 3)
	status, _, _, stopped = roster_row(fx, "inst_rl")
	testing.expect(t, status == "running" && !stopped, status)

	// The generation-bound probe proves the current run (now 3) gone: the row is projected exited
	// and reported terminal once.
	probe.state, probe.run_count = "absent", 3
	testing.expect_value(t, agent.note_roster_loss_hint(&service, "br_1", "inst_rl", 3), Q)
	drain_roster_loss_hints(&fx.svc)
	testing.expect_value(t, probe.calls, 4)
	run: int
	status, message, run, stopped = roster_row(fx, "inst_rl")
	testing.expect(t, status == "stopped" && message == "missing_from_pty_roster" && run == 3 && stopped, fmt.tprint(status, message, run))
	testing.expect_value(t, probe.terminals, 1)

	// A repeat for the now-terminal row is dropped: idempotent.
	roster_hints_age(&service)
	testing.expect_value(t, agent.note_roster_loss_hint(&service, "br_1", "inst_rl", 3), agent.Roster_Loss_Hint_Result.Ignored)
	drain_roster_loss_hints(&fx.svc)
	testing.expect_value(t, probe.calls, 4)
	testing.expect_value(t, probe.terminals, 1)
}

// A lease holder's hint goes to the existing terminal probe and its claim rules: a confirmed
// holder proven absent is released through that path, not projected by the hint drain.
@(test)
test_roster_loss_hint_for_a_holder_uses_the_terminal_probe :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "roster_loss_holder")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_rlh")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "running")
	_ = publish_task(t, fx, chain, "task_rlh")
	confirm_holder(fx, "inst_w1")
	original, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held && original.confirmed_at != "", "confirmed lease fixture") do return
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	if inst.run_count == 0 do roster_set_run(fx, "inst_w1", 1)
	_, _, run, _ := roster_row(fx, "inst_w1")
	status, _, _, _ := roster_row(fx, "inst_w1")
	if !testing.expect(t, agent.roster_loss_hint_eligible({run_count = run, runtime_status = status}), status) do return

	probe := Roster_Probe{state = "absent", run_count = run, epoch = inst.launch_epoch}
	service := roster_probe_service(fx, &probe)
	fx.svc.agent_service = &service
	defer agent.roster_loss_hints_destroy(&service)
	testing.expect_value(t, agent.note_roster_loss_hint(&service, "br_1", "inst_w1", run), agent.Roster_Loss_Hint_Result.Queued)
	drain_roster_loss_hints(&fx.svc)
	testing.expect_value(t, probe.calls, 0) // the hint drain leaves holders to the terminal probe
	drain_instance_terminal_probes(&fx.svc)
	testing.expect_value(t, probe.calls, 1)
	current, current_held := lease_of(fx, "inst_w1")
	testing.expect(t, current_held && current.lease_id == original.lease_id && current.phase == domain.LEASE_PHASE_WAITING, "confirmed absence parks the same claim")
	testing.expect(t, is_agent_not_running_block(get_task(fx, "task_rlh").blocked_on_json))
	_, message, _, stopped := roster_row(fx, "inst_w1")
	testing.expect(t, message == "missing_from_pty_roster" && stopped, message)
}
