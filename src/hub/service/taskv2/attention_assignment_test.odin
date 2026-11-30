package taskv2

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import project "odin_test:hub/service/project"

assignment_fixture_source :: proc(ctx: rawptr, auth: contracts.Auth_Context, id: domain.Card_ID) -> (Attention_Assignment_Source, domain.Domain_Error) {
	if auth.user_id != "u1" do return {}, domain.domain_error(.Not_Found, "card not found")
	return (^Attention_Assignment_Source)(ctx)^, {}
}

assign_for_test :: proc(fx: ^Fixture, source: ^Attention_Assignment_Source, req: contracts.Attention_Assign_Input, auth: contracts.Auth_Context = {kind=.Session, user_id="u1"}) -> (domain.Attention_Assignment, domain.Domain_Error) {
	return attention_assign(&fx.svc, auth, "crd_fixture", req, source, assignment_fixture_source)
}

@(test)
test_attention_assignment_recommends_without_deciding :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_recommend")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_rec")
	seed_agent(fx, "agt_check")
	seed_instance(fx, chain, "inst_author", "agt_w", "br_1", "running")
	seed_instance(fx, chain, "inst_check", "agt_check", "br_1", "running")
	source := publish_task(t, fx, chain, "source_approval", brief=`{"goal":"Plan","acceptance":["a"],"assignee":"agt_w","requires_user_approval":true}`)
	source.requires_user_approval = true
	_, _, _ = iface.taskchain_save_task(&fx.repo, source)
	claim, claimed, ce := lease_claim(&fx.svc, inst_auth("inst_author"), {task_id=source.task_id})
	if !testing.expect(t, claimed, ce.message) do return
	_, submitted, se := lease_submit(&fx.svc, inst_auth("inst_author"), {lease_id=claim.lease.lease_id, summary="Plan ready"})
	if !testing.expect(t, submitted, se.message) do return
	ref := Attention_Assignment_Source{chain_id=chain.chain_id, task_id=source.task_id, review=true, marker="first", brief="Review the submitted plan."}

	_, author_err := assign_for_test(fx, &ref, {request_id="author", agent_id="agt_w"})
	testing.expect(t, author_err.code == .Forbidden && strings.contains(author_err.details_json,"author_self_review"), "the work's author is not eligible")
	_, coord_err := assign_for_test(fx, &ref, {request_id="decider", agent_id="agt_c"})
	testing.expect(t, coord_err.code == .Forbidden && strings.contains(coord_err.details_json,"deciding_identity"), "a coordinator who can proxy a verdict is not eligible")
	input := contracts.Attention_Assign_Input{request_id="once", agent_id="agt_check"}
	_, token_err := assign_for_test(fx, &ref, input, inst_auth("inst_check"))
	testing.expect_value(t, token_err.code, domain.Error_Code.Forbidden)
	_, foreign_err := assign_for_test(fx, &ref, input, {kind=.Session, user_id="foreigner"})
	testing.expect_value(t, foreign_err.code, domain.Error_Code.Not_Found)

	a, err := assign_for_test(fx, &ref, input)
	if !testing.expect(t, err.code == .None, err.message) do return
	same, replay_err := assign_for_test(fx, &ref, input)
	testing.expect(t, replay_err.code == .None && same.work_task_id == a.work_task_id, "a retry points to the original recommendation")
	conflicting := input
	conflicting.agent_id = "agt_c"
	_, conflict := assign_for_test(fx, &ref, conflicting)
	testing.expect_value(t, conflict.code, domain.Error_Code.Conflict)
	_, denied, ve := review_post(&fx.svc, inst_auth("inst_check"), {task_id=string(source.task_id), verdict="approve", on_behalf_of="user"})
	testing.expect(t, !denied && strings.contains(ve.details_json, "assigned_agent_cannot_decide"), "source guard denies a proxy verdict while assigned")
	_, token_back := attention_take_back(&fx.svc, inst_auth("inst_check"), a.card_id, a.request_id)
	testing.expect_value(t, token_back.code, domain.Error_Code.Forbidden)

	confirm_holder(fx, "inst_check")
	_, returned, re := lease_submit(&fx.svc, inst_auth("inst_check"), {summary="Recommend keeping the user gate."})
	if !testing.expect(t, returned, re.message) do return
	done, replay := assign_for_test(fx, &ref, input)
	testing.expect_value(t, replay.code, domain.Error_Code.None)
	testing.expect_value(t, done.status, "returned")
	testing.expect_value(t, attention_assignment_details(&fx.svc, done), "Recommend keeping the user gate.")
	_, after_submit := attention_take_back(&fx.svc, user_auth(), a.card_id, a.request_id)
	testing.expect_value(t, after_submit.code, domain.Error_Code.Conflict)
	original := get_task(fx, string(source.task_id))
	testing.expect(t, original.requires_user_approval && original.state == .In_Review, "recommendation did not decide or change the original gate")
	reviews, _ := iface.taskchain_list_reviews_by_task(&fx.repo, source.task_id, "u1")
	testing.expect_value(t, len(reviews), 0)
}

