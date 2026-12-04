package taskv2

// T8 / SCHED-1a: a worker keeps its process across attempts and review rounds
// and is stopped when its task is done or cancelled (or by its own `lease
// handoff`); a reviewer is stopped when it approves and kept for a grace
// window after request-changes. The next responsibility after a stop gets a
// fresh process (REQ-SCHED-25). Table 8.1 rows: sched1a_lifecycle_test.odin.

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"
import agent "odin_test:hub/service/agent"
import project "odin_test:hub/service/project"

// wake_log_run_entry returns the last run[] entry naming `inst` (raw JSON
// object text), or "" when no wake ran it.
@(private = "file")
wake_log_run_entry :: proc(log: ^Wake_Log, inst: string) -> string {
	id_field := fmt.tprintf(`"agent_instance_id":"%s"`, inst)
	found := ""
	for c in log.cmds {
		run, ok := jsonx.extract_raw_array(c.body_json, "run", false, context.temp_allocator)
		if !ok do continue
		// Split the array into its top-level objects (string-aware).
		depth, start, in_str, esc := 0, -1, false, false
		for i in 0..<len(run) {
			ch := run[i]
			if in_str {
				if esc do esc = false
				else if ch == '\\' do esc = true
				else if ch == '"' do in_str = false
				continue
			}
			switch ch {
			case '"': in_str = true
			case '{':
				if depth == 1 do start = i
				depth += 1
			case '[':
				depth += 1
			case '}', ']':
				depth -= 1
				if depth == 1 && ch == '}' && start >= 0 {
					obj := run[start:i + 1]
					if strings.contains(obj, id_field) do found = obj
					start = -1
				}
			}
		}
	}
	return found
}

@(private = "file")
expect_nudged :: proc(t: ^testing.T, log: ^Wake_Log, inst: string, run_count: int, what: string) {
	entry := wake_log_run_entry(log, inst)
	testing.expectf(t, entry != "", "%s: %s is delivered", what, inst)
	testing.expectf(t, strings.contains(entry, `"deliver":"nudge"`), "%s: %s is nudged, not relaunched (%s)", what, inst, entry)
	testing.expectf(t, strings.contains(entry, fmt.tprintf(`"run_count":%d`, run_count)), "%s: %s keeps generation %d (%s)", what, inst, run_count, entry)
	testing.expectf(t, !wake_log_has_stop(log, inst), "%s: %s is not stopped", what, inst)
}

@(private = "file")
run_count_of :: proc(fx: ^Fixture, inst: string) -> int {
	cur, _, _ := iface.agent_get_instance(&fx.agents, inst)
	return cur.run_count
}

@(private = "file")
lifetime_record_runtime :: proc(ctx: rawptr, command: project.Runtime_Command) -> (bool, domain.Domain_Error) {
	wake_log_observe(ctx,{bridge_id=command.bridge_id,body_json=command.body_json})
	return true, {}
}

