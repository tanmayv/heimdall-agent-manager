package taskv2

import json "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import agent "odin_test:hub/service/agent"
import sqlite "odin_test:hub/repository/sqlite"
import jsonx "odin_test:lib/jsonx"

// Recovery tasks (recovery.odin), one test per row of the plan's A4 table plus
// crash safety, gates and workflow-managed tickets.

@(private = "file")
RV_BRIEF :: `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r"]}`

@(private = "file")
rv_setup :: proc(t: ^testing.T, tag: string) -> (^Fixture, ^Wake_Log, domain.Task_Chain, bool) {
	fx, log, ok := lease_fixture(t, tag)
	if !ok do return fx, log, {}, false
	fx.svc.recovery_tasks = true
	chain := seed_live_chain(t, fx, fmt.tprintf("chain_%s", tag))
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_r1", "agt_r", "br_1", "idle")
	return fx, log, chain, true
}

@(private = "file")
rv_set_status :: proc(fx: ^Fixture, id, status: string, last_error := "", stopped_by := "") {
	inst, _, _ := iface.agent_get_instance(&fx.agents, id)
	inst.runtime_status = status
	inst.last_error_json = last_error
	inst.stopped_by = stopped_by
	_, _, _ = iface.agent_save_instance(&fx.agents, inst)
}

// The holder's process is proven gone.
@(private = "file")
rv_kill :: proc(fx: ^Fixture, id: string) {
	rv_set_status(fx, id, "failed", `{"message":"provider authentication failed","class":"fatal"}`)
	on_instance_terminal(&fx.svc, id)
}

@(private = "file")
rv_tick :: proc(fx: ^Fixture, seconds: i64) {
	fixture_advance(fx, seconds)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	drain_recovery_restarts(&fx.svc)
}

// Starts are confirmed by the bridge from now on (before: they fail).
@(private = "file")
rv_confirm_starts :: proc(log: ^Wake_Log) {
	log.service.bridge_command_sink.ctx = log
	log.service.bridge_command_sink.send_runtime_command_wait = fixture_confirm_blocked_start
}

// One whole JSON object and nothing after it. json.parse_string stops at the
// end of the first value and jsonx is lenient: neither sees a stray brace.
@(private = "file")
rv_strict_object :: proc(raw: string) -> bool {
	p := json.make_parser(raw, .JSON, true, context.temp_allocator)
	value, err := json.parse_value(&p)
	if err != nil || p.curr_token.kind != .EOF do return false
	_, is_object := value.(json.Object)
	return is_object
}

// Every stored body of the ticket is strict JSON: its block, its brief and the
// recovery events, which embed the block they replace.
@(private = "file")
rv_expect_strict :: proc(t: ^testing.T, fx: ^Fixture, task_id: string, loc := #caller_location) {
	task := get_task(fx, task_id)
	if task.blocked_on_json != "" do testing.expect(t, rv_strict_object(task.blocked_on_json), task.blocked_on_json, loc = loc)
	testing.expect(t, rv_strict_object(task.brief_json), task.brief_json, loc = loc)
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, task.task_id, "u1")
	for ev in evs do testing.expect(t, rv_strict_object(ev.payload_json), fmt.tprintf("%s %s", ev.kind, ev.payload_json), loc = loc)
}

@(test)
test_recovery_escalated_block_is_strict_json :: proc(t: ^testing.T) {
	testing.expect(t, !rv_strict_object(`{"a":1}}`) && !rv_strict_object(`{"a":1`) && rv_strict_object(`{"a":{"b":1}}`), "the check itself")
	payload :: `{"cause":"agent_not_running","reason":"say \"no\" \\ now"}`
	current :: `{"kind":"agent_not_running","agent_id":"a","reason":"Agent \"a\" {is} down\n","since_ms":1796000000123}`
	block := recovery_escalated_block(current, payload, 9)
	testing.expect(t, rv_strict_object(block) && is_agent_not_running_block(block) && is_recovery_escalated_block(block), block)
	get :: proc(raw, key: string) -> string { return jsonx.extract_string(raw, key, "", true, context.temp_allocator) }
	testing.expect_value(t, get(block, RECOVERY_ESCALATED), `say "no" \ now`)
	testing.expect_value(t, get(block, "reason"), get(current, "reason"))
	testing.expect_value(t, get(block, "agent_id"), "a")
	testing.expect(t, strings.contains(block, `"since_ms":1796000000123`), block) // still an integer
	testing.expect_value(t, recovery_escalated_block(block, payload, 10), block)
	testing.expect_value(t, recovery_escalated_block(current, payload, 9), block) // same bytes on every fold
	// A stray brace is not carried on.
	repaired := recovery_escalated_block(current + "}", payload, 9)
	testing.expect(t, rv_strict_object(repaired) && is_recovery_escalated_block(repaired), repaired)
	testing.expect(t, rv_strict_object(recovery_block(`{"recovery_task_id":"t\"1","cause":"oscillation"}`, 9)), "recovery block")
}

// The recovery task of `task_id` (the prerequisite of its recovery edge).
@(private = "file")
rv_task :: proc(fx: ^Fixture, task_id: string) -> (domain.Task, domain.Work_Dependency, bool) {
	task := get_task(fx, task_id)
	edges, _ := iface.taskchain_list_work_dependencies_by_dependent(&fx.repo, task.chain_id, "u1", task_item_ref(task.task_id))
	for e in edges do if e.edge_kind == domain.WORK_EDGE_RECOVERY do return get_task(fx, e.prerequisite.id), e, true
	return {}, {}, false
}

@(private = "file")
rv_count :: proc(fx: ^Fixture) -> int {
	return scalar_int(fx, "SELECT COUNT(*) FROM work_dependencies WHERE edge_kind = 'recovery'")
}

