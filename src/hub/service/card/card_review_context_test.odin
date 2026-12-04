package card

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskv2 "odin_test:hub/service/taskv2"

// A card verdict carries the same review context as the task review UI: the
// card's attempt, that attempt's submitted head and the current requirements
// revision. Before, a card sent none of them, so once a task's requirements had
// been amended (revision > 1) every Approve / Request changes from the
// Needs-action card failed with "review context is stale; reload the submitted
// attempt and requirements" (taskv2.requirements_review_guard), while the task UI
// worked. With revision 1 the zeros passed, and a card for an older attempt could
// approve a newer one.

// ctx_review_task saves an in-review task on `attempt` whose requirements were
// amended to `revision` before that attempt was submitted with `head`.
@(private = "file")
ctx_review_task :: proc(t: ^testing.T, h: ^Projector_Harness, id: string, attempt: int, revision: int, head: string) -> domain.Task_ID {
	task := domain.Task{task_id = domain.Task_ID(id), chain_id = PH_CHAIN, owner_user_id = PH_OWNER, title = "vault:v2:task-title", priority = .P1, publish_state = .Published, kind = .Task, state = .In_Review, attempt_no = attempt, requires_user_approval = true, brief_json = `{"goal":"g"}`, created_at = "2026-10-01T00:00:00Z", updated_at = "2026-10-01T01:00:00Z"}
	_, ok, err := iface.taskchain_save_task(&h.tasks, task)
	testing.expectf(t, ok, "save review task: %s", err.message)
	user := taskv2.Actor{kind = taskv2.ACTOR_USER, id = string(PH_OWNER)}
	a := strings.concatenate({`{"from_status":"in_review","state":"in_review","published":true,"attempt_no":`, itoa(attempt), `}`}, context.temp_allocator)
	_, ev_ok, ev_err := taskv2.append_event(&h.tasks, &h.clock, task, user, taskv2.EV_MIGRATED, a)
	testing.expectf(t, ev_ok, "seed review event: %s", ev_err.message)
	for r in 2 ..= revision {
		_, rq_ok, rq_err := taskv2.append_event(&h.tasks, &h.clock, task, user, taskv2.EV_REQUIREMENTS_CHANGED, strings.concatenate({`{"revision":`, itoa(r), `}`}, context.temp_allocator))
		testing.expectf(t, rq_ok, "seed requirements change: %s", rq_err.message)
	}
	submitted := strings.concatenate({`{"attempt_no":`, itoa(attempt), `,"requirements_revision":`, itoa(revision), `,"head":"`, head, `"}`}, context.temp_allocator)
	_, sb_ok, sb_err := taskv2.append_event(&h.tasks, &h.clock, task, taskv2.Actor{kind = taskv2.ACTOR_AGENT, id = "inst_worker"}, taskv2.EV_SUBMITTED, submitted)
	testing.expectf(t, sb_ok, "seed submission: %s", sb_err.message)
	ph_save_task(t, h, task) // through the service, so the review card is projected
	return task.task_id
}

@(private = "file")
itoa :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_int(&b, n)
	return strings.to_string(b)
}

@(test)
test_card_approve_after_requirements_amended :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_ctx_amended_approve")
	defer ph_close(&h)
	tid := ctx_review_task(t, &h, "task_amended", 1, 3, "abc123")
	card, ok, err := ph_review_card(&h, tid, "")
	if !testing.expectf(t, ok, "create: %v %s", err.code, err.message) do return
	_, acc_ok, acc_err := accept_card(&h.svc, ph_auth(), card.card_id)
	if !testing.expectf(t, acc_ok, "approve from the card after requirements rev 3: %v %s", acc_err.code, acc_err.message) do return
	task, _, _ := iface.taskchain_get_task(&h.tasks, tid)
	testing.expect_value(t, task.state, domain.Task_State.Done)
}

@(test)
test_card_request_changes_after_requirements_amended :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_ctx_amended_reject")
	defer ph_close(&h)
	tid := ctx_review_task(t, &h, "task_amended_rc", 1, 2, "def456")
	cid := attention_task_card_id(tid)
	if _, projected := ph_card(t, &h, cid); !testing.expect(t, projected, "the review card is projected") do return
	_, rej_ok, rej_err := reject_card(&h.svc, ph_auth(), cid, Card_Decision{summary = "rename x"})
	if !testing.expectf(t, rej_ok, "request changes from the card after requirements rev 2: %v %s", rej_err.code, rej_err.message) do return
	task, _, _ := iface.taskchain_get_task(&h.tasks, tid)
	testing.expect_value(t, task.state, domain.Task_State.Ready)
}