@(test)
test_completion_fences_delayed_rollover_before_bridge_stop :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t,"life6_completion")
	defer lease_fixture_close(fx,log)
	if !ok do return
	chain := seed_live_chain(t,fx,"chain_life6_completion")
	seed_fleet(fx,chain,"agt_w")
	seed_instance(fx,chain,"inst_w1","agt_w","br_1","idle")
	_ = publish_task(t,fx,chain,"task_1")
	lease, held := lease_of(fx,"inst_w1")
	if !testing.expect(t,held) do return
	generation := run_count_of(fx,"inst_w1")
	wake_log_reset(log)
	submit_via_release(t,fx,lease)
	testing.expect_value(t,get_task(fx,"task_1").state,domain.Task_State.Done)
	testing.expect(t,wake_log_has_stop(log,"inst_w1"))
	testing.expect(t,!wake_log_has_run(log,"inst_w1"))
	_, still_held := lease_of(fx,"inst_w1")
	testing.expect(t,!still_held)
	// No bridge status callback: completion itself must fence the old process.
	inst, _, _ := iface.agent_get_instance(&fx.agents,"inst_w1")
	testing.expect_value(t,inst.runtime_status,"idle")
	testing.expect_value(t,inst.stop_reason,"task_completed")
	reservations, commands := log.registry.active_instances, len(log.cmds)
	log.service.bridge_command_sink={ctx=log,send_runtime_command=lifetime_record_runtime}
	_, restarted, err := agent.restart_instance(&log.service,inst_auth("inst_w1"),"inst_w1",.User_Restart,{expected_run_count=generation})
	testing.expect(t,!restarted)
	testing.expect_value(t,err.code,domain.Error_Code.Conflict)
	testing.expect_value(t,run_count_of(fx,"inst_w1"),generation)
	testing.expect_value(t,log.registry.active_instances,reservations)
	testing.expect_value(t,len(log.cmds),commands)
	// A late live report cannot erase the committed stop intent either.
	inst.runtime_status="idle"
	_, _, _ = iface.agent_save_instance(&fx.agents,inst)
	_, late_restart, late_err := agent.restart_instance(&log.service,inst_auth("inst_w1"),"inst_w1",.User_Restart,{expected_run_count=generation})
	testing.expect(t,!late_restart)
	testing.expect_value(t,late_err.code,domain.Error_Code.Conflict)
	testing.expect_value(t,run_count_of(fx,"inst_w1"),generation)
	testing.expect_value(t,log.registry.active_instances,reservations)
	testing.expect_value(t,len(log.cmds),commands)
	// The worker's next task gets a fresh process (REQ-SCHED-25): the recorded
	// stop intent forbids reusing the completed task's process.
	// The next generation waits for the bridge's confirmed stop.
	testing.expect(t,bridge_confirm_stop(fx,"inst_w1"),"stop receipt applies")
	wake_log_reset(log)
	_ = publish_task(t,fx,chain,"task_2")
	new_lease, regranted := lease_of(fx,"inst_w1")
	testing.expect(t,regranted && new_lease.task_id=="task_2")
	testing.expect_value(t,run_count_of(fx,"inst_w1"),generation+1)
	fresh, _, _ := iface.agent_get_instance(&fx.agents,"inst_w1")
	testing.expect_value(t,fresh.stop_reason,"")
	entry := wake_log_run_entry(log,"inst_w1")
	testing.expect(t,entry!="" && !strings.contains(entry,`"deliver"`),"new work after completion relaunches the worker")
}

@(test)
test_waiting_responsibility_survives_rollover :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t,"life6_waiting")
	defer lease_fixture_close(fx,log)
	if !ok do return
	chain := seed_live_chain(t,fx,"chain_life6_waiting")
	seed_fleet(fx,chain,"agt_w")
	seed_instance(fx,chain,"inst_w1","agt_w","br_1","idle")
	_ = publish_task(t,fx,chain,"task_1",brief=`{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r"]}`)
	confirm_holder(fx,"inst_w1")
	_, submitted, submit_err := lease_submit(&fx.svc,inst_auth("inst_w1"),{summary="ready",vcs_json=`{"head":"h1","dirty":false}`})
	if !testing.expect(t,submitted,submit_err.message) do return
	before, held := lease_of(fx,"inst_w1")
	if !testing.expect(t,held) do return
	testing.expect_value(t,before.phase,"waiting")
	inst, _, _ := iface.agent_get_instance(&fx.agents,"inst_w1")
	wake_log_reset(log)
	log.service.bridge_command_sink={ctx=log,send_runtime_command=lifetime_record_runtime}
	restarted, accepted, err := agent.restart_instance(&log.service,inst_auth("inst_w1"),"inst_w1",.User_Restart,{expected_run_count=inst.run_count})
	testing.expect(t,accepted,err.message)
	testing.expect_value(t,restarted.run_count,inst.run_count+1)
	testing.expect_value(t,restarted.conversation_id,inst.conversation_id)
	after, still_held := lease_of(fx,"inst_w1")
	testing.expect(t,still_held)
	testing.expect_value(t,after.lease_id,before.lease_id)
	testing.expect_value(t,after.phase,"waiting")
	testing.expect_value(t,after.task_id,before.task_id)
	testing.expect_value(t,log.registry.active_instances,1)
	testing.expect_value(t,len(log.cmds),1)
	if len(log.cmds)==1 do testing.expect(t,strings.contains(log.cmds[0].body_json,fmt.tprintf(`"run_count":%d`,inst.run_count+1)))
	testing.expect(t,!wake_log_has_stop(log,"inst_w1"))
}