@(private = "file")
rv_attention :: proc(fx: ^Fixture, task_id: string) -> User_Attention {
	kind, _ := user_attention(&fx.svc, get_task(fx, task_id))
	return kind
}

// Acknowledge every fenced stop of the task, as the bridge does.
@(private = "file")
rv_confirm_stops :: proc(t: ^testing.T, fx: ^Fixture, task_id: string) {
	for stop in ownership_pending_stops(&fx.svc, get_task(fx, task_id)) {
		body := fmt.tprintf(`{{"type":"command_result","command_id":"%s","ok":true,"payload":{{"status":"succeeded","result":{{"agent_instance_id":"%s","expected_run_count":%d,"runtime_status":"stopped"}}}}}}`, stop.command_id, stop.instance_id, stop.run_count)
		_, err := confirm_ownership_stop_result(&fx.svc, stop.bridge_id, stop.command_id, body)
		testing.expect(t, err.code == .None, err.message)
	}
}

// The coordinator pulls its recovery task and submits it.
@(private = "file")
rv_complete :: proc(t: ^testing.T, fx: ^Fixture, task_id: string) -> bool {
	recovery, _, found := rv_task(fx, task_id)
	if !testing.expect(t, found, "recovery task exists") do return false
	res, ok, err := lease_next(&fx.svc, inst_auth("inst_coord"), Lease_Next_Input{})
	if !testing.expect(t, ok && res.lease.task_id == recovery.task_id, fmt.tprintf("the coordinator pulls the recovery task: %s", err.message)) do return false
	_, sok, serr := lease_submit(&fx.svc, inst_auth("inst_coord"), Submit_Input{summary = "fixed", vcs_json = `{"head":"c1","dirty":false}`})
	if !testing.expect(t, sok, serr.message) do return false
	return testing.expect_value(t, get_task(fx, string(recovery.task_id)).state, domain.Task_State.Done)
}

@(private = "file")
rv_submit :: proc(t: ^testing.T, fx: ^Fixture, inst := "inst_w1") -> bool {
	confirm_holder(fx, inst)
	_, ok, err := lease_submit(&fx.svc, inst_auth(inst), Submit_Input{summary = "v", vcs_json = `{"head":"h1","dirty":false}`})
	return testing.expect(t, ok, fmt.tprintf("submit: %s", err.message))
}

@(private = "file")
rv_review :: proc(t: ^testing.T, fx: ^Fixture, inst, verdict: string) -> bool {
	confirm_holder(fx, inst)
	_, ok, err := review_post(&fx.svc, inst_auth(inst), Review_Input{verdict = verdict, summary = "r"})
	return testing.expect(t, ok, fmt.tprintf("%s by %s: %s", verdict, inst, err.message))
}

// Three rounds of changes requested: the ticket is stuck in review.
@(private = "file")
rv_oscillate :: proc(t: ^testing.T, fx: ^Fixture) -> bool {
	for _ in 0..<OSCILLATION_ROUNDS {
		if !rv_submit(t, fx) || !rv_review(t, fx, "inst_r1", "request_changes") do return false
	}
	return true
}

@(test)
test_recovery_off_by_default_changes_nothing :: proc(t: ^testing.T) {
	fx, log, _, ok := rv_setup(t, "rv_off")
	defer lease_fixture_close(fx, log)
	if !ok do return
	fx.svc.recovery_tasks = false
	chain, _, _ := iface.taskchain_get_chain(&fx.repo, "chain_rv_off")
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	if !rv_oscillate(t, fx) do return
	task := get_task(fx, "task_1")
	testing.expect(t, strings.contains(task.blocked_on_json, "oscillation"), "parked exactly as before")
	testing.expect_value(t, rv_count(fx), 0)
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.Blocked)
}

