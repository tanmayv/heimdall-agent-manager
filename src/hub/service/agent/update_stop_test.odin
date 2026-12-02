package agent

// F5 fix A: a bridge update's stop report is a confirmed exit on the Hub.

import "core:testing"
import domain "odin_test:hub/domain"

@(private = "file")
update_stop_report :: proc(run_count := 3, epoch := "ep1", reason := "bridge_update") -> Bridge_Update_Stop_Report {
	return {agent_instance_id = "inst", launch_epoch = epoch, run_count = run_count, pid = 4242, reason = reason}
}

@(private = "file")
update_stop_seed_running :: proc(t: ^testing.T, h: ^Start_Test) {
	start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='running',startup_status='ready',activity_status='idle',launch_epoch='ep1',status_message='',stopped_at='',run_count=3 WHERE agent_instance_id='inst';")
	// Use the real liveness resolution, not the fixture: before the report the
	// Hub has no observation of the process the update stopped.
	h.service.fixture_start_fact = nil
}

@(test)
test_bridge_update_stop_report_lets_start_begin_proceed :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		update_stop_seed_running(t, h)
		// Without the report: nothing confirms the old process exited.
		for reason in ([]Start_Reason{.User_Start, .Bridge_Wake}) {
			ticket, err := start_begin(&h.service, start_test_auth(), "inst", {reason = reason, if_live = .Refuse})
			start_ticket_destroy(&ticket)
			testing.expectf(t, err.code == .Bridge_Busy, "%v before the report: got %v", reason, err.code)
		}

		stopped, applied := apply_bridge_update_stop(&h.service, "brg", "owner", update_stop_report())
		testing.expect(t, applied)
		if applied {
			testing.expect_value(t, stopped.runtime_status, "stopped")
			testing.expect_value(t, stopped.status_message, BRIDGE_UPDATE_STOPPED_STATUS)
			testing.expect(t, stopped.stopped_at != "")
			// Not a user stop: automatic wakes and restarts stay allowed.
			testing.expect_value(t, stopped.stop_reason, "")
			testing.expect_value(t, stopped.stopped_by, "")
			domain.agent_instance_destroy(&stopped)
		}
		row := start_test_row(t, h)
		fact := start_process_fact(&h.service, row)
		domain.agent_instance_destroy(&row)
		testing.expect_value(t, fact.state, Agent_Liveness_State.Exited)
		testing.expect_value(t, fact.reason, Agent_Liveness_Reason.stop_confirmed)

		// The next wake starts without a probe and without an Unknown refusal.
		ticket, err := start_begin(&h.service, start_test_auth(), "inst", {reason = .Bridge_Wake, if_live = .Refuse})
		testing.expect_value(t, err.code, domain.Error_Code.None)
		testing.expect_value(t, ticket.instance.run_count, 4)
		testing.expect_value(t, ticket.instance.status_message, "")
		start_ticket_destroy(&ticket)
	})
}

@(test)
test_bridge_update_stop_report_is_fenced :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		update_stop_seed_running(t, h)
		refused := []struct {
			name: string,
			bridge_id: string,
			owner: domain.User_ID,
			report: Bridge_Update_Stop_Report,
		}{
			{"older generation", "brg", "owner", update_stop_report(run_count = 2)},
			{"other launch epoch", "brg", "owner", update_stop_report(epoch = "ep0")},
			{"other bridge", "brg_other", "owner", update_stop_report()},
			{"other owner", "brg", "intruder", update_stop_report()},
			{"other reason", "brg", "owner", update_stop_report(reason = "crash")},
			{"no pid", "brg", "owner", {agent_instance_id = "inst", launch_epoch = "ep1", run_count = 3, reason = "bridge_update"}},
			{"unknown instance", "brg", "owner", {agent_instance_id = "inst_missing", launch_epoch = "ep1", run_count = 3, pid = 1, reason = "bridge_update"}},
		}
		for c in refused {
			inst, applied := apply_bridge_update_stop(&h.service, c.bridge_id, c.owner, c.report)
			if applied do domain.agent_instance_destroy(&inst)
			testing.expectf(t, !applied, "%s must not apply", c.name)
		}
		row := start_test_row(t, h)
		testing.expect_value(t, row.runtime_status, "running")
		testing.expect_value(t, row.status_message, "")
		domain.agent_instance_destroy(&row)
	})
}

@(test)
test_bridge_update_stop_replay_and_late_reports_change_nothing :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		update_stop_seed_running(t, h)
		first, applied := apply_bridge_update_stop(&h.service, "brg", "owner", update_stop_report())
		testing.expect(t, applied)
		if applied do domain.agent_instance_destroy(&first)
		// The restarted bridge replays the same report: idempotent.
		again, reapplied := apply_bridge_update_stop(&h.service, "brg", "owner", update_stop_report())
		if reapplied do domain.agent_instance_destroy(&again)
		testing.expect(t, !reapplied)
		// A delayed "running" observation of the stopped process cannot undo it.
		row := start_test_row(t, h)
		seq := row.last_applied_seq
		domain.agent_instance_destroy(&row)
		late, late_applied, late_err := apply_bridge_status_report(&h.service, "brg", "inst", seq + 1, "running", "idle", owner_user_id = "owner", launch_epoch = "ep1")
		if late_applied do domain.agent_instance_destroy(&late)
		testing.expect(t, !late_applied)
		testing.expect_value(t, late_err.code, domain.Error_Code.Conflict)
		row = start_test_row(t, h)
		testing.expect_value(t, row.runtime_status, "stopped")
		testing.expect_value(t, row.status_message, BRIDGE_UPDATE_STOPPED_STATUS)
		domain.agent_instance_destroy(&row)
	})
}