@(test)
test_attention_assignment_new_instance_rolls_back_membership :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_rollback")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_rec_rollback")
	seed_agent(fx, "agt_check")
	ref := Attention_Assignment_Source{marker="message", brief="Recommend an answer."}
	placement := contracts.Attention_New_Instance{bridge_id="br_1", provider="claude", model="claude-opus-5-5"}
	input := contracts.Attention_Assign_Input{request_id="once", agent_id="agt_check", new_instance=&placement}
	_, no_chain := assign_for_test(fx, &ref, input)
	testing.expect(t, strings.contains(no_chain.details_json,"chain_required"), "chainless source requires a destination")
	input.chain_id = string(chain.chain_id)
	member := fx.repo.save_member
	fx.repo.save_member = proc(_: rawptr, _: domain.Task_Chain_Member) -> (domain.Task_Chain_Member, bool, domain.Domain_Error) {
		return {}, false, domain.domain_error(.Internal_Error, "injected member write failure")
	}
	_, member_failure := assign_for_test(fx, &ref, input)
	fx.repo.save_member = member
	testing.expect_value(t, member_failure.message, "injected member write failure")
	insert := fx.repo.assignments.insert
	fx.repo.assignments.insert = proc(_: rawptr, _: domain.Attention_Assignment) -> domain.Domain_Error {
		return domain.domain_error(.Conflict, "injected failure after instance, member and task creation")
	}
	_, partial := assign_for_test(fx, &ref, input)
	fx.repo.assignments.insert = insert
	if !testing.expect(t, strings.contains(partial.message,"injected failure"), partial.message) do return
	instances, _ := iface.agent_list_instances_by_chain(&fx.agents, "u1", string(chain.chain_id))
	members, _ := iface.taskchain_list_members_by_chain(&fx.repo, chain.chain_id, "u1")
	tasks, _ := iface.taskchain_list_tasks_by_chain(&fx.repo, chain.chain_id, "u1")
	testing.expect_value(t, len(instances), 1)
	testing.expect_value(t, len(members), 1)
	testing.expect_value(t, len(tasks), 0)
	testing.expect_value(t, len(log.cmds), 0)

	a, assigned := assign_for_test(fx, &ref, input)
	if !testing.expect(t, assigned.code == .None, assigned.message) do return
	testing.expect(t, a.instance_id != "", "one new instance is named")
	members, _ = iface.taskchain_list_members_by_chain(&fx.repo, chain.chain_id, "u1")
	testing.expect_value(t, len(members), 2)
	back, back_err := attention_take_back(&fx.svc, user_auth(), a.card_id, a.request_id)
	testing.expect(t, back_err.code == .None && back.status == "taken_back", back_err.message)
	back_again, again_err := attention_take_back(&fx.svc, user_auth(), a.card_id, a.request_id)
	testing.expect(t, again_err.code == .None && back_again.status == back.status, "take back is idempotent")
	testing.expect_value(t, get_task(fx, string(a.work_task_id)).state, domain.Task_State.Cancelled)
}

@(test)
test_attention_assignment_fix_uses_fence_and_restores_block_on_stop :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_fix")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_fix")
	seed_agent(fx, "agt_fix")
	seed_bridge(fx, "br_other")
	seed_instance(fx, chain, "inst_author", "agt_w", "br_1", "running")
	seed_instance(fx, chain, "inst_fix", "agt_fix", "br_1", "running")
	source := publish_task(t, fx, chain, "source_fix", brief=`{"goal":"Repair","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r"],"requires_user_approval":true}`, bridge_pin="br_1")
	source.requires_user_approval = true
	_, _, _ = iface.taskchain_save_task(&fx.repo, source)
	old, held, oe := lease_claim(&fx.svc, inst_auth("inst_author"), {task_id=source.task_id})
	if !testing.expect(t, held, oe.message) do return
	ref := Attention_Assignment_Source{chain_id=chain.chain_id, task_id=source.task_id, fix=true, marker="placement", brief="Fix the placement."}
	_, reviewer := assign_for_test(fx, &ref, {request_id="reviewer", agent_id="agt_r"})
	testing.expect(t, reviewer.code == .Forbidden && strings.contains(reviewer.details_json,"reviewer_is_assignee"), "the destination cannot be a reviewer")
	other := contracts.Attention_New_Instance{bridge_id="br_other"}
	_, remote := assign_for_test(fx, &ref, {request_id="remote", agent_id="agt_fix", new_instance=&other})
	testing.expect(t, remote.code == .Conflict && strings.contains(remote.details_json,"wrong_machine"), "the worktree cannot move to another machine")
	a, ae := assign_for_test(fx, &ref, {request_id="fix", agent_id="agt_fix"})
	if !testing.expect(t, ae.code == .None, ae.message) do return
	testing.expect_value(t, a.work_task_id, source.task_id)
	reservation, reserved := lease_of(fx, "inst_fix")
	testing.expect(t, reserved && reservation.phase == domain.LEASE_PHASE_WAITING, "the replacement waits for the old process fence")
	_, late, le := lease_submit(&fx.svc, inst_auth("inst_author"), {lease_id=old.lease.lease_id, summary="late old submit"})
	testing.expect(t, !late && strings.contains(le.message,"lease_lost"), "the old writer cannot submit")
	confirm_pending_ownership_stop_for_test(t, fx, source, "inst_author")
	next, next_held := lease_of(fx, "inst_fix")
	if !testing.expect(t, next_held && next.phase == domain.LEASE_PHASE_ACTIVE, "receipt activates the replacement") do return
	testing.expect_value(t, next.attempt_no, old.lease.attempt_no+1)
	fresh := get_task(fx, string(source.task_id))
	testing.expect(t, fresh.requires_user_approval && strings.contains(fresh.brief_json,`"agt_r"`), "reviewers and user gate survive takeover")
	seed_fleet(fx, chain, "agt_w")
	on_instance_user_stopped(&fx.svc, "inst_fix")
	after := get_task(fx, string(source.task_id))
	testing.expect_value(t, brief_assignee(after.brief_json), "agt_w")
	testing.expect_value(t, after.blocked_on_json, source.blocked_on_json)
	testing.expect_value(t, after.bridge_id, source.bridge_id)
	back, be := attention_take_back(&fx.svc, user_auth(), a.card_id, a.request_id)
	testing.expect(t, be.code == .None && back.status == "stopped", "stop returned the card and Take back is already satisfied")
	_, pre_fence := lease_of(fx, "inst_author")
	testing.expect(t, !pre_fence, "the original assignee cannot resume before the replacement is fenced")
	confirm_pending_ownership_stop_for_test(t, fx, source, "inst_fix")
	resumed, rematched := lease_of(fx, "inst_author")
	testing.expect(t, rematched && resumed.task_id == source.task_id, "the exact stop receipt immediately rematches the restored ticket")
}

