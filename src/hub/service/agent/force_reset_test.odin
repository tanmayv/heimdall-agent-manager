package agent

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import project_service "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"

@(private = "file")
Force_Fixture :: struct {
	h: ^Start_Test,
	t: ^testing.T,
	local_run: int,
	fail: string,             // wire cause the Bridge answers with
	timeout, bad_receipt: bool,
	during: string,           // SQL run while the Hub waits
	reenter: bool,            // a second request arrives during the wait
	sent: [dynamic]string,
	user_stops: int,
	reentered: domain.Error_Code,
}
@(private = "file")
ff: Force_Fixture

@(private = "file")
force_wait :: proc(_: rawptr, command: project_service.Runtime_Command, _: int) -> (string, bool, domain.Domain_Error) {
	h := ff.h
	if !sync.mutex_try_lock(&h.service.reconfiguration_mutex) do return "", false, domain.domain_error(.Internal_Error, "waited under the lifecycle lock")
	sync.mutex_unlock(&h.service.reconfiguration_mutex)
	append(&ff.sent, strings.clone(command.body_json, h.allocator))
	if ff.during != "" do start_test_sql(ff.t, h, ff.during)
	if ff.reenter {
		_, again, err := force_restart_instance(&h.service, start_test_auth(), "inst")
		testing.expect(ff.t, !again)
		ff.reentered = err.code
	}
	if ff.timeout do return "", false, domain.domain_error(.Bridge_Timeout, "no reply")
	if ff.fail != "" do return strings.clone(fmt.tprintf(`{{"type":"command_result","ok":false,"command_id":"%s","payload":{{"status":"failed"}},"error":{{"code":"conflict","class":"fatal","cause":"%s","message":"not proven"}}}}`, command.command_id, ff.fail)), true, {}
	id := "other" if ff.bad_receipt else "inst"
	return strings.clone(fmt.tprintf(`{{"type":"command_result","ok":true,"command_id":"%s","payload":{{"status":"succeeded","result":{{"agent_instance_id":"%s","runtime_status":"stopped","outcome":"killed","local_run_count":%d}}}}}}`, command.command_id, id, ff.local_run)), true, {}
}

@(private = "file")
force_setup :: proc(t: ^testing.T, h: ^Start_Test, capable := true) {
	ff = {h = h, t = t}
	ff.sent = make([dynamic]string, h.allocator)
	h.service.bridge_command_sink.send_runtime_command_wait = force_wait
	// Liveness can never confirm this process: force must not ask.
	h.service.fixture_start_fact = proc(_: domain.Agent_Instance) -> Agent_Liveness { return {reason = .stale_process_generation, pid = 42} }
	h.service.hooks.ctx = h
	h.service.hooks.on_user_stopped = proc(_: rawptr, _: string) { ff.user_stops += 1 }
	features := contracts.BRIDGE_FEATURE_FORCE_RESET_AGENT_V1 if capable else "start_agent_v1"
	start_test_sql(t, h, fmt.tprintf(`UPDATE bridges SET capabilities_json='{{"features":["%s"]}}'; UPDATE agent_instances SET runtime_status='running', startup_status='ready', stop_reason='idle_ttl', launch_epoch='epoch_other', last_error_json='{{"code":"x"}}', current_task_id='task_1';`, features))
}

@(private = "file")
force_command_type :: proc(i: int) -> string { return jsonx.extract_string(ff.sent[i], "type", "", true, context.temp_allocator) }

@(test)
test_force_stop_needs_no_liveness_and_clears_markers :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		force_setup(t, h)
		_, ordinary, err := stop_instance_confirmed(&h.service, start_test_auth(), "inst", {})
		testing.expect(t, !ordinary && strings.contains(err.message, "could not confirm"), "the ordinary stop is stuck on this process")
		ff.local_run = 9
		row, ok, force_err := force_stop_instance(&h.service, start_test_auth(), "inst")
		if !testing.expect(t, ok, force_err.message) do return
		testing.expect_value(t, len(ff.sent), 1)
		testing.expect_value(t, force_command_type(0), contracts.FORCE_RESET_AGENT_COMMAND)
		testing.expect(t, !strings.contains(ff.sent[0], "expected_"), "no run or pid fence")
		testing.expect(t, strings.contains(ff.sent[0], `"run_count":3`), "the Bridge revokes the Hub's run")
		testing.expect_value(t, row.runtime_status, "stopped")
		testing.expect_value(t, row.status_message, "pty_stop_confirmed")
		testing.expect_value(t, row.stop_reason, "user_force_stop")
		testing.expect_value(t, row.stopped_by, STOPPED_BY_USER)
		testing.expect_value(t, row.last_error_json, "")
		testing.expect_value(t, row.run_count, 9)
		testing.expect_value(t, ff.user_stops, 1)
		// A later start opens a run the Bridge cannot call superseded.
		h.service.fixture_start_fact = nil
		started, start_ok, start_err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
		testing.expect(t, start_ok, start_err.message)
		testing.expect_value(t, started.run_count, 10)
		testing.expect_value(t, start_test_row(t, h).stop_reason, "")
	})
}

