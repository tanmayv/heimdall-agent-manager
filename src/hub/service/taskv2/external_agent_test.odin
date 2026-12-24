package taskv2

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"

// The shared fixture reads an unknown status as never started; answer an
// external row the way production liveness does.
@(private = "file")
external_process_fact :: proc(inst: domain.Agent_Instance) -> agent.Agent_Liveness {
	if domain.agent_instance_is_external(inst) do return agent.agent_liveness(nil, inst, cache_only = true)
	return fixture_process_fact(inst)
}

// An external instance of a fleet agent is inert for the matcher: it takes
// no capacity slot, is never woken, granted or stopped, and a bridge instance
// of the same agent still gets the work (docs/plans/external-agents.md X2).
@(test)
test_matcher_ignores_external_instance_of_fleet_agent :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_external")
	defer lease_fixture_close(fx, log)
	if !ok do return
	fx.svc.fixture_process_fact = external_process_fact
	chain := seed_live_chain(t, fx, "chain_x")
	seed_fleet(fx, chain, "agt_w", capacity = 1)
	ext := seed_instance(fx, chain, "inst_ext", "agt_w", "", domain.RUNTIME_STATUS_EXTERNAL)
	testing.expect(t, domain.agent_instance_is_external(ext), "seeded an external row")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")

	t1 := publish_task(t, fx, chain, "task_1")
	testing.expect_value(t, t1.state, domain.Task_State.In_Progress)
	lease, held := lease_of(fx, "inst_w1")
	testing.expect(t, held, "the bridge instance holds the lease")
	testing.expect_value(t, lease.task_id, t1.task_id)
	_, ext_held := lease_of(fx, "inst_ext")
	testing.expect(t, !ext_held, "the external instance is never granted work")
	testing.expect(t, !wake_log_has_run(log, "inst_ext"), "the external instance is never woken")

	// Completing the work stops the bridge holder only.
	submit_via_release(t, fx, lease)
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "the holder is stopped")
	testing.expect(t, !wake_log_has_stop(log, "inst_ext"), "the external instance is never stopped")
	row, _, _ := iface.agent_get_instance(&fx.agents, "inst_ext")
	testing.expect_value(t, row.runtime_status, domain.RUNTIME_STATUS_EXTERNAL)
	testing.expect_value(t, row.bridge_id, "")
}

// The capacity scan alone: an external instance (attached or detached) never
// occupies a slot, so it cannot block a JIT launch for its agent.
@(test)
test_reuse_scan_does_not_count_external_instance :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_external_scan")
	defer lease_fixture_close(fx, log)
	if !ok do return
	fx.svc.fixture_process_fact = external_process_fact
	chain := seed_live_chain(t, fx, "chain_xs")
	seed_fleet(fx, chain, "agt_w", capacity = 1)
	seed_instance(fx, chain, "inst_ext", "agt_w", "", domain.RUNTIME_STATUS_EXTERNAL)
	ctx, cok, cerr := load_match_context(&fx.svc, chain, with_tasks = false)
	defer destroy_match_context(&ctx)
	if !testing.expect(t, cok, cerr.message) do return
	found := false
	for inst in ctx.instances do if inst.agent_instance_id == "inst_ext" do found = true
	testing.expect(t, found, "the external member is in the match context")
	fleet := domain.Task_Chain_Fleet{task_chain_id = chain.chain_id, agent_id = "agt_w", capacity = 1}
	scan := reuse_scan(&fx.svc, nil, &ctx, domain.Task{task_id = "task_x", chain_id = chain.chain_id}, fleet, "", "br_1", domain.LEASE_KIND_WORK, "")
	testing.expect_value(t, scan.occupied, 0)
	testing.expect_value(t, scan.verification_wait, "")
	testing.expect(t, !scan.have_live && !scan.have_warm, "an external instance is never a reuse candidate")
	// Nor while it holds a task: the agent's other tasks still launch.
	ctx.held["inst_ext"] = true
	scan = reuse_scan(&fx.svc, nil, &ctx, domain.Task{task_id = "task_x", chain_id = chain.chain_id}, fleet, "", "br_1", domain.LEASE_KIND_WORK, "")
	testing.expect_value(t, scan.occupied, 0)
}