@(test)
test_attention_assignment_take_back_restores_exact_fix_block :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_exact_block")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_exact_block")
	seed_agent(fx, "agt_fix")
	seed_instance(fx, chain, "inst_author", "agt_w", "br_1", "running")
	seed_instance(fx, chain, "inst_fix", "agt_fix", "br_1", "running")
	source := publish_task(t, fx, chain, "source_block", brief=`{"goal":"Repair a merge","acceptance":["Resolve conflicts"],"assignee":"agt_w"}`)
	claim, held, e := lease_claim(&fx.svc, inst_auth("inst_author"), {task_id=source.task_id})
	if !testing.expect(t, held, e.message) do return
	blocked, parked, pe := lease_block(&fx.svc, inst_auth("inst_author"), {lease_id=claim.lease.lease_id, waiting_on_json=`{"kind":"human","reason":"merge_conflict","ref":"The previous block must survive byte for byte"}`})
	if !testing.expect(t, parked, pe.message) do return
	ref := Attention_Assignment_Source{chain_id=chain.chain_id, task_id=source.task_id, fix=true, marker="merge_conflict"}
	a, err := assign_for_test(fx, &ref, {request_id="fix", agent_id="agt_fix"})
	if !testing.expect(t, err.code == .None, err.message) do return
	testing.expect_value(t, get_task(fx, string(source.task_id)).blocked_on_json, "")
	back, back_err := attention_take_back(&fx.svc, user_auth(), a.card_id, a.request_id)
	testing.expect(t, back_err.code == .None && back.status == "taken_back", back_err.message)
	restored := get_task(fx, string(source.task_id))
	testing.expect_value(t, restored.blocked_on_json, blocked.blocked_on_json)
	testing.expect_value(t, brief_assignee(restored.brief_json), "agt_w")
	_, replacement := lease_of(fx, "inst_fix")
	testing.expect(t, !replacement, "a delayed stop response cannot wake a taken-back replacement")
	confirm_pending_ownership_stop_for_test(t, fx, source, "inst_author")
	_, replacement = lease_of(fx, "inst_fix")
	testing.expect(t, !replacement, "old stop confirmation did not resurrect the reservation")
}

@(test)
test_attention_assignment_restore_cannot_review_an_unsubmitted_replacement :: proc(t: ^testing.T) {
	events := []domain.Task_Event{
		{kind=EV_PUBLISHED},
		{kind=EV_LEASE_GRANTED, payload_json=`{"instance_id":"old"}`},
		{kind=EV_SUBMITTED},
		{kind=EV_BLOCKED, payload_json=`{"kind":"review","waiting_on":{"kind":"human","reason":"repair review"}}`},
		{kind=EV_ATTENTION_FIX_TAKEN},
		{kind=EV_LEASE_GRANTED, payload_json=`{"instance_id":"replacement"}`},
		{kind=EV_LEASE_EXPIRED, payload_json=`{"reason":"replaced"}`},
		{kind=EV_ATTENTION_FIX_RESTORED, payload_json=`{"previous_attempt":1,"in_review":true,"waiting_on":{"kind":"human","reason":"repair review"}}`},
	}
	view := fold_task(events, {requires_user_approval=true, deps_done=true})
	testing.expect_value(t, view.attempt_no, 2)
	testing.expect(t, !view.in_review && !view.done && view.blocked_on_json != "", "the original block returns, but an aborted replacement has no reviewable submission")
}

