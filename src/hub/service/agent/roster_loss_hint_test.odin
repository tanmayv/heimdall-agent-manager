package agent

import "core:fmt"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"
import project_service "odin_test:hub/service/project"

// The fixture row (start_test_open): inst on bridge brg, run 3.

// A hint is queued only from the owning bridge, for the row's current run, while the row is
// running or unreachable; repeats are rate-limited per bridge/instance/run and the queue is bounded.
@(test)
test_roster_loss_hint_is_validated_rate_limited_and_bounded :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		defer roster_loss_hints_destroy(&h.service)
		start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='running', startup_status='ready';")
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg_other", "inst", 3), Roster_Loss_Hint_Result.Ignored)
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst", 2), Roster_Loss_Hint_Result.Ignored) // older run
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst", 4), Roster_Loss_Hint_Result.Ignored) // newer run
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst_missing", 3), Roster_Loss_Hint_Result.Ignored)
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "", 3), Roster_Loss_Hint_Result.Ignored)
		for status in ([]string{"stopped", "failed", "launching", "stopping"}) {
			start_test_sql(t, h, fmt.tprintf("UPDATE agent_instances SET runtime_status='%s';", status))
			testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst", 3), Roster_Loss_Hint_Result.Ignored)
		}
		start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='unreachable';")
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst", 3), Roster_Loss_Hint_Result.Queued)
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst", 3), Roster_Loss_Hint_Result.Rate_Limited)
		// After the interval the same run may ask again (the probe is idempotent).
		for &row in h.service.roster_loss_hints.seen do if row.used do row.at._nsec -= i64(ROSTER_LOSS_HINT_INTERVAL) + 1
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst", 3), Roster_Loss_Hint_Result.Queued)
		taken := roster_loss_hints_take(&h.service)
		if testing.expect_value(t, len(taken), 2) {
			testing.expect(t, taken[0].bridge_id == "brg" && taken[0].instance_id == "inst" && taken[0].run_count == 3)
		}
		testing.expect_value(t, len(roster_loss_hints_take(&h.service)), 0)

		// Bounded: a full queue refuses, and the rate-limit table recycles its oldest row.
		for i in 0 ..< ROSTER_LOSS_HINT_ROWS {
			start_test_sql(t, h, fmt.tprintf("UPDATE agent_instances SET run_count=%d;", 10 + i))
			testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst", 10 + i), Roster_Loss_Hint_Result.Queued)
		}
		start_test_sql(t, h, "UPDATE agent_instances SET run_count=500;")
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst", 500), Roster_Loss_Hint_Result.Full)
		testing.expect_value(t, len(roster_loss_hints_take(&h.service)), ROSTER_LOSS_HINT_ROWS)
		testing.expect_value(t, note_roster_loss_hint(&h.service, "brg", "inst", 500), Roster_Loss_Hint_Result.Queued)
	})
}

@(thread_local) roster_loss_probe_state: string
@(thread_local) roster_loss_probe_calls: int
@(thread_local) roster_loss_probe_run: int

@(private = "file")
roster_loss_probe_reply :: proc(_: rawptr, command: project_service.Runtime_Command, _: int) -> (string, bool, domain.Domain_Error) {
	roster_loss_probe_calls += 1
	if jsonx.extract_string(command.body_json, "type", "", true, context.temp_allocator) != contracts.INSTANCE_PROBE_COMMAND {
		return "", false, domain.domain_error(.Validation_Failed, "only the instance probe is expected")
	}
	switch roster_loss_probe_state {
	case "absent":
		return fmt.aprintf(`{{"ok":true,"command_id":"%s","payload":{{"status":"succeeded","result":{{"agent_instance_id":"inst","state":"absent","source":"os_identity_gone","pid":0,"run_count":%d,"launch_epoch":""}}}}}}`, command.command_id, roster_loss_probe_run), true, {}
	case "alive":
		return fmt.aprintf(`{{"ok":true,"command_id":"%s","payload":{{"status":"succeeded","result":{{"agent_instance_id":"inst","state":"alive","pid":42,"run_count":%d,"launch_epoch":""}}}}}}`, command.command_id, roster_loss_probe_run), true, {}
	}
	return "", false, domain.domain_error(.Bridge_Timeout, "mock timeout")
}

// The hint runs the existing generation-bound probe (bypassing a cached live answer) and nothing
// else: the probe answers, the row is untouched. A stale hint asks nothing.
@(test)
test_roster_loss_hint_runs_the_generation_bound_probe :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		h.service.fixture_start_fact = nil
		h.service.bridge_command_sink.send_runtime_command_wait = roster_loss_probe_reply
		roster_loss_probe_calls = 0
		start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='running', startup_status='ready';")
		hint := Roster_Loss_Hint{bridge_id = "brg", instance_id = "inst", run_count = 3}

		// A live child stays live; a cached alive answer does not hide a later absence.
		roster_loss_probe_state, roster_loss_probe_run = "alive", 3
		inst, fact, ok := roster_loss_hint_probe(&h.service, hint)
		domain.agent_instance_destroy(&inst)
		_, lost := roster_loss_absence(fact)
		testing.expect(t, ok && fact.state == .Alive && !lost)
		roster_loss_probe_state = "absent"
		inst, fact, ok = roster_loss_hint_probe(&h.service, hint)
		domain.agent_instance_destroy(&inst)
		absence, gone := roster_loss_absence(fact)
		testing.expect(t, ok && gone && absence == .missing_from_pty_roster, fmt.tprint(fact))
		testing.expect_value(t, roster_loss_probe_calls, 2)

		// The bridge answering for another run is not proof (generation-bound probe).
		roster_loss_probe_run = 2
		inst, fact, ok = roster_loss_hint_probe(&h.service, hint)
		domain.agent_instance_destroy(&inst)
		_, lost = roster_loss_absence(fact)
		testing.expect(t, ok && !lost, fmt.tprint(fact))
		// No answer is not proof either.
		roster_loss_probe_state = "timeout"
		inst, fact, ok = roster_loss_hint_probe(&h.service, hint)
		domain.agent_instance_destroy(&inst)
		_, lost = roster_loss_absence(fact)
		testing.expect(t, ok && !lost, fmt.tprint(fact))
		testing.expect_value(t, roster_loss_probe_calls, 4)

		// The probe alone never projects anything.
		row := start_test_row(t, h)
		testing.expect_value(t, row.runtime_status, "running")
		domain.agent_instance_destroy(&row)

		// Stale hints (a newer run, another bridge, a terminal row) ask nothing.
		start_test_sql(t, h, "UPDATE agent_instances SET run_count=4;")
		_, _, ok = roster_loss_hint_probe(&h.service, hint)
		testing.expect(t, !ok)
		start_test_sql(t, h, "UPDATE agent_instances SET run_count=3, runtime_status='stopped';")
		_, _, ok = roster_loss_hint_probe(&h.service, hint)
		testing.expect(t, !ok)
		start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='running';")
		_, _, ok = roster_loss_hint_probe(&h.service, {bridge_id = "brg_other", instance_id = "inst", run_count = 3})
		testing.expect(t, !ok)
		testing.expect_value(t, roster_loss_probe_calls, 4)
	})
}