// Stuck in review: one transaction creates the task, the dependency and the
// revocations; completion clears the block and readies the ticket.
@(test)
test_recovery_oscillation_opens_and_resolves :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_osc")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	if !rv_oscillate(t, fx) do return
	task := get_task(fx, "task_1")
	recovery, edge, found := rv_task(fx, "task_1")
	if !testing.expect(t, found, "recovery edge") do return
	testing.expect(t, task.state == .Backlog && is_recovery_block(task.blocked_on_json), fmt.tprintf("waiting on recovery: %s", task.blocked_on_json))
	testing.expect_value(t, jsonx.extract_string(task.blocked_on_json, "ref", "", true, context.temp_allocator), string(recovery.task_id))
	testing.expect_value(t, edge.created_by_kind, ACTOR_HUB)
	rv_expect_strict(t, fx, "task_1")
	rv_expect_strict(t, fx, string(recovery.task_id))
	testing.expect_value(t, len(jsonx.extract_string_array(recovery.brief_json, "inputs", true, context.temp_allocator)), 2)
	testing.expect_value(t, recovery.state, domain.Task_State.Ready)
	testing.expect_value(t, brief_assignee(recovery.brief_json), "agt_c")
	testing.expect(t, strings.contains(recovery.description, "task_1") && strings.contains(recovery.description, "task fetch") && strings.contains(recovery.description, "sharpen or split"), recovery.description)
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.None)
	testing.expect_value(t, rv_attention(fx, string(recovery.task_id)), User_Attention.None)
	// Revoked and fenced; the lost attempt does not count.
	leases, _ := iface.taskchain_list_leases_by_task(&fx.repo, task.task_id)
	testing.expect_value(t, len(leases), 0)
	testing.expect_value(t, len(ownership_pending_stops(&fx.svc, task)), 1)
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "the old holder is stopped")
	attempts, _ := iface.taskchain_list_attempts_by_task(&fx.repo, task.task_id, "u1")
	for a in attempts do testing.expect(t, a.counts_toward_budget == (a.attempt_no != task.attempt_no), fmt.tprintf("attempt %d counts=%v", a.attempt_no, a.counts_toward_budget))
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, task.task_id, "u1")
	testing.expect_value(t, fold_task(evs, fold_input_for_task(task, true)).counting_attempts, 2)

	// Only the recovery task settles it: no answer, no edge removal, no verdict.
	_, aok, aerr := task_answer(&fx.svc, task, Actor{kind = ACTOR_AGENT, id = "inst_coord"}, "go")
	testing.expect(t, !aok && aerr.code == .Conflict, "answer refused while recovering")
	rmok, rmerr := work_dependency_remove(&fx.svc, "u1", Actor{kind = ACTOR_USER, id = "u1"}, chain.chain_id, edge.dependency_id, "skip")
	testing.expect(t, !rmok && rmerr.code == .Conflict, "recovery edge is hub-managed")
	_, vok, _ := review_post(&fx.svc, inst_auth("inst_coord"), Review_Input{task_id = "task_1", verdict = "approve", on_behalf_of = "user"})
	testing.expect(t, !vok, "the coordinator cannot approve a recovering ticket")

	if !rv_complete(t, fx, "task_1") do return
	task = get_task(fx, "task_1")
	testing.expect(t, task.state == .Ready && task.blocked_on_json == "", fmt.tprintf("ready again: %v %s", task.state, task.blocked_on_json))
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESOLVED), 1)
	// Fencing: no new lease until the old process is confirmed stopped.
	_, held := lease_of(fx, "inst_w1")
	testing.expect(t, !held, "no lease before the stop is confirmed")
	rv_set_status(fx, "inst_w1", "stopped")
	rv_confirm_stops(t, fx, "task_1")
	u, _, _ := begin_uow(&fx.svc)
	match_scope_note_full(chain.chain_id)
	_, _ = after_chain_change(&fx.svc, &u, chain.chain_id, "u1", .Task_Updated)
	_, _ = end_uow(&fx.svc, &u, true)
	lease, again := lease_of(fx, "inst_w1")
	testing.expect(t, again && lease.task_id == "task_1" && lease.attempt_no == 4, "a fresh lease")
	evs, _ = iface.taskchain_list_events_by_task(&fx.repo, task.task_id, "u1")
	testing.expect_value(t, fold_task(evs, fold_input_for_task(task, true)).counting_attempts, 2)
	// Never an input of the resumed attempt.
	testing.expect_value(t, scalar_int(fx, "SELECT COUNT(*) FROM work_input_receipts"), 0)
	_, rok, rerr := task_reopen(&fx.svc, get_task(fx, string(recovery.task_id)), Actor{kind = ACTOR_USER, id = "u1"})
	testing.expect(t, !rok && rerr.code == .Conflict, "a recovery task is never reopened")
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "rv_osc")
}

// Same ticket fails again: one recovery per ticket, the second failure escalates.
@(test)
test_recovery_second_failure_escalates :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_twice")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	if !rv_oscillate(t, fx) || !rv_complete(t, fx, "task_1") do return
	rv_set_status(fx, "inst_w1", "stopped")
	rv_confirm_stops(t, fx, "task_1")
	rv_set_status(fx, "inst_r1", "idle")
	u, _, _ := begin_uow(&fx.svc)
	match_scope_note_full(chain.chain_id)
	_, _ = after_chain_change(&fx.svc, &u, chain.chain_id, "u1", .Task_Updated)
	_, _ = end_uow(&fx.svc, &u, true)
	rv_set_status(fx, "inst_w1", "running")
	if !rv_oscillate(t, fx) do return
	task := get_task(fx, "task_1")
	testing.expect(t, task.state == .Backlog && is_recovery_escalated_block(task.blocked_on_json), task.blocked_on_json)
	rv_expect_strict(t, fx, "task_1")
	testing.expect_value(t, jsonx.extract_string(task.blocked_on_json, "escalation", "", true, context.temp_allocator), "failed_again")
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.Blocked)
	testing.expect_value(t, rv_count(fx), 1)
	// The user's answer runs it again, past a spent budget too.
	_, aok, aerr := task_answer(&fx.svc, task, Actor{kind = ACTOR_USER, id = "u1"}, "go on")
	testing.expect(t, aok, aerr.message)
	testing.expect_value(t, get_task(fx, "task_1").blocked_on_json, "")
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "rv_twice")
}