@(test)
test_attention_assignment_cancel_terminal_scope_and_chain_close :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_terminal")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_terminal")
	seed_agent(fx, "agt_check")
	seed_instance(fx, chain, "inst_author", "agt_w", "br_1", "running")
	seed_instance(fx, chain, "inst_check", "agt_check", "br_1", "running")
	source := publish_task(t, fx, chain, "ordinary_completed")
	claim, held, ce := lease_claim(&fx.svc, inst_auth("inst_author"), {task_id=source.task_id})
	if !testing.expect(t, held, ce.message) do return
	_, submitted, submit_err := lease_submit(&fx.svc, inst_auth("inst_author"), {lease_id=claim.lease.lease_id, summary="Ordinary work complete"})
	if !testing.expect(t, submitted, submit_err.message) do return
	ref := Attention_Assignment_Source{chain_id=chain.chain_id, marker="question", brief="Recommend an answer."}
	// Coordinator-only task control is not a proxy for a non-task card.
	a, e := assign_for_test(fx, &ref, {request_id="outside", agent_id="agt_c"})
	if !testing.expect(t, e.code == .None, e.message) do return
	task := get_task(fx, string(a.work_task_id))
	e = cancel_task(&fx.svc, task, {kind=ACTOR_USER, id="u1"}, "No recommendation needed.")
	if !testing.expect(t, e.code == .None, e.message) do return
	rows, _ := iface.attention_assignment_list(&fx.repo, "u1", .Request, a.request_id, false)
	if !testing.expect(t, len(rows) == 1 && rows[0].status == "cancelled", "cancel returns the original card to the deck") do return
	b, be := assign_for_test(fx, &ref, {request_id="take-back", agent_id="agt_check"})
	if !testing.expect(t, be.code == .None, be.message) do return
	_, b_err := attention_take_back(&fx.svc, user_auth(), b.card_id, b.request_id)
	if !testing.expect(t, b_err.code == .None, b_err.message) do return
	latest, _, _ := iface.taskchain_get_chain(&fx.repo, chain.chain_id)
	_, complete, c_err := work_chain_complete(&fx.svc, "u1", {kind=ACTOR_USER, id="u1"}, chain.chain_id, latest.work_revision, "Ordinary work is accepted.")
	if !testing.expect(t, complete, c_err.message) do return

	next := seed_live_chain(t, fx, "chain_closing")
	// seed_live_chain reuses its coordinator ID in this fixture. A fresh
	// recommendation worker is independent of the previous chain's fence.
	seed_instance(fx, next, "inst_close", "agt_check", "br_1", "running")
	ref.chain_id = next.chain_id
	c, c_e := assign_for_test(fx, &ref, {request_id="closing", agent_id="agt_check"})
	if !testing.expect(t, c_e.code == .None, c_e.message) do return
	next.status = .Cancelled
	_, saved, se := iface.taskchain_save_chain(&fx.repo, next)
	if !testing.expect(t, saved, se.message) do return
	e = chain_closed(&fx.svc, next, {kind=ACTOR_USER, id="u1"}, true)
	if !testing.expect(t, e.code == .None, e.message) do return
	rows, _ = iface.attention_assignment_list(&fx.repo, "u1", .Request, c.request_id, false)
	testing.expect(t, len(rows) == 1 && rows[0].status == "cancelled", "chain close cancels work and returns the card")
}

@(test)
test_attention_assignment_returns_fix_on_crash_or_wake_failure :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_crash")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_crash")
	for mode, i in ([]string{"crash", "wake", "cancel"}) {
		agent_id := fmt.tprintf("agt_mode_%d", i)
		instance_id := fmt.tprintf("inst_mode_%d", i)
		seed_agent(fx, agent_id)
		seed_instance(fx, chain, instance_id, agent_id, "br_1", "running")
		task := publish_task(t, fx, chain, fmt.tprintf("task_mode_%d", i), bridge_pin="br_1")
		u, opened, oe := begin_uow(&fx.svc)
		if !testing.expect(t, opened, oe.message) do return
		blocked, _, written, we := record_event(&fx.svc, &u, task, hub_actor(), EV_BLOCKED, `{"waiting_on":{"kind":"human","reason":"merge_conflict","details":"Restore exactly"}}`)
		_, commit_err := end_uow(&fx.svc, &u, written)
		if !testing.expect(t, written && commit_err.code == .None, we.message) do return
		ref := Attention_Assignment_Source{chain_id=chain.chain_id, task_id=task.task_id, fix=true, marker=mode}
		a, ae := assign_for_test(fx, &ref, {request_id=mode, agent_id=agent_id})
		if !testing.expect(t, ae.code == .None, ae.message) do return
		lease, held := lease_of(fx, instance_id)
		if !testing.expect(t, held, "the assigned lease exists") do return
		switch mode {
		case "crash":
			confirm_holder(fx, instance_id)
			inst, _, _ := iface.agent_get_instance(&fx.agents, instance_id)
			inst.runtime_status = "failed"
			_, _, _ = iface.agent_save_instance(&fx.agents, inst)
			on_instance_terminal(&fx.svc, instance_id, &inst, lease.lease_id)
		case "wake":
			on_dispatch_failed(&fx.svc, lease.lease_id, "Fixture transport refused the wake")
		case:
			ce := cancel_task(&fx.svc, get_task(fx, string(task.task_id)), {kind=ACTOR_USER, id="u1"}, "Cancel the fix")
			if !testing.expect(t, ce.code == .None, ce.message) do return
		}
		rows, _ := iface.attention_assignment_list(&fx.repo, "u1", .Request, a.request_id, false)
		expected := "cancelled" if mode == "cancel" else "stopped"
		testing.expect(t, len(rows) == 1 && rows[0].status == expected, mode)
		restored := get_task(fx, string(task.task_id))
		if mode != "cancel" {
			testing.expect_value(t, restored.blocked_on_json, blocked.blocked_on_json)
			testing.expect_value(t, brief_assignee(restored.brief_json), "agt_w")
		} else {
			testing.expect_value(t, restored.state, domain.Task_State.Cancelled)
		}
	}
}