@(test)
test_card_for_superseded_attempt_never_approves_the_new_one :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_ctx_superseded")
	defer ph_close(&h)
	// Attempt 2 is in review (requirements never amended); the card was raised for attempt 1.
	tid := ctx_review_task(t, &h, "task_superseded", 2, 1, "new999")
	card, ok, err := ph_review_card(&h, tid, "")
	if !testing.expectf(t, ok, "create: %v %s", err.code, err.message) do return
	_, acc_ok, _ := accept_card(&h.svc, ph_auth(), card.card_id)
	testing.expect(t, !acc_ok, "a card for attempt 1 is refused while attempt 2 is in review")
	task, _, _ := iface.taskchain_get_task(&h.tasks, tid)
	testing.expect_value(t, task.state, domain.Task_State.In_Review)
	reviews, _ := iface.taskchain_list_reviews_by_task(&h.tasks, tid, PH_OWNER)
	testing.expect_value(t, len(reviews), 0)
}

@(test)
test_card_review_is_retired_on_withdrawal_and_reissued_for_resubmission :: proc(t: ^testing.T) {
	check_card_review_after_withdrawal(t, approve = true)
}

@(test)
test_card_request_changes_after_withdrawal_must_name_the_displayed_attempt :: proc(t: ^testing.T) {
	check_card_review_after_withdrawal(t, approve = false)
}