@(test)
test_force_restart_resets_then_starts_a_new_run :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		force_setup(t, h)
		ff.local_run = 3
		ff.reenter = true
		row, ok, err := force_restart_instance(&h.service, start_test_auth(), "inst")
		if !testing.expect(t, ok, err.message) do return
		testing.expect_value(t, ff.reentered, domain.Error_Code.Conflict)
		testing.expect_value(t, len(ff.sent), 1)
		testing.expect_value(t, len(h.commands), 1)
		testing.expect_value(t, jsonx.extract_string(h.commands[0], "type", "", true, context.temp_allocator), "launch_agent")
		testing.expect_value(t, row.run_count, 4)
		testing.expect_value(t, row.runtime_status, "launching")
		testing.expect_value(t, ff.user_stops, 0)
		stored := start_test_row(t, h)
		testing.expect_value(t, stored.current_task_id, "task_1")
		testing.expect_value(t, stored.stopped_by, "")
		testing.expect_value(t, stored.stop_reason, "")
		// The guard is released: the next restart runs again, also from stopped.
		ff.reenter = false
		start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='stopped', stopped_by='user';")
		again, again_ok, again_err := force_restart_instance(&h.service, start_test_auth(), "inst")
		testing.expect(t, again_ok, again_err.message)
		testing.expect_value(t, again.run_count, 5)
	})
}

@(test)
test_force_restart_start_failure_leaves_a_startable_stop :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		force_setup(t, h)
		start_test_sql(t, h, "UPDATE bridge_provider_settings SET enabled=0;")
		row, ok, err := force_restart_instance(&h.service, start_test_auth(), "inst")
		testing.expect(t, !ok && err.code != .None)
		testing.expect_value(t, row.runtime_status, "stopped")
		stored := start_test_row(t, h)
		testing.expect_value(t, stored.runtime_status, "stopped")
		testing.expect_value(t, stored.run_count, 3)
		start_test_sql(t, h, "UPDATE bridge_provider_settings SET enabled=1;")
		h.service.fixture_start_fact = nil
		_, started, start_err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
		testing.expect(t, started, start_err.message)
	})
}

@(test)
test_force_stop_without_proof_changes_nothing :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		Case :: struct { name: string, fail: string, timeout, bad_receipt: bool, during: string, code: domain.Error_Code }
		for c in ([]Case{
			{"unproven", "force_stop_unverified", false, false, "", .Conflict},
			{"timeout", "", true, false, "", .Bridge_Timeout},
			{"receipt for another instance", "", false, true, "", .Conflict},
			{"a new run started meanwhile", "", false, false, "UPDATE agent_instances SET run_count=run_count+1;", .Conflict},
			{"moved meanwhile", "", false, false, "UPDATE agent_instances SET configuration_revision=configuration_revision+1;", .Conflict},
		}) {
			force_setup(t, h)
			ff.fail, ff.timeout, ff.bad_receipt, ff.during = c.fail, c.timeout, c.bad_receipt, c.during
			_, ok, err := force_stop_instance(&h.service, start_test_auth(), "inst")
			testing.expectf(t, !ok && err.code == c.code, "%s: %v %s", c.name, err.code, err.message)
			row := start_test_row(t, h)
			testing.expectf(t, row.runtime_status == "running" && row.stopped_by == "" && ff.user_stops == 0, "%s: row changed to %s", c.name, row.runtime_status)
		}
		// Another owner never reaches the Bridge.
		force_setup(t, h)
		_, allowed, foreign_err := force_stop_instance(&h.service, {kind = .Session, user_id = "intruder"}, "inst")
		testing.expect(t, !allowed && foreign_err.code == .Not_Found)
		testing.expect_value(t, len(ff.sent), 0)
		// An offline Bridge is refused: a copy may still run there.
		project_service.bridge_runtime_registry_mark_offline(&h.registry, "brg", 0)
		for restart in ([]bool{false, true}) {
			ok: bool; err: domain.Domain_Error
			if restart { _, ok, err = force_restart_instance(&h.service, start_test_auth(), "inst") } else { _, ok, err = force_stop_instance(&h.service, start_test_auth(), "inst") }
			testing.expect(t, !ok && err.code == .Bridge_Offline)
		}
		testing.expect_value(t, len(ff.sent), 0)
		testing.expect_value(t, start_test_row(t, h).runtime_status, "running")
	})
}