@(test)
test_completion_stop_intent_failure_rolls_back_task_and_lease :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t,"life6_stop_write")
	defer lease_fixture_close(fx,log)
	if !ok do return
	chain := seed_live_chain(t,fx,"chain_life6_stop_write")
	seed_fleet(fx,chain,"agt_w")
	seed_instance(fx,chain,"inst_w1","agt_w","br_1","idle")
	_ = publish_task(t,fx,chain,"task_1")
	confirm_holder(fx,"inst_w1")
	before, held := lease_of(fx,"inst_w1")
	if !testing.expect(t,held) do return
	generation := run_count_of(fx,"inst_w1")
	fx.agents.set_stop_reason=proc(_: rawptr, _, _: string) -> (bool, domain.Domain_Error) {
		return false,domain.domain_error(.Internal_Error,"injected stop intent write failure")
	}
	wake_log_reset(log)
	_, submitted, err := lease_submit(&fx.svc,inst_auth("inst_w1"),{summary="done",vcs_json=`{"head":"h1","dirty":false}`})
	testing.expect(t,!submitted)
	testing.expect_value(t,err.code,domain.Error_Code.Internal_Error)
	testing.expect_value(t,get_task(fx,"task_1").state,domain.Task_State.In_Progress)
	after, still_held := lease_of(fx,"inst_w1")
	testing.expect(t,still_held)
	testing.expect_value(t,after.lease_id,before.lease_id)
	testing.expect_value(t,after.phase,before.phase)
	testing.expect_value(t,run_count_of(fx,"inst_w1"),generation)
	testing.expect_value(t,len(log.cmds),0)
	testing.expect_value(t,log.registry.active_instances,0)
}