// Out of attempts.
@(test)
test_recovery_budget_exhausted_opens :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_budget")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r"],"budget":{"max_attempts":1}}`)
	if !rv_submit(t, fx) || !rv_review(t, fx, "inst_r1", "request_changes") do return
	_, _, found := rv_task(fx, "task_1")
	testing.expect(t, found && is_recovery_block(get_task(fx, "task_1").blocked_on_json), "recovery opened")
	if !rv_complete(t, fx, "task_1") do return
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.Ready)
	rv_set_status(fx, "inst_w1", "stopped")
	rv_confirm_stops(t, fx, "task_1")
	u, _, _ := begin_uow(&fx.svc)
	match_scope_note_full(chain.chain_id)
	_, _ = after_chain_change(&fx.svc, &u, chain.chain_id, "u1", .Task_Updated)
	_, _ = end_uow(&fx.svc, &u, true)
	_, held := lease_of(fx, "inst_w1")
	testing.expect(t, held, "the budget does not refuse the recovered attempt")
}

// Cancelling the recovery leaves the ticket parked with one user card.
@(test)
test_recovery_cancelled_parks_with_one_card :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_cancel")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	if !rv_oscillate(t, fx) do return
	recovery, _, _ := rv_task(fx, "task_1")
	err := cancel_task(&fx.svc, recovery, Actor{kind = ACTOR_AGENT, id = "inst_coord"}, "cannot fix")
	testing.expect(t, err.code == .None, err.message)
	task := get_task(fx, "task_1")
	testing.expect(t, task.state == .Backlog && is_recovery_escalated_block(task.blocked_on_json), task.blocked_on_json)
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.Blocked)
	testing.expect_value(t, rv_attention(fx, string(recovery.task_id)), User_Attention.None)
	_, edge, _ := rv_task(fx, "task_1")
	testing.expect(t, edge.removed_at != "" && edge.removed_by_kind == ACTOR_HUB, "the dependency ended")
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_ESCALATED), 1)
	boot(&fx.svc)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_ESCALATED), 1)
	_, aok, aerr := task_answer(&fx.svc, task, Actor{kind = ACTOR_USER, id = "u1"}, "try again")
	testing.expect(t, aok, aerr.message)
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.Ready)
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "rv_cancel")
}

// Brief outage: two minutes, then one restart; it comes back, no recovery task.
@(test)
test_recovery_grace_and_restart_heal_a_brief_outage :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_grace")
	defer lease_fixture_close(fx, log)
	if !ok do return
	rv_confirm_starts(log)
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	confirm_holder(fx, "inst_w1")
	rv_kill(fx, "inst_w1")
	testing.expect(t, is_agent_not_running_block(get_task(fx, "task_1").blocked_on_json), "blocked")
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.None)
	rv_tick(fx, RECOVERY_GRACE_SECONDS - 10)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 0)
	rv_tick(fx, 15)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 1)
	task := get_task(fx, "task_1")
	testing.expect(t, task.state == .In_Progress && task.blocked_on_json == "", fmt.tprintf("restarted: %v %s", task.state, task.blocked_on_json))
	_, held := lease_of(fx, "inst_w1")
	testing.expect(t, held && rv_count(fx) == 0, "the same holder, no recovery task")
}

// Without a running agent: the restart did not help, so a recovery task opens.
@(test)
test_recovery_opens_after_failed_restart :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_dead")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	confirm_holder(fx, "inst_w1")
	rv_kill(fx, "inst_w1")
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	rv_kill(fx, "inst_w1")
	testing.expect(t, is_agent_not_running_block(get_task(fx, "task_1").blocked_on_json) && rv_count(fx) == 0, "second grace")
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.None)
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	task := get_task(fx, "task_1")
	recovery, _, found := rv_task(fx, "task_1")
	testing.expect(t, found && is_recovery_block(task.blocked_on_json), task.blocked_on_json)
	rv_expect_strict(t, fx, "task_1")
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 1)
	testing.expect_value(t, recovery.state, domain.Task_State.Ready)
	testing.expect_value(t, len(ownership_pending_stops(&fx.svc, task)), 1)
	attempts, _ := iface.taskchain_list_attempts_by_task(&fx.repo, task.task_id, "u1")
	for a in attempts do testing.expect(t, !a.counts_toward_budget, "the lost attempt does not count")
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "rv_dead")
}

// An agent alive on an unreachable machine: the fence holds the next lease.
@(test)
test_recovery_fences_an_unreachable_holder :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_fence")
	defer lease_fixture_close(fx, log)
	if !ok do return
	seed_bridge(fx, "br_2")
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	if !rv_oscillate(t, fx) do return
	stop := ownership_pending_stops(&fx.svc, get_task(fx, "task_1"))[0]
	rv_set_status(fx, "inst_w1", "unreachable")
	if !rv_complete(t, fx, "task_1") do return
	// The coordinator reassigned it to a fresh agent on another machine.
	seed_agent(fx, "agt_w2")
	seed_fleet(fx, chain, "agt_w2", bridge_id = "br_2")
	seed_instance(fx, chain, "inst_w2", "agt_w2", "br_2", "idle")
	task := get_task(fx, "task_1")
	task.brief_json = `{"goal":"g","acceptance":["a"],"assignee":"agt_w2","reviewers":["agt_r"]}`
	_, _, _ = iface.taskchain_save_task(&fx.repo, task)
	rematch :: proc(fx: ^Fixture, chain: domain.Task_Chain) {
		u, _, _ := begin_uow(&fx.svc)
		match_scope_note_full(chain.chain_id)
		_, _ = after_chain_change(&fx.svc, &u, chain.chain_id, "u1", .Task_Updated)
		_, _ = end_uow(&fx.svc, &u, true)
	}
	rematch(fx, chain)
	_, held := lease_of(fx, "inst_w2")
	testing.expect(t, !held, "no new writer while the old one may still write")
	_, sok, serr := lease_submit(&fx.svc, inst_auth("inst_w1"), Submit_Input{summary = "late", vcs_json = `{"head":"x","dirty":false}`})
	testing.expect(t, !sok && serr.code == .Conflict, "the revoked holder lost its lease")
	// A wrong generation does not lift the fence.
	wrong := fmt.tprintf(`{{"type":"command_result","command_id":"%s","ok":true,"payload":{{"status":"succeeded","result":{{"agent_instance_id":"inst_w1","expected_run_count":%d,"runtime_status":"stopped"}}}}}}`, stop.command_id, stop.run_count + 1)
	_, _ = confirm_ownership_stop_result(&fx.svc, stop.bridge_id, stop.command_id, wrong)
	rematch(fx, chain)
	_, held = lease_of(fx, "inst_w2")
	testing.expect(t, !held, "another generation's stop proves nothing")
	rv_confirm_stops(t, fx, "task_1")
	rematch(fx, chain)
	_, held = lease_of(fx, "inst_w2")
	testing.expect(t, held, "granted once the stop is confirmed")
}

// A machine that is offline never becomes a recovery task; it clears on reconnect.
@(test)
test_recovery_offline_machine_never_opens :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_offline")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	confirm_holder(fx, "inst_w1")
	set_bridge_status(fx, "br_1", false)
	lease, _ := lease_of(fx, "inst_w1")
	u, _, _ := begin_uow(&fx.svc)
	testing.expect_value(t, agent_not_running_in_uow(&fx.svc, &u, lease, "lost"), Expire_Result.Expired)
	_, _ = after_chain_change(&fx.svc, &u, chain.chain_id, "u1", .Instance_Terminal)
	_, _ = end_uow(&fx.svc, &u, true)
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.None)
	for _ in 0..<5 do rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	testing.expect_value(t, rv_count(fx), 0)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 0)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_ESCALATED), 0)
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.Blocked) // today's card, past the grace
	set_bridge_status(fx, "br_1", true)
	on_bridge_hello(&fx.svc, "br_1", nil)
	testing.expect(t, get_task(fx, "task_1").blocked_on_json == "" && rv_count(fx) == 0, "the reconnect cleared it")
}

// A person's stop is never overridden by the automatic restart.
@(test)
test_recovery_never_restarts_a_user_stop :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_userstop")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	confirm_holder(fx, "inst_w1")
	rv_kill(fx, "inst_w1")
	rv_set_status(fx, "inst_w1", "stopped", stopped_by = agent.STOPPED_BY_USER)
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 0)
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	testing.expect_value(t, inst.stopped_by, agent.STOPPED_BY_USER)
	testing.expect_value(t, rv_count(fx), 1)
}

// Review lease only: the failed reviewer loses its lease; the submission and
// the other review stay, and a verdict posted meanwhile is decided afterwards.
@(test)
test_recovery_failed_reviewer_loses_only_its_lease :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_review")
	defer lease_fixture_close(fx, log)
	if !ok do return
	seed_agent(fx, "agt_r2")
	seed_fleet(fx, chain, "agt_r2")
	seed_instance(fx, chain, "inst_r2", "agt_r2", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r","agt_r2"]}`)
	if !rv_submit(t, fx) do return
	confirm_holder(fx, "inst_r1")
	confirm_holder(fx, "inst_r2")
	rv_kill(fx, "inst_r1")
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	rv_kill(fx, "inst_r1")
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	task := get_task(fx, "task_1")
	if !testing.expect(t, is_recovery_block(task.blocked_on_json), fmt.tprintf("%v %s", task.state, task.blocked_on_json)) do return
	_, r1 := lease_of(fx, "inst_r1")
	r2_lease, r2 := lease_of(fx, "inst_r2")
	w_lease, w := lease_of(fx, "inst_w1")
	testing.expect(t, !r1, "failed reviewer's lease revoked")
	testing.expect(t, r2 && r2_lease.phase == domain.LEASE_PHASE_ACTIVE, "the other review stays")
	testing.expect(t, w && w_lease.phase == domain.LEASE_PHASE_WAITING && task.attempt_no == 1, "finished work stays")
	testing.expect(t, !wake_log_has_stop(log, "inst_w1") && !wake_log_has_stop(log, "inst_r2"), "nobody else is stopped")
	if !rv_review(t, fx, "inst_r2", "approve") do return
	testing.expect(t, is_recovery_block(get_task(fx, "task_1").blocked_on_json), "still waiting on recovery")
	// A second runtime failure meanwhile does not replace the recovery.
	if !rv_complete(t, fx, "task_1") do return
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.In_Review)
	rv_set_status(fx, "inst_r1", "stopped")
	rv_confirm_stops(t, fx, "task_1")
	u, _, _ := begin_uow(&fx.svc)
	match_scope_note_full(chain.chain_id)
	_, _ = after_chain_change(&fx.svc, &u, chain.chain_id, "u1", .Task_Updated)
	_, _ = end_uow(&fx.svc, &u, true)
	rv_set_status(fx, "inst_r1", "running")
	if !rv_review(t, fx, "inst_r1", "approve") do return
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.Done)
	testing.expect_value(t, get_task(fx, "task_1").attempt_no, 1)
}