@(test)
test_force_stop_on_an_older_bridge_uses_the_unfenced_stop :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		force_setup(t, h, capable = false)
		row, ok, err := force_stop_instance(&h.service, start_test_auth(), "inst")
		if !testing.expect(t, ok, err.message) do return
		testing.expect_value(t, force_command_type(0), "stop_agent")
		testing.expect(t, strings.contains(ff.sent[0], `"force":true`) && !strings.contains(ff.sent[0], "expected_"))
		testing.expect_value(t, row.runtime_status, "stopped")
		testing.expect_value(t, row.run_count, 3)
	})
}

// A stuck move (provider, model or Bridge change) ends with the same receipt.
@(test)
test_force_restart_ends_an_open_reconfiguration :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		force_setup(t, h)
		start_test_sql(t, h, `UPDATE bridges SET capabilities_json='{"features":["instance_reconfiguration_v1","force_reset_agent_v1"]}'; UPDATE agent_instances SET stop_reason='', launch_epoch='';`)
		inst := start_test_row(t, h)
		_, accepted, move_err := begin_instance_reconfiguration(&h.service, start_test_auth(), "inst", {bridge_id = "brg", provider = "codex", provider_profile = "codex", model = "gpt-6.1-sol", permission_mode = "ask", idempotency_key = "stuck", expected_revision = inst.configuration_revision})
		if !testing.expect(t, accepted, move_err.message) do return
		blocked, _ := reconfiguration_require_idle(&h.service, "inst")
		testing.expect(t, !blocked, "the move blocks runtime actions")
		row, ok, err := force_restart_instance(&h.service, start_test_auth(), "inst")
		if !testing.expect(t, ok, err.message) do return
		testing.expect_value(t, row.run_count, inst.run_count + 1)
		op, found, _ := iface.instance_reconfiguration_get(&h.ar, "owner", "inst", "stuck")
		testing.expect(t, found && op.phase == .Failed && op.failure_code == "recovery_stopped")
	})
}

// Only a run someone else opened counts as this restart's run. A launch that
// could not be sent is a failure, although its row already reads launching.
@(test)
test_force_restart_reports_an_unsent_launch_and_accepts_a_raced_start :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		force_setup(t, h)
		h.fail_send = true
		row, ok, err := force_restart_instance(&h.service, start_test_auth(), "inst")
		testing.expect(t, !ok && err.code == .Bridge_Offline, err.message)
		testing.expect_value(t, row.run_count, start_test_row(t, h).run_count)
		h.fail_send = false

		force_setup(t, h)
		before := start_test_row(t, h).run_count
		h.service.fixture_before_force_start = proc(service: ^Agent_Service) {
			service.fixture_before_force_start = nil
			_, started, start_err := restart_instance(service, start_test_auth(), "inst", .Lease_Wake)
			testing.expect(ff.t, started, start_err.message)
		}
		raced, raced_ok, raced_err := force_restart_instance(&h.service, start_test_auth(), "inst")
		testing.expect(t, raced_ok, raced_err.message)
		testing.expect_value(t, raced.run_count, before + 1)

		// A run that is already stopping again is not a restarted agent.
		force_setup(t, h)
		h.service.fixture_before_force_start = proc(service: ^Agent_Service) {
			service.fixture_before_force_start = nil
			start_test_sql(ff.t, ff.h, "UPDATE agent_instances SET run_count=run_count+1, runtime_status='stopping';")
		}
		_, stopping_ok, stopping_err := force_restart_instance(&h.service, start_test_auth(), "inst")
		testing.expect(t, !stopping_ok && stopping_err.code == .Conflict)
	})
}