@(private = "file")
check_card_review_after_withdrawal :: proc(t: ^testing.T, approve: bool) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "att_withdraw_review", in_memory = true)
	defer ph_close(&h)
	h.engine.attention = &h.svc.attention_notifier
	h.engine.uow_factory = &h.factory
	h.svc.uow_factory = &h.factory
	bridge_impl: sqlite.Bridge_Repo_SQLite
	bridges := sqlite.new_bridge_repository(&bridge_impl, &h.conn)
	h.engine.bridges = &bridges
	now := "2026-10-01T00:00:00Z"
	_, bridge_saved, be := iface.bridge_save_bridge(&bridges, {
		bridge_id = "brg_withdraw", owner_user_id = PH_OWNER, machine_hostname = "withdraw-fixture",
		status = .Online, created_at = now, updated_at = now,
	})
	if !testing.expect(t, bridge_saved, be.message) do return
	_, agent_saved, ae := iface.agent_save(&h.agents, {
		agent_id = "agt_withdraw", owner_user_id = PH_OWNER, name = "Author", slug = "author",
		template_id = domain.TEMPLATE_EMPTY_ID, state = .Active, created_at = now, updated_at = now,
	})
	if !testing.expect(t, agent_saved, ae.message) do return
	_, instance_saved, ie := iface.agent_save_instance(&h.agents, {
		agent_instance_id = "inst_worker", agent_id = "agt_withdraw", owner_user_id = PH_OWNER,
		chain_id = string(PH_CHAIN), bridge_id = "brg_withdraw", provider = "codex", model = "gpt-6.2-sol",
		runtime_status = "running", activity_status = "idle", created_at = now, updated_at = now,
	})
	if !testing.expect(t, instance_saved, ie.message) do return
	chain, found, _ := iface.taskchain_get_chain(&h.tasks, PH_CHAIN)
	if !testing.expect(t, found) do return
	chain.coordinator_agent_instance_id = "inst_worker"
	_, chain_saved, ce := iface.taskchain_save_chain(&h.tasks, chain)
	if !testing.expect(t, chain_saved, ce.message) do return
	_, member_saved, me := iface.taskchain_save_member(&h.tasks, {
		chain_id = PH_CHAIN, owner_user_id = PH_OWNER, role = "coordinator",
		agent_instance_id = "inst_worker", agent_id = "agt_withdraw", created_at = now,
	})
	if !testing.expect(t, member_saved, me.message) do return
	tid := ctx_review_task(t, &h, "task_withdraw_card", 1, 1, "first-head")
	task, task_found, te := iface.taskchain_get_task(&h.tasks, tid)
	if !testing.expect(t, task_found, te.message) do return
	task.brief_json = `{"assignee":"agt_withdraw","goal":"Plan","acceptance":["Approved"],"reviewers":["user"]}`
	ph_save_task(t, &h, task)
	auth := contracts.Auth_Context{kind = .Instance_Token, user_id = string(PH_OWNER), agent_instance_id = "inst_worker"}
	card_id := attention_task_card_id(task.task_id)
	first, card_found := ph_card(t, &h, card_id)
	if !testing.expect(t, card_found && first.status == domain.CARD_STATUS_PENDING) do return
	shown := Card_Decision{has_expected_attempt = true, expected_attempt_no = 1}

	_, withdrew, we := taskv2.lease_withdraw(&h.engine, auth, {string(task.task_id), "Rollout scope changed"})
	if !testing.expect(t, withdrew, we.message) do return
	retired, _ := ph_card(t, &h, card_id)
	testing.expect_value(t, retired.status, domain.CARD_STATUS_RESOLVED)
	_, stale, _ := accept_card(&h.svc, ph_auth(), card_id, shown)
	testing.expect(t, !stale, "the withdrawn card cannot decide a verdict")
	_, resubmitted, re := taskv2.lease_submit(&h.engine, auth, {summary = "Replacement plan"})
	if !testing.expect(t, resubmitted, re.message) do return
	new_card, _ := ph_card(t, &h, card_id)
	testing.expect_value(t, new_card.status, domain.CARD_STATUS_PENDING)
	testing.expect(t, strings.contains(new_card.guard_json, `"expected_attempt":2`), new_card.guard_json)
	// Model the interleaving without threads: the decision started from the
	// old card read, then the replacement committed before guard evaluation.
	// All writes, task reads, and assertions still use the real SQLite row.
	Read_Snapshot :: struct {
		card: domain.Card,
		repo: ^iface.Card_Repository,
	}
	snapshot := Read_Snapshot{card = first, repo = &h.cards}
	stale_read := iface.Card_Repository{
		ctx = &snapshot,
		get = proc(ctx: rawptr, id: domain.Card_ID) -> (domain.Card, bool, domain.Domain_Error) {
			snap := (^Read_Snapshot)(ctx)
			if id == snap.card.card_id do return snap.card, true, {}
			return iface.card_get(snap.repo, id)
		},
		update_status = proc(ctx: rawptr, id: domain.Card_ID, status, updated_at: string) -> (bool, domain.Domain_Error) {
			return iface.card_update_status((^Read_Snapshot)(ctx).repo, id, status, updated_at)
		},
	}
	notifications_before := len(h.changed_kinds)
	h.svc.cards = &stale_read
	stale_decision := Card_Decision{summary = "Old feedback", has_expected_attempt = true, expected_attempt_no = 1}
	raced: bool
	race_err: domain.Domain_Error
	if approve {
		_, raced, race_err = accept_card(&h.svc, ph_auth(), card_id, stale_decision)
	} else {
		_, raced, race_err = reject_card(&h.svc, ph_auth(), card_id, stale_decision)
	}
	h.svc.cards = &h.cards
	testing.expect(t, !raced && race_err.code == .Conflict, race_err.message)
	after_race, _ := ph_card(t, &h, card_id)
	if !testing.expect_value(t, after_race.status, domain.CARD_STATUS_PENDING) do return
	testing.expect_value(t, after_race.source_marker, new_card.source_marker)
	testing.expect_value(t, len(h.changed_kinds), notifications_before)
	race_reviews, _ := iface.taskchain_list_reviews_by_task(&h.tasks, task.task_id, PH_OWNER)
	testing.expect_value(t, len(race_reviews), 0)

	for decision in ([?]Card_Decision{
		{summary = "Old feedback"},
		{summary = "Old feedback", has_expected_attempt = true, expected_attempt_no = 1},
	}) {
		if approve {
			_, accepted, ae := accept_card(&h.svc, ph_auth(), card_id, decision)
			if !testing.expect(t, !accepted && ae.code == .Conflict, "approve must name the displayed replacement attempt") do return
		} else {
			_, rejected, re := reject_card(&h.svc, ph_auth(), card_id, decision)
			if !testing.expect(t, !rejected && re.code == .Conflict, "request changes must name the displayed replacement attempt") do return
		}
	}
	unreviewed, _ := ph_card(t, &h, card_id)
	testing.expect_value(t, unreviewed.status, domain.CARD_STATUS_PENDING)
	reviews_before, _ := iface.taskchain_list_reviews_by_task(&h.tasks, task.task_id, PH_OWNER)
	testing.expect_value(t, len(reviews_before), 0)

	current := Card_Decision{has_expected_attempt = true, expected_attempt_no = 2, summary = "Revise the replacement"}
	if approve {
		_, accepted, ae := accept_card(&h.svc, ph_auth(), card_id, current)
		if !testing.expect(t, accepted, ae.message) do return
	} else {
		_, rejected, re := reject_card(&h.svc, ph_auth(), card_id, current)
		if !testing.expect(t, rejected, re.message) do return
	}
	final, _, _ := iface.taskchain_get_task(&h.tasks, task.task_id)
	if approve {
		testing.expect_value(t, final.state, domain.Task_State.Done)
	} else {
		// The fixture has no worker dispatcher. Verify the verdict ends review
		// without completing the work, regardless of rework placement.
		testing.expect(t, final.state == .Ready || final.state == .Backlog)
	}
	reviews, _ := iface.taskchain_list_reviews_by_task(&h.tasks, task.task_id, PH_OWNER)
	if testing.expect_value(t, len(reviews), 1) {
		testing.expect_value(t, reviews[0].attempt_no, 2)
		testing.expect_value(t, reviews[0].verdict, "approve" if approve else "request_changes")
	}
}