@(test)
test_attention_assignment_takeback_before_activation_restores_review :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_restore_review")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_restore_review")
	seed_agent(fx, "agt_fix")
	seed_instance(fx, chain, "inst_author", "agt_w", "br_1", "running")
	seed_instance(fx, chain, "inst_fix", "agt_fix", "br_1", "running")
	task := publish_task(t, fx, chain, "task_restore_review", brief=`{"goal":"Check","acceptance":["Review"],"assignee":"agt_w","reviewers":["agt_r"],"requires_user_approval":true}`)
	task.requires_user_approval = true
	_, _, _ = iface.taskchain_save_task(&fx.repo, task)
	old, held, he := lease_claim(&fx.svc, inst_auth("inst_author"), {task_id=task.task_id})
	if !testing.expect(t, held, he.message) do return
	_, submitted, se := lease_submit(&fx.svc, inst_auth("inst_author"), {lease_id=old.lease.lease_id, summary="Review me"})
	if !testing.expect(t, submitted, se.message) do return
	u, opened, oe := begin_uow(&fx.svc)
	if !testing.expect(t, opened, oe.message) do return
	blocked, _, written, we := record_event(&fx.svc, &u, get_task(fx, string(task.task_id)), hub_actor(), EV_BLOCKED, `{"kind":"review","dispatch_failed":true,"waiting_on":{"kind":"human","reason":"fix failed review placement"}}`)
	_, _ = end_uow(&fx.svc, &u, written)
	if !testing.expect(t, written, we.message) do return
	ref := Attention_Assignment_Source{chain_id=chain.chain_id, task_id=task.task_id, marker="review"}
	_, refused := assign_for_test(fx, &ref, {request_id="answer_decider", agent_id="agt_c"})
	testing.expect(t, refused.code == .Forbidden && strings.contains(refused.details_json, "deciding_identity"), "a non-review Answer cannot go to its coordinator")
	ref.fix = true
	a, ae := assign_for_test(fx, &ref, {request_id="fix", agent_id="agt_fix"})
	if !testing.expect(t, ae.code == .None, ae.message) do return
	_, be := attention_take_back(&fx.svc, user_auth(), a.card_id, a.request_id)
	if !testing.expect(t, be.code == .None, be.message) do return
	restored := get_task(fx, string(task.task_id))
	testing.expect(t, restored.state == .In_Review && restored.attempt_no == old.lease.attempt_no && restored.requires_user_approval && strings.contains(restored.brief_json,`"agt_r"`), "review returns on the original submission with its reviewer and user gate")
	testing.expect_value(t, restored.blocked_on_json, blocked.blocked_on_json)
}

@(test)
test_attention_assignment_takes_open_recovery_not_original :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_open_recovery")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_open_recovery")
	seed_agent(fx, "agt_fix")
	seed_instance(fx, chain, "inst_fix", "agt_fix", "br_1", "running")
	source := publish_task(t, fx, chain, "task_recovery_source")
	recovery := publish_task(t, fx, chain, "task_recovery_work", brief=`{"goal":"Recover","assignee":"agt_c","requires_user_approval":true}`)
	u, opened, err := begin_uow(&fx.svc)
	if !testing.expect(t, opened, err.message) do return
	_, added, de := recovery_dependency_add_in_uow(&fx.svc, &u, source, recovery)
	if !added { _, _ = end_uow(&fx.svc, &u, false); testing.expect(t, added, de.message); return }
	_, _, escalated, ee := record_event(&fx.svc, &u, source, hub_actor(), EV_RECOVERY_ESCALATED, `{"cause":"unplaceable","reason":"coordinator unavailable","recovery_task_id":"task_recovery_work"}`)
	_, _ = end_uow(&fx.svc, &u, escalated)
	if !testing.expect(t, escalated, ee.message) do return
	before := get_task(fx, string(source.task_id))
	ref := Attention_Assignment_Source{chain_id=chain.chain_id, task_id=source.task_id, fix=true, marker="escalated"}
	got, ge := assign_for_test(fx, &ref, {request_id="take_recovery", agent_id="agt_fix"})
	if !testing.expect(t, ge.code == .None, ge.message) do return
	testing.expect(t, got.work_task_id == recovery.task_id && got.source_task_id == source.task_id, "take over the recovery task, not its blocked parent")
	fresh := get_task(fx, string(source.task_id))
	testing.expect_value(t, fresh.blocked_on_json, before.blocked_on_json)
	testing.expect_value(t, brief_assignee(fresh.brief_json), "agt_w")
}

assignment_fleet_rows :: proc(fx: ^Fixture, chain: domain.Task_Chain, agent_id: string) -> (rows: int, capacity: int) {
	fleets, _ := iface.taskchain_list_fleets_by_chain(&fx.repo, chain.chain_id, "u1")
	for fleet in fleets do if fleet.agent_id == agent_id { rows += 1; capacity = fleet.capacity }
	return
}

assignment_status :: proc(fx: ^Fixture, request_id: string) -> string {
	rows, _ := iface.attention_assignment_list(&fx.repo, "u1", .Request, request_id, false)
	return rows[0].status if len(rows) == 1 else ""
}

// Block and answer on the same instance: the native matcher must resume it.
assignment_block_answer_resumes :: proc(t: ^testing.T, fx: ^Fixture, task_id: domain.Task_ID, instance_id: string) -> bool {
	_, parked, pe := lease_block(&fx.svc, inst_auth(instance_id), {waiting_on_json=`{"kind":"human","reason":"Which one?"}`})
	if !testing.expect(t, parked, pe.message) do return false
	waiting, kept := lease_of(fx, instance_id)
	if !testing.expect(t, kept && waiting.phase == domain.LEASE_PHASE_WAITING, "the block keeps the claim") do return false
	_, answered, ae := task_answer(&fx.svc, get_task(fx, string(task_id)), Actor{kind=ACTOR_USER, id="u1"}, "The first one")
	if !testing.expect(t, answered, ae.message) do return false
	resumed, held := lease_of(fx, instance_id)
	if !testing.expect(t, held && resumed.phase == domain.LEASE_PHASE_ACTIVE && resumed.task_id == task_id, "the answer resumes the assigned instance") do return false
	confirm_holder(fx, instance_id)
	return true
}