// The gate is untouched: a dropped reviewer sends the ticket to the user.
@(test)
test_recovery_cannot_skip_a_reviewer :: proc(t: ^testing.T) {
	rv_recover_with_reviewers(t, "rv_skip", RV_BRIEF, `[]`, true)
}

// Nor can the coordinator make itself the reviewer and approve the ticket.
@(test)
test_recovery_coordinator_cannot_replace_a_reviewer :: proc(t: ^testing.T) {
	rv_recover_with_reviewers(t, "rv_swap", RV_BRIEF, `["agt_c"]`, true)
}

@(test)
test_recovery_coordinator_cannot_join_the_reviewers :: proc(t: ^testing.T) {
	rv_recover_with_reviewers(t, "rv_join", RV_BRIEF, `["agt_r","agt_c"]`, true)
}

// Another agent may take the failed reviewer's place.
@(test)
test_recovery_reviewer_may_be_replaced :: proc(t: ^testing.T) {
	rv_recover_with_reviewers(t, "rv_replace", RV_BRIEF, `["agt_r2"]`, false)
}

// A coordinator that was a reviewer before the failure stays one.
@(test)
test_recovery_keeps_a_coordinator_reviewer :: proc(t: ^testing.T) {
	rv_recover_with_reviewers(t, "rv_keep", `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r","agt_c"]}`, `["agt_r2","agt_c"]`, false)
}