// Submit, request_changes, re-submit and the re-review (inside the reviewer's
// grace window) never stop or relaunch the worker or the reviewer; the
// approval that completes the task stops both.
@(test)
test_t8_attempts_and_review_rounds_keep_agents_until_done :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t8_rounds")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_t8_rounds")
	seed_agent(fx, "agt_r")
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_r1", "agt_r", "br_1", "idle")
	wake_log_reset(log)
	_ = publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r"]}`)
	w_gen, r_gen := run_count_of(fx, "inst_w1"), run_count_of(fx, "inst_r1")
	expect_nudged(t, log, "inst_w1", w_gen, "first grant to a live worker")
	confirm_holder(fx, "inst_w1")

	wake_log_reset(log)
	_, sok, serr := lease_submit(&fx.svc, inst_auth("inst_w1"), Submit_Input{summary = "v1", vcs_json = `{"head":"h1","dirty":false}`})
	if !testing.expect(t, sok, fmt.tprintf("submit: %s", serr.message)) do return
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.In_Review)
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "submit does not stop the worker")
	expect_nudged(t, log, "inst_r1", r_gen, "review grant")
	confirm_holder(fx, "inst_r1")

	wake_log_reset(log)
	_, rok, rerr := review_post(&fx.svc, inst_auth("inst_r1"), Review_Input{verdict = "request_changes", findings_json = `[{"path":"a.odin","line":1,"severity":"major","text":"fix"}]`})
	if !testing.expect(t, rok, fmt.tprintf("request_changes: %s", rerr.message)) do return
	testing.expect(t, !wake_log_has_stop(log, "inst_r1"), "review post does not stop the reviewer")
	expect_nudged(t, log, "inst_w1", w_gen, "changes_requested re-grant")
	confirm_holder(fx, "inst_w1")

	wake_log_reset(log)
	_, s2ok, s2err := lease_submit(&fx.svc, inst_auth("inst_w1"), Submit_Input{summary = "v2", vcs_json = `{"head":"h2","dirty":false}`})
	if !testing.expect(t, s2ok, fmt.tprintf("resubmit: %s", s2err.message)) do return
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "resubmit does not stop the worker")
	expect_nudged(t, log, "inst_r1", r_gen, "re-review grant")
	confirm_holder(fx, "inst_r1")

	wake_log_reset(log)
	res, aok, aerr := review_post(&fx.svc, inst_auth("inst_r1"), Review_Input{verdict = "approve", findings_json = "[]"})
	if !testing.expect(t, aok, fmt.tprintf("approve: %s", aerr.message)) do return
	testing.expect_value(t, res.gate, Gate_Result.Approved)
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.Done)
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "task done: the worker is stopped")
	testing.expect(t, wake_log_has_stop(log, "inst_r1"), "task done: the reviewer is stopped")
	testing.expect_value(t, run_count_of(fx, "inst_w1"), w_gen)
	testing.expect_value(t, run_count_of(fx, "inst_r1"), r_gen)
}

// A worker whose task completes is stopped. Its next task waits for the
// bridge's confirmed stop of that generation, then relaunches it fresh
// (REQ-SCHED-25; a stopping generation is never re-granted, 64aea49f). Its
// last task's completion stops it.
@(test)
test_t8_done_task_does_not_stop_holder_of_another_lease :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t8_other")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_t8_other")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	brief := `{"goal":"g","acceptance":["a"]}`
	_ = publish_task(t, fx, chain, "task_1", brief = brief)
	_ = publish_task(t, fx, chain, "task_2", brief = brief)
	confirm_holder(fx, "inst_w1")
	first, _ := lease_of(fx, "inst_w1")
	wake_log_reset(log)
	_, sok, serr := lease_submit(&fx.svc, inst_auth("inst_w1"), Submit_Input{summary = "one"})
	if !testing.expect(t, sok, fmt.tprintf("submit: %s", serr.message)) do return
	testing.expect_value(t, get_task(fx, string(first.task_id)).state, domain.Task_State.Done)
	_, early := lease_of(fx, "inst_w1")
	testing.expect(t, !early && wake_log_has_stop(log, "inst_w1"), "completion stops the worker before the next grant")
	wake_log_reset(log)
	if !confirm_stop_and_rematch(t, fx, "inst_w1") do return
	second, held := lease_of(fx, "inst_w1")
	testing.expect(t, held && second.task_id != first.task_id, "the next task is granted to the same instance")
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "the next generation is not stopped again")
	entry := wake_log_run_entry(log, "inst_w1")
	testing.expect(t, entry != "" && !strings.contains(entry, `"deliver"`), "the next task gets a fresh process")
	confirm_holder(fx, "inst_w1")
	wake_log_reset(log)
	_, s2ok, _ := lease_submit(&fx.svc, inst_auth("inst_w1"), Submit_Input{summary = "two"})
	testing.expect(t, s2ok, "second submit")
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "last task done: stopped")
}