@(test)
test_attention_assignment_new_agent_gets_fleet_row_for_rework_and_resume :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_fleet_row")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_fleet_row")
	seed_agent(fx, "agt_fix")
	seed_agent(fx, "agt_check")
	seed_agent(fx, "agt_keep")
	source := publish_task(t, fx, chain, "task_fleet_row", brief=`{"goal":"Repair","acceptance":["a"],"assignee":"agt_w","requires_user_approval":true}`, bridge_pin="br_1")
	source.requires_user_approval = true
	_, _, _ = iface.taskchain_save_task(&fx.repo, source)
	rows, _ := assignment_fleet_rows(fx, chain, "agt_fix")
	testing.expect_value(t, rows, 0)
	placement := contracts.Attention_New_Instance{bridge_id="br_1", provider="claude", model="claude-opus-5-5"}
	ref := Attention_Assignment_Source{chain_id=chain.chain_id, task_id=source.task_id, fix=true, marker="placement"}
	a, ae := assign_for_test(fx, &ref, {request_id="fix", agent_id="agt_fix", new_instance=&placement})
	if !testing.expect(t, ae.code == .None, ae.message) do return
	rows, _ = assignment_fleet_rows(fx, chain, "agt_fix")
	testing.expect_value(t, rows, 1)
	confirm_holder(fx, a.instance_id)
	if !assignment_block_answer_resumes(t, fx, source.task_id, a.instance_id) do return
	testing.expect_value(t, assignment_status(fx, "fix"), "assigned")
	_, submitted, se := lease_submit(&fx.svc, inst_auth(a.instance_id), {summary="Repaired"})
	if !testing.expect(t, submitted, se.message) do return
	before := get_task(fx, string(source.task_id))
	testing.expect_value(t, before.state, domain.Task_State.In_Review)
	_, posted, re := user_review(&fx.svc, user_auth(), source.task_id, {verdict="request_changes", summary="Not yet"})
	if !testing.expect(t, posted, re.message) do return
	rework, held := lease_of(fx, a.instance_id)
	if !testing.expect(t, held && rework.phase == domain.LEASE_PHASE_ACTIVE && rework.task_id == source.task_id, "requested changes are granted to the new instance") do return
	testing.expect_value(t, rework.attempt_no, before.attempt_no+1)

	ref = {chain_id=chain.chain_id, marker="question", brief="Recommend an answer."}
	b, be := assign_for_test(fx, &ref, {request_id="recommend", agent_id="agt_check", new_instance=&placement})
	if !testing.expect(t, be.code == .None, be.message) do return
	confirm_holder(fx, b.instance_id)
	if !assignment_block_answer_resumes(t, fx, b.work_task_id, b.instance_id) do return
	_, be = attention_take_back(&fx.svc, user_auth(), b.card_id, b.request_id)
	if !testing.expect(t, be.code == .None, be.message) do return

	// A configured row is untouched, and the coordinator's agent gets none.
	seed_fleet(fx, chain, "agt_keep", capacity=3)
	c, ce := assign_for_test(fx, &ref, {request_id="kept", agent_id="agt_keep", new_instance=&placement})
	if !testing.expect(t, ce.code == .None, ce.message) do return
	capacity: int
	rows, capacity = assignment_fleet_rows(fx, chain, "agt_keep")
	testing.expect(t, rows == 1 && capacity == 3, "the existing row keeps its capacity")
	_, ce = attention_take_back(&fx.svc, user_auth(), c.card_id, c.request_id)
	if !testing.expect(t, ce.code == .None, ce.message) do return
	_, de := assign_for_test(fx, &ref, {request_id="coordinator", agent_id="agt_c", new_instance=&placement})
	if !testing.expect(t, de.code == .None, de.message) do return
	rows, _ = assignment_fleet_rows(fx, chain, "agt_c")
	testing.expect_value(t, rows, 0)
}

@(test)
test_attention_assignment_fleet_failure_rolls_back :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_fleet_rollback")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_fleet_rollback")
	seed_agent(fx, "agt_check")
	placement := contracts.Attention_New_Instance{bridge_id="br_1", provider="claude", model="claude-opus-5-5"}
	input := contracts.Attention_Assign_Input{request_id="once", agent_id="agt_check", new_instance=&placement}
	ref := Attention_Assignment_Source{chain_id=chain.chain_id, marker="question", brief="Recommend an answer."}
	ensure := fx.repo.ensure_fleet
	fx.repo.ensure_fleet = proc(_: rawptr, _: domain.Task_Chain_Fleet) -> domain.Domain_Error {
		return domain.domain_error(.Internal_Error, "injected fleet failure")
	}
	_, failed := assign_for_test(fx, &ref, input)
	fx.repo.ensure_fleet = ensure
	testing.expect_value(t, failed.message, "injected fleet failure")
	instances, _ := iface.agent_list_instances_by_chain(&fx.agents, "u1", string(chain.chain_id))
	testing.expect_value(t, len(instances), 1)

	insert := fx.repo.assignments.insert
	fx.repo.assignments.insert = proc(_: rawptr, _: domain.Attention_Assignment) -> domain.Domain_Error {
		return domain.domain_error(.Conflict, "injected failure after the fleet row")
	}
	_, failed = assign_for_test(fx, &ref, input)
	fx.repo.assignments.insert = insert
	testing.expect_value(t, failed.message, "injected failure after the fleet row")
	rows, _ := assignment_fleet_rows(fx, chain, "agt_check")
	testing.expect_value(t, rows, 0)
	testing.expect_value(t, len(log.cmds), 0)
}