// An external-runner fleet row (docs/plans/external-agents.md 12.7 R1): the
// matcher never launches or wakes a Bridge instance for its work, a Bridge
// instance of the same agent is refused on lease next, and dispatch says
// the work waits for an external agent.
@(test)
test_external_runner_row_is_never_launched_on_a_bridge :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_external_runner")
	defer lease_fixture_close(fx, log)
	if !ok do return
	fx.svc.fixture_process_fact = external_process_fact
	chain := seed_live_chain(t, fx, "chain_xr")
	seed_fleet(fx, chain, "agt_w", capacity = 1, runner = domain.FLEET_RUNNER_EXTERNAL)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_ext", "agt_w", "", domain.RUNTIME_STATUS_EXTERNAL)

	t1 := publish_task(t, fx, chain, "task_1")
	testing.expect_value(t, t1.state, domain.Task_State.Ready)
	_, bridge_held := lease_of(fx, "inst_w1")
	testing.expect(t, !bridge_held, "the bridge instance is never granted external work")
	testing.expect(t, !wake_log_has_run(log, "inst_w1"), "the bridge instance is never woken for it")
	testing.expect(t, !wake_log_has_run(log, "inst_ext"), "the external instance is never woken")

	res, nok, _ := lease_next(&fx.svc, inst_auth("inst_w1"), Lease_Next_Input{})
	testing.expect(t, nok && res.status == "none", res.status)
	testing.expect(t, strings.contains(res.reason, "external agent"), res.reason)

	// An explicit claim is refused the same way, by the instance itself or
	// for it by the user.
	_, cok, cerr := lease_claim(&fx.svc, inst_auth("inst_w1"), Lease_Claim_Input{task_id = t1.task_id})
	testing.expect(t, !cok && strings.contains(cerr.message, "external agent"), cerr.message)
	_, uok, uerr := lease_claim(&fx.svc, user_auth(), Lease_Claim_Input{task_id = t1.task_id, instance_id = "inst_w1"})
	testing.expect(t, !uok && strings.contains(uerr.message, "external agent"), uerr.message)
	_, tok, terr := lease_transfer(&fx.svc, user_auth(), Lease_Claim_Input{task_id = t1.task_id, instance_id = "inst_w1", reason = "move", request_id = "req_t1"})
	testing.expect(t, !tok && strings.contains(terr.message, "external agent"), terr.message)
	_, bridge_held = lease_of(fx, "inst_w1")
	testing.expect(t, !bridge_held, "no claim reached the bridge instance")
	// The external instance's own inline grant needs PR 80's bridge-less
	// grant path; its test lands with the pull-loop change (12.7 R4).
	blockers := dispatch_blockers(&fx.svc, chain, get_task(fx, "task_1"))
	found := false
	for b in blockers do if strings.contains(b, "external agent") do found = true
	testing.expect(t, found, "dispatch blockers say the work waits for an external agent")
}

// Switching a row to external agents while a Bridge instance waits on its
// task (submitted, then changes requested): the rework never wakes or
// restarts that instance, and an external agent's claim takes the work over,
// releasing the waiting claim and stopping the Bridge holder (12.7 R1).
@(test)
test_external_takeover_of_waiting_bridge_claim :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_external_takeover")
	defer lease_fixture_close(fx, log)
	if !ok do return
	fx.svc.fixture_process_fact = external_process_fact
	chain := seed_live_chain(t, fx, "chain_xt")
	seed_fleet(fx, chain, "agt_w", capacity = 1)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	task := publish_task(t, fx, chain, "task_xt")
	task.requires_user_approval = true
	_, _, _ = iface.taskchain_save_task(&fx.repo, task)
	confirm_holder(fx, "inst_w1")
	_, submitted, serr := lease_submit(&fx.svc, inst_auth("inst_w1"), Submit_Input{summary = "first revision"})
	if !testing.expect(t, submitted, serr.message) do return
	// The user switches the row to external agents only.
	seed_fleet(fx, chain, "agt_w", capacity = 1, runner = domain.FLEET_RUNNER_EXTERNAL)
	wake_log_reset(log)
	_, reviewed, rerr := user_review(&fx.svc, user_auth(), task.task_id, Review_Input{verdict = "request_changes", summary = "revise"})
	if !testing.expect(t, reviewed, rerr.message) do return
	testing.expect(t, !wake_log_has_run(log, "inst_w1"), "rework does not wake the Bridge holder")
	waiting, held := lease_of(fx, "inst_w1")
	testing.expect(t, held && waiting.phase == domain.LEASE_PHASE_WAITING, "the claim waits for a takeover")
	target, restartable, _, terr := recovery_restart_target(&fx.svc, get_task(fx, "task_xt"), Recovery_Problem{agent_id = "agt_w"})
	testing.expect(t, terr.code == .None && target == "" && !restartable, "recovery never restarts the Bridge holder")

	seed_instance(fx, chain, "inst_ext", "agt_w", "", domain.RUNTIME_STATUS_EXTERNAL)
	// The Bridge holder may still be running in its worktree: the takeover
	// revokes its claim with a fenced stop and grants nothing until the stop
	// is confirmed.
	pending, accepted, perr := lease_claim(&fx.svc, inst_auth("inst_ext"), Lease_Claim_Input{task_id = task.task_id})
	if !testing.expectf(t, accepted && pending.status == "stop_pending", "external takeover waits for the stop: %s %s", pending.status, perr.message) do return
	_, still := lease_of(fx, "inst_w1")
	testing.expect(t, !still, "the Bridge holder's waiting claim is revoked")
	_, early := lease_of(fx, "inst_ext")
	testing.expect(t, !early, "nothing is granted before the stop is confirmed")
	testing.expect(t, ownership_cleanup_pending(&fx.svc, get_task(fx, "task_xt")), "a fenced stop is pending")
	_, again, aerr := lease_claim(&fx.svc, inst_auth("inst_ext"), Lease_Claim_Input{task_id = task.task_id})
	testing.expect(t, !again && aerr.code == .Conflict, "a retry before confirmation is refused")
	confirm_pending_ownership_stop_for_test(t, fx, get_task(fx, "task_xt"), "inst_w1")
	claim, claimed, cerr := lease_claim(&fx.svc, inst_auth("inst_ext"), Lease_Claim_Input{task_id = task.task_id})
	if !testing.expectf(t, claimed, "external claim after the stop: %s", cerr.message) do return
	testing.expect_value(t, claim.status, "granted")
	ext, ext_held := lease_of(fx, "inst_ext")
	testing.expect(t, ext_held && ext.task_id == task.task_id, "the external agent holds the work")
}