// lease block keeps the process (the task is not done); lease handoff stops
// it, and a handoff re-granted to the same instance relaunches it (fresh
// context), never nudges it.
@(test)
test_t8_block_keeps_process_and_handoff_relaunches :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t8_block")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_t8_block")
	seed_fleet(fx, chain, "agt_w", idle_ttl = 60)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"]}`)
	confirm_holder(fx, "inst_w1")
	wake_log_reset(log)
	_, bok, berr := lease_block(&fx.svc, inst_auth("inst_w1"), Block_Input{waiting_on_json = `{"kind":"human","reason":"which option?"}`})
	if !testing.expect(t, bok, fmt.tprintf("block: %s", berr.message)) do return
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "block does not stop the worker")
	// Idle TTL never stops an instance whose task is still open.
	fixture_advance(fx, 61)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "idle TTL spares an instance whose task is blocked")

	// Relinquish the blocked reservation explicitly before taking another task.
	_, released, release_err := lease_handoff(&fx.svc, inst_auth("inst_w1"), Handoff_Input{summary = "release blocked responsibility"})
	if !testing.expect(t, released, release_err.message) do return
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "waiting handoff releases responsibility without interrupting process")
	// A second task: active handoff stops; the same-UoW re-grant relaunches.
	_ = publish_task(t, fx, chain, "task_2", brief = `{"goal":"g","acceptance":["a"]}`)
	l2, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held && string(l2.task_id) == "task_2", "second task granted after explicit release") do return
	confirm_holder(fx, "inst_w1")
	before := run_count_of(fx, "inst_w1")
	wake_log_reset(log)
	_, hok, herr := lease_handoff(&fx.svc, inst_auth("inst_w1"), Handoff_Input{summary = "need a fresh window"})
	if !testing.expect(t, hok, fmt.tprintf("handoff: %s", herr.message)) do return
	if again, rh := lease_of(fx, "inst_w1"); rh && again.task_id == l2.task_id {
		entry := wake_log_run_entry(log, "inst_w1")
		testing.expect(t, entry != "" && !strings.contains(entry, `"deliver"`), "re-grant after handoff relaunches")
		testing.expect_value(t, run_count_of(fx, "inst_w1"), before + 1)
	} else {
		testing.expect(t, wake_log_has_stop(log, "inst_w1"), "handoff stops the holder")
	}
}

// The legacy idle-grace deadline neither releases a durable claim nor stops
// its process.
@(test)
test_t8_idle_grace_keeps_claim_and_process :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t8_idle")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_t8_idle")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"]}`)
	confirm_holder(fx, "inst_w1")
	lease, _ := lease_of(fx, "inst_w1")
	on_instance_activity(&fx.svc, "inst_w1", "idle")
	wake_log_reset(log)
	fixture_advance(fx, IDLE_GRACE_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), 0)
	again, held := lease_of(fx, "inst_w1")
	testing.expect(t, held, "idle grace retains the durable claim")
	testing.expect_value(t, again.lease_id, lease.lease_id)
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "idle grace does not stop the agent")
}