@(test)
test_attention_assignment_handoff_returns_card :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_handoff")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_handoff")
	for mode, i in ([]string{"recommend", "fix", "held", "waiting"}) {
		agent_id := fmt.tprintf("agt_h_%d", i)
		instance_id := fmt.tprintf("inst_h_%d", i)
		seed_agent(fx, agent_id)
		seed_instance(fx, chain, instance_id, agent_id, "br_1", "running")
		ref := Attention_Assignment_Source{chain_id=chain.chain_id, marker=mode, brief="Recommend an answer."}
		if mode != "recommend" {
			source := publish_task(t, fx, chain, fmt.tprintf("task_h_%d", i), bridge_pin="br_1")
			ref.task_id, ref.fix = source.task_id, true
		}
		a, ae := assign_for_test(fx, &ref, {request_id=mode, agent_id=agent_id})
		if !testing.expect(t, ae.code == .None, ae.message) do return
		confirm_holder(fx, instance_id)
		switch mode {
		case "held":
			u, opened, oe := begin_uow(&fx.svc)
			if !testing.expect(t, opened, oe.message) do return
			_, _, written, we := record_event(&fx.svc, &u, get_task(fx, string(a.work_task_id)), Actor{kind=ACTOR_USER, id="u1"}, EV_HELD, `{"reason":"pause"}`)
			_, _ = end_uow(&fx.svc, &u, written)
			if !testing.expect(t, written, we.message) do return
		case "waiting":
			_, parked, pe := lease_block(&fx.svc, inst_auth(instance_id), {waiting_on_json=`{"kind":"human","reason":"Which one?"}`})
			if !testing.expect(t, parked, pe.message) do return
		}
		instances, _ := iface.agent_list_instances_by_chain(&fx.agents, "u1", string(chain.chain_id))
		count := len(instances)
		left, handed, he := lease_handoff(&fx.svc, inst_auth(instance_id), {summary="Out of context"})
		if !testing.expect(t, handed, he.message) do return
		testing.expect_value(t, left.task_id, a.work_task_id)
		testing.expect_value(t, assignment_status(fx, mode), "stopped")
		_, held := lease_of(fx, instance_id)
		testing.expect(t, !held, mode)
		after := get_task(fx, string(a.work_task_id))
		if mode == "recommend" {
			testing.expect_value(t, after.state, domain.Task_State.Cancelled)
		} else {
			testing.expect_value(t, brief_assignee(after.brief_json), "agt_w")
			testing.expect(t, ownership_cleanup_pending(&fx.svc, after), "the handed-off process stays fenced until it stops")
			testing.expect_value(t, task_is_held(after), mode == "held")
		}
		instances, _ = iface.agent_list_instances_by_chain(&fx.agents, "u1", string(chain.chain_id))
		testing.expect_value(t, len(instances), count)
	}
}

@(test)
test_attention_assignment_switch_returns_card_and_keeps_other_claim :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_switch")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_switch")
	for mode, i in ([]string{"crash", "stale", "user"}) {
		agent_id := fmt.tprintf("agt_s_%d", i)
		instance_id := fmt.tprintf("inst_s_%d", i)
		seed_agent(fx, agent_id)
		seed_instance(fx, chain, instance_id, agent_id, "br_1", "running")
		source := publish_task(t, fx, chain, fmt.tprintf("task_s_a%d", i), bridge_pin="br_1")
		ref := Attention_Assignment_Source{chain_id=chain.chain_id, task_id=source.task_id, fix=true, marker=mode}
		_, ae := assign_for_test(fx, &ref, {request_id=mode, agent_id=agent_id})
		if !testing.expect(t, ae.code == .None, ae.message) do return
		confirm_holder(fx, instance_id)
		first, _ := lease_of(fx, instance_id)
		other := publish_task(t, fx, chain, fmt.tprintf("task_s_b%d", i), brief=fmt.tprintf(`{{"goal":"Other","assignee":"%s"}}`, agent_id), bridge_pin="br_1")
		// A refused switch rolls back the returned card with it.
		_, refused, _ := lease_switch(&fx.svc, inst_auth(instance_id), {task_id="task_missing", summary="Other first"})
		testing.expect(t, !refused && assignment_status(fx, mode) == "assigned", "a refused switch changes nothing")
		result, switched, se := lease_switch(&fx.svc, inst_auth(instance_id), {task_id=string(other.task_id), summary="Other first"})
		if !testing.expect(t, switched, se.message) do return
		testing.expect_value(t, assignment_status(fx, mode), "stopped")
		testing.expect_value(t, result.left.task_id, source.task_id)
		testing.expect_value(t, brief_assignee(get_task(fx, string(source.task_id)).brief_json), "agt_w")
		evs, _ := iface.taskchain_list_events_by_task(&fx.repo, source.task_id, "u1")
		testing.expect_value(t, fold_task(evs, {deps_done=true}).last_release, Last_Release.Replaced)
		b, held := lease_of(fx, instance_id)
		if !testing.expect(t, held && b.task_id == other.task_id && b.phase == domain.LEASE_PHASE_ACTIVE, "the same process continues on B") do return
		testing.expect(t, !ownership_cleanup_pending(&fx.svc, get_task(fx, string(source.task_id))), "the switched process is not fenced")
		confirm_holder(fx, instance_id)
		if mode == "user" {
			on_instance_user_stopped(&fx.svc, instance_id)
			_, held = lease_of(fx, instance_id)
			testing.expect(t, !held, "the user stop releases B")
			continue
		}
		inst, _, _ := iface.agent_get_instance(&fx.agents, instance_id)
		inst.runtime_status = "failed"
		inst, _, _ = iface.agent_save_instance(&fx.agents, inst)
		on_instance_terminal(&fx.svc, instance_id, &inst, first.lease_id if mode == "stale" else b.lease_id)
		parked := get_task(fx, string(other.task_id))
		b, held = lease_of(fx, instance_id)
		if mode == "stale" {
			testing.expect(t, held && b.phase == domain.LEASE_PHASE_ACTIVE, "an observation of A cannot park B")
		} else {
			testing.expect(t, is_agent_not_running_block(parked.blocked_on_json), "B is parked as agent_not_running")
		}
	}
}