// The reviewer agt_r fails, a recovery opens, the reviewers become `after` and
// the recovery completes.
@(private = "file")
rv_recover_with_reviewers :: proc(t: ^testing.T, tag, brief, after: string, weakened: bool, loc := #caller_location) {
	fx, log, chain, ok := rv_setup(t, tag)
	defer lease_fixture_close(fx, log)
	if !ok do return
	seed_agent(fx, "agt_r2")
	seed_fleet(fx, chain, "agt_r2")
	seed_instance(fx, chain, "inst_r2", "agt_r2", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1", brief = brief)
	if !rv_submit(t, fx) do return
	confirm_holder(fx, "inst_r1")
	rv_kill(fx, "inst_r1")
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	rv_kill(fx, "inst_r1")
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	task := get_task(fx, "task_1")
	if !testing.expect(t, is_recovery_block(task.blocked_on_json), task.blocked_on_json, loc = loc) do return
	task.brief_json = fmt.tprintf(`{{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":%s}}`, after)
	_, _, _ = iface.taskchain_save_task(&fx.repo, task)
	if !rv_complete(t, fx, "task_1") do return
	task = get_task(fx, "task_1")
	rv_expect_strict(t, fx, "task_1")
	if !weakened {
		testing.expect(t, task.state == .In_Review && task.blocked_on_json == "", fmt.tprintf("%v %s", task.state, task.blocked_on_json), loc = loc)
		testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_ESCALATED), 0, loc)
		return
	}
	testing.expect(t, task.state == .Backlog && is_recovery_escalated_block(task.blocked_on_json), fmt.tprintf("%v %s", task.state, task.blocked_on_json))
	testing.expect_value(t, jsonx.extract_string(task.blocked_on_json, "escalation", "", true, context.temp_allocator), "review_gate_weakened")
	testing.expect_value(t, count_events(fx, "task_1", EV_APPROVED), 0)
}

// The coordinator is down: it is woken once, then the user gets one card.
@(test)
test_recovery_coordinator_down_escalates :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_coorddown")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	rv_set_status(fx, "inst_coord", "failed", `{"message":"gone","class":"fatal"}`)
	if !rv_oscillate(t, fx) do return
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.None)
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 1)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_ESCALATED), 0)
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	task := get_task(fx, "task_1")
	testing.expect(t, is_recovery_escalated_block(task.blocked_on_json), task.blocked_on_json)
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.Blocked)
	testing.expect_value(t, rv_count(fx), 0)
	rv_tick(fx, 3600)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_ESCALATED), 1)
}

// The coordinator holds the failed ticket: Start card, no recovery task.
@(test)
test_recovery_coordinator_ticket_escalates_with_start_card :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_coordtask")
	defer lease_fixture_close(fx, log)
	if !ok do return
	rv_set_status(fx, "inst_coord", "failed", `{"message":"gone","class":"fatal"}`)
	_ = publish_coordinator_task(t, fx, chain, "task_1")
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.None)
	for _ in 0..<2 do rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	task := get_task(fx, "task_1")
	testing.expect(t, is_agent_not_running_block(task.blocked_on_json) && is_recovery_escalated_block(task.blocked_on_json), task.blocked_on_json)
	rv_expect_strict(t, fx, "task_1")
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "rv_coordtask")
	kind, badge := user_attention(&fx.svc, task)
	testing.expect(t, kind == .Blocked && badge == "agent_not_running", "Start agent card")
	testing.expect_value(t, rv_count(fx), 0)
	// Its start answers the block as before.
	rv_set_status(fx, "inst_coord", "running")
	confirm_holder(fx, "inst_coord")
	testing.expect_value(t, get_task(fx, "task_1").blocked_on_json, "")
}

// The recovery task itself gets stuck: the user, never another recovery.
@(test)
test_recovery_task_never_gets_its_own_recovery :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_self")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	if !rv_oscillate(t, fx) do return
	recovery, _, _ := rv_task(fx, "task_1")
	rv_set_status(fx, "inst_coord", "failed", `{"message":"gone","class":"fatal"}`)
	u, _, _ := begin_uow(&fx.svc)
	match_scope_note_full(chain.chain_id)
	_, _ = after_chain_change(&fx.svc, &u, chain.chain_id, "u1", .Task_Updated)
	_, _ = end_uow(&fx.svc, &u, true)
	for _ in 0..<3 do rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	rv_expect_strict(t, fx, string(recovery.task_id))
	stuck := get_task(fx, string(recovery.task_id))
	testing.expect(t, is_recovery_escalated_block(stuck.blocked_on_json), fmt.tprintf("%v %s", stuck.state, stuck.blocked_on_json))
	testing.expect_value(t, rv_count(fx), 1)
	testing.expect_value(t, rv_attention(fx, string(recovery.task_id)), User_Attention.Blocked)
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.None)
	// Storage refuses it too.
	now := platform.clock_now(&fx.clock)
	_, saved, _ := iface.taskchain_insert_work_dependency(&fx.repo, domain.Work_Dependency{dependency_id = "wdep_x", chain_id = chain.chain_id, owner_user_id = "u1", dependent = task_item_ref(recovery.task_id), prerequisite = task_item_ref("task_1"), created_by_kind = ACTOR_HUB, created_at = now, edge_kind = domain.WORK_EDGE_RECOVERY})
	testing.expect(t, !saved, "a recovery task cannot depend on a recovery")
}