// Two external sessions each stop with a report: each report is its own
// attempt's, so the second never erases the first. A stopped report does
// not count toward the budget; a failed one does.
@(test)
test_external_stopped_reports_each_keep_their_attempt :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_external_reports")
	defer lease_fixture_close(fx, log)
	if !ok do return
	fx.svc.fixture_process_fact = external_process_fact
	chain := seed_live_chain(t, fx, "chain_xrep")
	seed_fleet(fx, chain, "agt_w", capacity = 1, runner = domain.FLEET_RUNNER_EXTERNAL)
	seed_instance(fx, chain, "inst_ext1", "agt_w", "", domain.RUNTIME_STATUS_EXTERNAL)
	seed_instance(fx, chain, "inst_ext2", "agt_w", "", domain.RUNTIME_STATUS_EXTERNAL)
	task := publish_task(t, fx, chain, "task_xrep")
	first, fok, ferr := lease_claim(&fx.svc, inst_auth("inst_ext1"), Lease_Claim_Input{task_id = task.task_id})
	if !testing.expectf(t, fok && first.status == "granted", "first claim: %s", ferr.message) do return
	_, h1, herr1 := lease_handoff(&fx.svc, inst_auth("inst_ext1"), Handoff_Input{lease_id = first.lease.lease_id, summary = "first report", ends_attempt = true})
	if !testing.expectf(t, h1, "first report: %s", herr1.message) do return
	second, sok, serr := lease_claim(&fx.svc, inst_auth("inst_ext2"), Lease_Claim_Input{task_id = task.task_id})
	if !testing.expectf(t, sok && second.status == "granted", "second claim: %s", serr.message) do return
	testing.expect(t, second.lease.attempt_no == first.lease.attempt_no + 1, "the next session starts its own attempt")
	_, h2, herr2 := lease_handoff(&fx.svc, inst_auth("inst_ext2"), Handoff_Input{lease_id = second.lease.lease_id, summary = "second report", ends_attempt = true, counting = true})
	if !testing.expectf(t, h2, "second report: %s", herr2.message) do return
	current := get_task(fx, "task_xrep")
	one, found1 := get_facet(&fx.svc, current, first.lease.attempt_no, FACET_HANDOFF)
	two, found2 := get_facet(&fx.svc, current, second.lease.attempt_no, FACET_HANDOFF)
	testing.expect(t, found1 && strings.contains(one.body_json, "first report"), "the first report is kept")
	testing.expect(t, found2 && strings.contains(two.body_json, "second report"), "the second report is its own")
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, current.task_id, current.owner_user_id)
	view := fold_task(evs, fold_input_for_task(current, true))
	testing.expect_value(t, view.counting_attempts, 1)
}

// The pack's previous-attempt note counts attempts as the fold does: an
// external session's ends_attempt handoff closes its attempt, a plain
// handoff continues it.
@(test)
test_heartbeat_note_counts_ended_attempts :: proc(t: ^testing.T) {
	ev :: proc(kind, payload: string) -> domain.Task_Event {return {kind = kind, payload_json = payload}}
	ended := []domain.Task_Event{
		ev(EV_LEASE_GRANTED, `{"kind":"work"}`), ev(EV_HEARTBEAT, `{"note":"first"}`),
		ev(EV_HANDOFF, `{"kind":"work","ends_attempt":true,"counting":false}`),
		ev(EV_LEASE_GRANTED, `{"kind":"work"}`), ev(EV_HEARTBEAT, `{"note":"second"}`),
	}
	testing.expect_value(t, last_heartbeat_note_for_attempt(ended, 1), "first")
	testing.expect_value(t, last_heartbeat_note_for_attempt(ended, 2), "second")
	continued := []domain.Task_Event{
		ev(EV_LEASE_GRANTED, `{"kind":"work"}`), ev(EV_HEARTBEAT, `{"note":"first"}`),
		ev(EV_HANDOFF, `{"kind":"work"}`),
		ev(EV_LEASE_GRANTED, `{"kind":"work"}`), ev(EV_HEARTBEAT, `{"note":"still first"}`),
		ev(EV_HANDOFF, `{"kind":"review"}`),
	}
	testing.expect_value(t, last_heartbeat_note_for_attempt(continued, 1), "still first")
	testing.expect_value(t, last_heartbeat_note_for_attempt(continued, 2), "")
}