// Bridge reconnect and the idle TTL do not stop a lease-free fleet worker that
// waits for review.
@(test)
test_t8_bridge_hello_keeps_worker_waiting_for_review :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t8_hello")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_t8_hello")
	seed_agent(fx, "agt_r")
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_r1", "agt_r", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r"]}`)
	confirm_holder(fx, "inst_w1")
	_, sok, _ := lease_submit(&fx.svc, inst_auth("inst_w1"), Submit_Input{summary = "v1"})
	if !testing.expect(t, sok, "submit") do return
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.In_Review)
	wake_log_reset(log)
	on_bridge_hello(&fx.svc, "br_1", []string{"inst_w1"})
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "a worker waiting for review survives reconnect")
	// Idle TTL also spares it while the review is pending.
	wake_log_reset(log)
	fixture_advance(fx, IDLE_TTL_DEFAULT_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "idle TTL spares a worker waiting for review")
}

// A review checkpoint (`lease handoff` after a requirements change) releases
// the reviewer's lease without stopping it; its next review grant is a nudge
// to the same generation, not a relaunch.
@(test)
test_t8_review_checkpoint_keeps_reviewer :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t8_checkpoint")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_t8_checkpoint")
	seed_fleet(fx, chain, "agt_w")
	seed_agent(fx, "agt_r2")
	seed_fleet(fx, chain, "agt_r")
	seed_fleet(fx, chain, "agt_r2")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_r1", "agt_r", "br_1", "idle")
	seed_instance(fx, chain, "inst_r2", "agt_r2", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r","agt_r2"]}`)
	confirm_holder(fx, "inst_w1")
	_, submitted, _ := lease_submit(&fx.svc, inst_auth("inst_w1"), {summary = "v1", vcs_json = `{"head":"h1"}`})
	if !testing.expect(t, submitted, "submit") do return
	_, approved, _ := review_post(&fx.svc, inst_auth("inst_r1"), {verdict = "approve"})
	testing.expect(t, approved, "first reviewer approves")
	confirm_holder(fx, "inst_r2")
	requirements_test_change(t, fx, "task_1", `{"goal":"g2","acceptance":["a","new"],"assignee":"agt_w","reviewers":["agt_r","agt_r2"]}`, 1)
	review_lease, still := lease_of(fx, "inst_r2")
	if !testing.expect(t, still && review_lease.kind == domain.LEASE_KIND_REVIEW, "reviewer still holds its review lease") do return
	fresh, read, _ := lease_next(&fx.svc, inst_auth("inst_r2"), {})
	testing.expect(t, read && strings.contains(fresh.pack_json, `"review_checkpoint_required":true`), "checkpoint requested")
	r_gen := run_count_of(fx, "inst_r2")

	wake_log_reset(log)
	receipt: contracts.Memory_Citation_Receipt
	checkpoint_summary := strings.concatenate({"  ", strings.repeat("a", 4095, context.temp_allocator), "é mem_truncated"}, context.temp_allocator)
	_, checkpointed, cerr := lease_handoff(&fx.svc, inst_auth("inst_r2"),
		{summary = checkpoint_summary, handoff_json = `{"decisions":["mem_discarded"]}`}, &receipt)
	if !testing.expectf(t, checkpointed, "checkpoint: %s", cerr.message) do return
	testing.expect(t, receipt.summary_trimmed && receipt.summary_bytes == 4095 && !receipt.details_saved, "receipt excludes the UTF-8 cut and generated ellipsis")
	_, r2_held := lease_of(fx, "inst_r2")
	testing.expect(t, !r2_held, "checkpoint released the review lease")
	testing.expect(t, !wake_log_has_stop(log, "inst_r2"), "review checkpoint does not stop the reviewer")
	testing.expect_value(t, run_count_of(fx, "inst_r2"), r_gen)

	next, has_work := lease_of(fx, "inst_w1")
	if !testing.expect(t, has_work && next.attempt_no == 2, "rework gets a fresh attempt") do return
	confirm_holder(fx, "inst_w1")
	_, _, _ = lease_next(&fx.svc, inst_auth("inst_w1"), {})
	_, _, _ = requirements_test_ack(fx, "inst_w1", 2)
	wake_log_reset(log)
	_, s2, serr := lease_submit(&fx.svc, inst_auth("inst_w1"), {lease_id = next.lease_id, summary = "v2", requirements_revision = 2, vcs_json = `{"head":"h2"}`})
	if !testing.expectf(t, s2, "resubmit: %s", serr.message) do return
	again, regranted := lease_of(fx, "inst_r2")
	testing.expect(t, regranted && again.kind == domain.LEASE_KIND_REVIEW, "the checkpointed reviewer owes a fresh review")
	expect_nudged(t, log, "inst_r2", r_gen, "review re-grant after checkpoint")
}