// Unplaceable: after the grace, a recovery task.
@(test)
test_recovery_unplaceable_opens_after_grace :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_place")
	defer lease_fixture_close(fx, log)
	if !ok do return
	seed_agent(fx, "agt_x")
	task := publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"],"assignee":"agt_x"}`)
	testing.expect(t, task.state == .Ready && strings.contains(placement_body(fx, "task_1"), "worker_missing"), "unplaceable")
	testing.expect(t, recovery_hides_placement(&fx.svc, task), "no placement card while it may recover")
	rv_tick(fx, RECOVERY_GRACE_SECONDS - 10)
	testing.expect_value(t, rv_count(fx), 0)
	rv_tick(fx, 20)
	task = get_task(fx, "task_1")
	testing.expect(t, rv_count(fx) == 1 && is_recovery_block(task.blocked_on_json), task.blocked_on_json)
	seed_fleet(fx, chain, "agt_x")
	seed_instance(fx, chain, "inst_x", "agt_x", "br_1", "idle")
	if !rv_complete(t, fx, "task_1") do return
	_, held := lease_of(fx, "inst_x")
	testing.expect(t, held, "placed after the repair")
}

@(test)
test_recovery_offline_placement_never_opens :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_placeoff")
	defer lease_fixture_close(fx, log)
	if !ok do return
	set_bridge_status(fx, "br_1", false)
	task := publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	testing.expect(t, strings.contains(placement_body(fx, "task_1"), "bridge_offline"), "offline placement")
	for _ in 0..<3 do rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	testing.expect_value(t, rv_count(fx), 0)
	testing.expect(t, !recovery_hides_placement(&fx.svc, task), "today's placement card")
}

// A held ticket is a repair window: nothing opens until it is released.
@(test)
test_recovery_waits_for_a_hold :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_hold")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	confirm_holder(fx, "inst_w1")
	_, hok, herr := task_hold(&fx.svc, get_task(fx, "task_1"), Actor{kind = ACTOR_USER, id = "u1"}, "wait")
	testing.expect(t, hok, herr.message)
	rv_kill(fx, "inst_w1")
	for _ in 0..<3 do rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	testing.expect(t, rv_count(fx) == 0 && count_events(fx, "task_1", EV_RECOVERY_RESTARTED) == 0, "held")
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.Blocked)
	_, rok, rerr := task_release(&fx.svc, get_task(fx, "task_1"), Actor{kind = ACTOR_USER, id = "u1"})
	testing.expect(t, rok, rerr.message)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 1)
}

// The hub stops between any two steps: timers are rebuilt from durable state.
@(test)
test_recovery_survives_hub_restart :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_restart")
	defer lease_fixture_close(fx, log)
	if !ok do return
	restart :: proc(fx: ^Fixture) {
		drop := timers_pop_due(&fx.svc, max(i64))
		for &tm in drop do timer_destroy(&tm)
		delete(drop)
		boot(&fx.svc)
	}
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	confirm_holder(fx, "inst_w1")
	rv_kill(fx, "inst_w1")
	restart(fx) // during the first grace
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 0)
	rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 1)
	rv_kill(fx, "inst_w1")
	restart(fx) // after the restart: it is not repeated
	fixture_advance(fx, RECOVERY_GRACE_SECONDS + 5)
	restart(fx) // boot itself takes the due step
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESTARTED), 1)
	testing.expect_value(t, rv_count(fx), 1)
	restart(fx) // while open: nothing is repeated
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_OPENED), 1)
	testing.expect_value(t, rv_count(fx), 1)
	fx.svc.recovery_tasks = false // turned off: an open recovery still settles
	if !rv_complete(t, fx, "task_1") do return
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESOLVED), 1)
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.Ready)
	restart(fx)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_RESOLVED), 1)
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "rv_restart")
}

@(thread_local) rv_inject_orig: iface.Task_Event_Append_Proc
@(thread_local) rv_inject_kind: string
@(private = "file")
rv_inject_append :: proc(ctx: rawptr, event: domain.Task_Event) -> (domain.Task_Event, bool, domain.Domain_Error) {
	if rv_inject_kind != "" && event.kind == rv_inject_kind do return {}, false, domain.domain_error(.Internal_Error, "injected")
	return rv_inject_orig(ctx, event)
}

// All or nothing: a failure inside the opening leaves no task, edge or
// revocation, and the ticket escalates instead of staying hidden.
@(test)
test_recovery_open_is_atomic :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_atomic")
	defer lease_fixture_close(fx, log)
	if !ok do return
	rv_inject_orig = fx.repo.append_event
	fx.repo.append_event = rv_inject_append
	defer { fx.repo.append_event = rv_inject_orig; rv_inject_kind = "" }
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	tasks := scalar_int(fx, "SELECT COUNT(*) FROM tasks")
	for _ in 0..<OSCILLATION_ROUNDS - 1 {
		if !rv_submit(t, fx) || !rv_review(t, fx, "inst_r1", "request_changes") do return
	}
	if !rv_submit(t, fx) do return
	rv_inject_kind = EV_OWNERSHIP_STOP_REQUESTED // the last write of the opening
	if !rv_review(t, fx, "inst_r1", "request_changes") do return
	testing.expect_value(t, rv_count(fx), 0)
	testing.expect_value(t, scalar_int(fx, "SELECT COUNT(*) FROM tasks"), tasks)
	testing.expect_value(t, count_events(fx, "task_1", EV_RECOVERY_OPENED), 0)
	_, held := lease_of(fx, "inst_w1")
	testing.expect(t, held, "the claim is kept")
	task := get_task(fx, "task_1")
	testing.expect_value(t, jsonx.extract_string(task.blocked_on_json, "escalation", "", true, context.temp_allocator), "recovery_failed")
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.Blocked)
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "rv_atomic")
}