// Defence in depth: even if an assignment outlives its lease, a terminal hook
// returns that card and still handles the claim the instance actually holds.
@(test)
test_attention_assignment_terminal_keeps_unrelated_claim :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_unrelated")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_unrelated")
	for mode, i in ([]string{"crash", "user"}) {
		agent_id := fmt.tprintf("agt_u_%d", i)
		instance_id := fmt.tprintf("inst_u_%d", i)
		seed_agent(fx, agent_id)
		seed_instance(fx, chain, instance_id, agent_id, "br_1", "running")
		source := publish_task(t, fx, chain, fmt.tprintf("task_u_a%d", i), bridge_pin="br_1")
		ref := Attention_Assignment_Source{chain_id=chain.chain_id, task_id=source.task_id, fix=true, marker=mode}
		_, ae := assign_for_test(fx, &ref, {request_id=mode, agent_id=agent_id})
		if !testing.expect(t, ae.code == .None, ae.message) do return
		confirm_holder(fx, instance_id)
		other := publish_task(t, fx, chain, fmt.tprintf("task_u_b%d", i), brief=fmt.tprintf(`{{"goal":"Other","assignee":"%s"}}`, agent_id), bridge_pin="br_1")
		_, switched, se := lease_switch(&fx.svc, inst_auth(instance_id), {task_id=string(other.task_id), summary="Other first"})
		if !testing.expect(t, switched, se.message) do return
		confirm_holder(fx, instance_id)
		rows, _ := iface.attention_assignment_list(&fx.repo, "u1", .Request, mode, false)
		stale := rows[0]
		stale.status, stale.request_id = "assigned", fmt.tprintf("%s_stale", mode)
		e := fx.repo.assignments.insert(fx.repo.ctx, stale)
		if !testing.expect(t, e.code == .None, e.message) do return
		b, _ := lease_of(fx, instance_id)
		if mode == "user" {
			on_instance_user_stopped(&fx.svc, instance_id)
			_, held := lease_of(fx, instance_id)
			testing.expect(t, !held, "the user stop also releases B")
		} else {
			inst, _, _ := iface.agent_get_instance(&fx.agents, instance_id)
			inst.runtime_status = "failed"
			inst, _, _ = iface.agent_save_instance(&fx.agents, inst)
			on_instance_terminal(&fx.svc, instance_id, &inst, b.lease_id)
			testing.expect(t, is_agent_not_running_block(get_task(fx, string(other.task_id)).blocked_on_json), "B is parked as agent_not_running")
		}
		testing.expect_value(t, assignment_status(fx, stale.request_id), "stopped")
	}
}

// A blocked assigned agent is still the one working on the card: proof that
// its process exited returns the card, through the same probe queue.
@(test)
test_attention_assignment_blocked_agent_exit_returns_card :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "assign_blocked_exit")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_blocked_exit")
	seed_agent(fx, "agt_check")
	seed_instance(fx, chain, "inst_check", "agt_check", "br_1", "running")
	ref := Attention_Assignment_Source{chain_id=chain.chain_id, marker="question", brief="Recommend an answer."}
	a, ae := assign_for_test(fx, &ref, {request_id="blocked", agent_id="agt_check"})
	if !testing.expect(t, ae.code == .None, ae.message) do return
	confirm_holder(fx, "inst_check")
	_, parked, pe := lease_block(&fx.svc, inst_auth("inst_check"), {waiting_on_json=`{"kind":"human","reason":"Which one?"}`})
	if !testing.expect(t, parked, pe.message) do return
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_check")
	if inst.run_count == 0 do inst.run_count = 1
	inst, _, _ = iface.agent_save_instance(&fx.agents, inst)
	Probe :: struct { state, epoch: string, run_count: int }
	probe := Probe{epoch=inst.launch_epoch, run_count=inst.run_count}
	service := agent.Agent_Service{ids=&fx.ids, agents=&fx.agents, clock=&fx.clock, bridge_command_sink={
		ctx=&probe,
		send_runtime_command_wait=proc(ctx: rawptr, command: project.Runtime_Command, _: int) -> (string, bool, domain.Domain_Error) {
			p := (^Probe)(ctx)
			return fmt.aprintf(`{{"command_id":"%s","ok":true,"payload":{{"result":{{"agent_instance_id":"inst_check","state":"%s","pid":42,"exit_code":0,"run_count":%d,"launch_epoch":"%s"}}}}}}`, command.command_id, p.state, p.run_count, p.epoch), true, {}
		},
	}}
	fx.svc.agent_service = &service
	for state in ([]string{"alive", "unknown", "exited"}) {
		probe.state = state
		queue_instance_terminal_probe(&fx.svc, "inst_check")
		drain_instance_terminal_probes(&fx.svc)
		testing.expect_value(t, assignment_status(fx, "blocked"), "stopped" if state == "exited" else "assigned")
	}
	testing.expect_value(t, get_task(fx, string(a.work_task_id)).state, domain.Task_State.Cancelled)
	_, held := lease_of(fx, "inst_check")
	testing.expect(t, !held, "the returned claim is released")
}