// A request_changes deletes every other reviewer's lease (none is parked) and
// keeps them for the grace window without stopping them or refusing their next
// pull; an expiry for any other reason still stops the holder.
@(test)
test_t8_changes_requested_expiry_keeps_other_reviewer :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t8_cr_expiry")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_t8_cr_expiry")
	seed_fleet(fx, chain, "agt_w")
	seed_agent(fx, "agt_r2")
	seed_fleet(fx, chain, "agt_r")
	seed_fleet(fx, chain, "agt_r2")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_r1", "agt_r", "br_1", "idle")
	seed_instance(fx, chain, "inst_r2", "agt_r2", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r","agt_r2"]}`)
	confirm_holder(fx, "inst_w1")
	_, submitted, _ := lease_submit(&fx.svc, inst_auth("inst_w1"), {summary = "v1", vcs_json = `{"head":"h1"}`})
	if !testing.expect(t, submitted, "submit") do return
	_, a_held := lease_of(fx, "inst_r1")
	b_lease, b_held := lease_of(fx, "inst_r2")
	if !testing.expect(t, a_held && b_held, "both reviewers hold review leases") do return
	confirm_holder(fx, "inst_r1")
	confirm_holder(fx, "inst_r2")
	b_gen := run_count_of(fx, "inst_r2")

	wake_log_reset(log)
	_, rok, rerr := review_post(&fx.svc, inst_auth("inst_r1"), {verdict = "request_changes", findings_json = `[{"path":"a.odin","line":1,"severity":"major","text":"fix"}]`})
	if !testing.expectf(t, rok, "request_changes: %s", rerr.message) do return
	_, still, _ := iface.taskchain_get_lease(&fx.repo, b_lease.lease_id)
	testing.expect(t, !still, "B's review lease is deleted, not parked (REQ-SCHED-21)")
	b_inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_r2")
	testing.expect(t, b_inst.idle_since != "", "B starts its grace window")
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), 0)
	testing.expect(t, !wake_log_has_stop(log, "inst_r2"), "review rework does not stop B")
	testing.expect(t, !wake_log_has_stop(log, "inst_r1"), "review post does not stop A")
	testing.expect_value(t, run_count_of(fx, "inst_r2"), b_gen)
	testing.expect(t, !recently_expired(&fx.svc, "inst_r2", now_ms(&fx.clock)), "B may pull again at once")

	// Explicit invalidation reasons still stop the holder.
	for reason in ([]string{EXPIRE_INSTANCE_LOST, EXPIRE_UNCONFIRMED, EXPIRE_REPLACED, EXPIRE_DEP_ADDED, EXPIRE_CHAIN_CLOSED, EXPIRE_CANCELLED, EXPIRE_USER_STOPPED}) {
		testing.expectf(t, expiry_stops_holder(reason), "%s expiry stops the holder", reason)
	}
	testing.expect(t, !expiry_stops_holder(EXPIRE_TTL), "legacy TTL keeps the holder")
	testing.expect(t, !expiry_stops_holder(EXPIRE_HARD_CAP), "legacy hard cap keeps the holder")
	testing.expect(t, !expiry_stops_holder(EXPIRE_IDLE), "idle expiry keeps the holder")
	testing.expect(t, !expiry_stops_holder(EXPIRE_CHANGES_REQUESTED), "changes_requested expiry keeps the holder")
	// Rework retains its claim and process beyond the legacy hard cap.
	w_claim, w_held := lease_of(fx, "inst_w1")
	if !testing.expect(t, w_held, "worker re-granted for rework") do return
	confirm_holder(fx, "inst_w1")
	w_gen := run_count_of(fx, "inst_w1")
	expired_before := count_events(fx, "task_1", EV_LEASE_EXPIRED)
	wake_log_reset(log)
	fixture_advance(fx, LEASE_HARD_CAP_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	again, held := lease_of(fx, "inst_w1")
	testing.expect(t, held, "rework claim survives the legacy hard cap")
	testing.expect_value(t, again.lease_id, w_claim.lease_id)
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), expired_before)
	testing.expect_value(t, run_count_of(fx, "inst_w1"), w_gen)
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "legacy hard cap does not stop the holder")
}