// The started-work guard still holds for everyone but the hub's recovery edge.
@(test)
test_recovery_edge_is_the_only_started_work_bypass :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_guard")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	_ = publish_task(t, fx, chain, "task_2", brief = `{"goal":"g","assignee":"agt_c"}`)
	testing.expect(t, get_task(fx, "task_1").attempt_no > 0, "started")
	for actor in ([]Actor{{kind = ACTOR_USER, id = "u1"}, {kind = ACTOR_AGENT, id = "inst_coord"}, hub_actor()}) {
		_, added, err := work_dependency_add(&fx.svc, "u1", actor, chain.chain_id, task_item_ref("task_1"), task_item_ref("task_2"))
		testing.expect(t, !added && strings.contains(err.details_json, "work_already_started"), "input edges keep the guard")
	}
	base := domain.Work_Dependency{dependency_id = "wdep_1", chain_id = chain.chain_id, owner_user_id = "u1", dependent = task_item_ref("task_1"), prerequisite = task_item_ref("task_2"), created_by_kind = ACTOR_AGENT, created_by_id = "inst_coord", created_at = platform.clock_now(&fx.clock), edge_kind = domain.WORK_EDGE_RECOVERY}
	_, saved, _ := iface.taskchain_insert_work_dependency(&fx.repo, base)
	testing.expect(t, !saved, "an agent cannot create a recovery edge")
	base.created_by_kind, base.edge_kind = ACTOR_HUB, domain.WORK_EDGE_INPUT
	_, saved, _ = iface.taskchain_insert_work_dependency(&fx.repo, base)
	testing.expect(t, !saved, "a hub input edge keeps the guard")
	base.edge_kind = domain.WORK_EDGE_RECOVERY
	_, saved, _ = iface.taskchain_insert_work_dependency(&fx.repo, base)
	testing.expect(t, saved, "the hub's recovery edge is accepted")
	removed, _ := iface.taskchain_remove_work_dependency(&fx.repo, chain.chain_id, "u1", "wdep_1", base.created_at, ACTOR_USER, "u1", "x")
	testing.expect(t, !removed, "only the hub ends it")
	testing.expect(t, sqlite.exec(&fx.conn, "UPDATE work_dependencies SET edge_kind = 'input' WHERE dependency_id = 'wdep_1'") == false, "immutable kind")
}

// Workflow-managed tickets: the stage ticket waits, the run keeps running.
@(test)
test_recovery_workflow_ticket :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_wf")
	defer lease_fixture_close(fx, log)
	if !ok do return
	workflow_example_definition(t, fx, "rv_wf", `{"schema":"workflow.v1","name":"rv_wf","stages":[{"key":"build","title":"Build","brief":{"assignee":"agt_w","reviewers":["agt_r"],"goal":"g","acceptance":["a"]}},{"key":"after","depends_on":["build"],"title":"After","brief":{"assignee":"agt_w","goal":"g","acceptance":["a"]}}]}`)
	run, rok, rerr := workflow_run(&fx.svc, "u1", Actor{kind = ACTOR_USER, id = "u1"}, Workflow_Run_Input{chain_id = string(chain.chain_id), ref = "rv_wf", request_id = "r1", inputs_json = "{}"})
	if !testing.expect(t, rok, rerr.message) do return
	stage_id := ""
	tasks, _ := iface.taskchain_list_tasks_by_chain(&fx.repo, chain.chain_id, "u1")
	for task in tasks do if task.stage_key == "build" do stage_id = string(task.task_id)
	if !testing.expect(t, stage_id != "", "stage task") || !rv_oscillate(t, fx) do return
	running :: proc(fx: ^Fixture, run: domain.Workflow_Run) -> string {
		wf, _, _ := workflow_context(&fx.svc, run.run_id, "u1")
		return wf.execution.state
	}
	recovery, _, found := rv_task(fx, stage_id)
	if !testing.expect(t, found, get_task(fx, stage_id).blocked_on_json) do return
	testing.expect(t, recovery.stage_key == "" && recovery.workflow_run_id == "", "an ordinary ticket")
	testing.expect_value(t, get_task(fx, stage_id).state, domain.Task_State.Backlog)
	testing.expect_value(t, running(fx, run), domain.WORKFLOW_EXECUTION_RUNNING)
	if !rv_complete(t, fx, stage_id) do return
	testing.expect_value(t, get_task(fx, stage_id).state, domain.Task_State.Ready)
	testing.expect_value(t, running(fx, run), domain.WORKFLOW_EXECUTION_RUNNING)
	// The second failure parks it on the user; the run still does not fail.
	rv_set_status(fx, "inst_w1", "stopped")
	rv_confirm_stops(t, fx, stage_id)
	u, _, _ := begin_uow(&fx.svc)
	match_scope_note_full(chain.chain_id)
	_, _ = after_chain_change(&fx.svc, &u, chain.chain_id, "u1", .Task_Updated)
	_, _ = end_uow(&fx.svc, &u, true)
	rv_set_status(fx, "inst_w1", "running")
	if !rv_oscillate(t, fx) do return
	testing.expect(t, is_recovery_escalated_block(get_task(fx, stage_id).blocked_on_json), "escalated")
	testing.expect_value(t, running(fx, run), domain.WORKFLOW_EXECUTION_RUNNING)
	testing.expect_value(t, rv_count(fx), 1)
}

// Agent questions and merge conflicts are not system problems.
@(test)
test_recovery_ignores_questions :: proc(t: ^testing.T) {
	fx, log, chain, ok := rv_setup(t, "rv_question")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = publish_task(t, fx, chain, "task_1", brief = RV_BRIEF)
	confirm_holder(fx, "inst_w1")
	_, bok, berr := lease_block(&fx.svc, inst_auth("inst_w1"), Block_Input{waiting_on_json = `{"kind":"user","reason":"A or B?"}`})
	testing.expect(t, bok, berr.message)
	for _ in 0..<3 do rv_tick(fx, RECOVERY_GRACE_SECONDS + 5)
	testing.expect_value(t, rv_count(fx), 0)
	testing.expect_value(t, rv_attention(fx, "task_1"), User_Attention.Blocked)
}