@(test)
test_attention_assignment_review_card_blocks_agent_not_owner :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "assign_card_task_review", in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	h.engine.uow_factory = &h.factory
	pm_seed_memory_fixtures(t, &h)
	tid := ctx_review_task(t, &h, "task_assigned_review", 1, 2, "abc")
	card, ok, err := ph_review_card(&h, tid, "")
	if !testing.expect(t, ok, err.message) || !assignment_guard_fixture(t, &h, card, tid) do return
	assignment_assert_card_denied(t, &h, card.card_id)
	alias, alias_ok, alias_err := create_card(&h.svc, assignment_reviewer_token(), {
		title="Same decision on a new card",
		operations_json=`[{"op":"task.review","task_id":"task_assigned_review","attempt_no":1}]`,
	})
	if !testing.expect(t, alias_ok, alias_err.message) do return
	assignment_assert_card_denied(t, &h, alias.card_id)
	_, accepted, ae := accept_card(&h.svc, ph_auth(), card.card_id)
	testing.expect(t, accepted, ae.message)
	task, _, _ := iface.taskchain_get_task(&h.tasks, tid)
	testing.expect_value(t, task.state, domain.Task_State.Done)
}

// An instance caller's failed reject runs in a rolled-back transaction, so it
// neither retires the stale card nor announces a change. The owner's does both.
@(test)
test_attention_assignment_rolled_back_reject_is_not_announced :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "assign_card_stale_reject", in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	pm_seed_memory_fixtures(t, &h)
	_ = ctx_review_task(t, &h, "task_stale_reject", 2, 1, "new999")
	card, ok, err := iface.card_create(&h.cards, {
		card_id="crd_stale_reject", owner_user_id=PH_OWNER, title="Review", status=domain.CARD_STATUS_PENDING,
		provider=domain.CARD_PROVIDER_TASK_VALIDATION, kind=domain.CARD_KIND_TASK,
		attention_since="2026-10-16T00:00:00Z", created_at="2026-10-16T00:00:00Z", updated_at="2026-10-16T00:00:00Z",
		operations_json=`[{"op":"task.review","task_id":"task_stale_reject","attempt_no":1}]`,
		guard_json=`{"task_id":"task_stale_reject","expected_attempt":1}`, details_json="{}", action_refs_json="{}",
	})
	if !testing.expect(t, ok, err.message) do return
	calls := 0
	h.svc.card_changed = {ctx=&calls, changed=proc(ctx: rawptr, owner, kind, card_id: string) { (^int)(ctx)^ += 1 }}
	_, rejected, re := reject_card(&h.svc, assignment_reviewer_token(), card.card_id, {summary="No"})
	testing.expect(t, !rejected && re.code == .Conflict, re.message)
	fresh, _ := ph_card(t, &h, card.card_id)
	testing.expect_value(t, fresh.status, domain.CARD_STATUS_PENDING)
	testing.expect_value(t, calls, 0)
	_, rejected, re = reject_card(&h.svc, ph_auth(), card.card_id, {summary="No"})
	testing.expect(t, !rejected && re.code == .Conflict, re.message)
	fresh, _ = ph_card(t, &h, card.card_id)
	testing.expect_value(t, fresh.status, domain.CARD_STATUS_RESOLVED)
	testing.expect_value(t, calls, 1)
}
