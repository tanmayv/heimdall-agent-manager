package card

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskv2 "odin_test:hub/service/taskv2"

@(test)
test_attention_assignment_moves_deck_count_and_returns_same_card :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "assignment_feed", in_memory=true)
	defer ph_close(&h)
	auth := contracts.Auth_Context{kind=.Session, user_id=string(PH_OWNER)}
	c, ok, e := iface.card_create(&h.cards, {
		card_id="crd_mem_fixture", owner_user_id=PH_OWNER, title="Check a proposed memory", status="pending",
		provider=domain.CARD_PROVIDER_MEMORY_PROPOSAL, kind=domain.CARD_KIND_MEMORY,
		attention_since="2026-10-16T00:00:00Z", created_at="2026-10-16T00:00:00Z", updated_at="2026-10-16T00:00:00Z",
		source_marker="proposal-revision", operations_json="[]", details_json="{}",
		action_refs_json=`{"chain_id":"chain_att","memory_id":"fixture"}`,
	})
	if !testing.expect(t, ok, e.message) do return
	a := domain.Attention_Assignment{
		owner=PH_OWNER, card_id=c.card_id, chain_id=PH_CHAIN, request_id="same", source_marker=c.source_marker,
		work_task_id="task_recommend", agent_id="agt_recommend", agent_name="Reviewer", status="assigned",
	}
	e = h.tasks.assignments.insert(h.tasks.ctx, a)
	if !testing.expect(t, e.code == .None, e.message) do return
	deck, d_err := list_attention(&h.svc, auth, "all", "", true)
	defer delete(deck.items)
	testing.expect(t, d_err.code == .None && len(deck.items) == 0 && deck.counts.assigned == 1 && deck.counts.memory == 0, "assignment is not actionable in the regular deck")
	assigned, a_err := list_attention(&h.svc, auth, "all", "assigned", true, {chain_id=string(PH_CHAIN)})
	defer delete(assigned.items)
	if !testing.expect(t, a_err.code == .None && len(assigned.items) == 1, a_err.message) do return
	testing.expect_value(t, string(assigned.items[0].card.card_id), string(c.card_id))
	testing.expect_value(t, assigned.items[0].assignment.request_id, a.request_id)

	a.status = "taken_back"
	e = h.tasks.assignments.update(h.tasks.ctx, a)
	if !testing.expect(t, e.code == .None, e.message) do return
	back, b_err := list_attention(&h.svc, auth, "all", "", true)
	defer delete(back.items)
	if !testing.expect(t, b_err.code == .None && len(back.items) == 1, b_err.message) do return
	testing.expect(t, back.counts.assigned == 0 && back.counts.memory == 1, "return restores only the memory count")
	testing.expect_value(t, string(back.items[0].card.card_id), string(c.card_id))
	testing.expect_value(t, back.items[0].assignment.status, "")
}

// This is the same instance-token call used by the agent card endpoints.
assignment_guard_fixture :: proc(t: ^testing.T, h: ^Projector_Harness, c: domain.Card, ticket: domain.Task_ID = "") -> bool {
	request := strings.concatenate({"receipt:", string(c.card_id)}, context.temp_allocator)
	targets, json_err := json.marshal(card_assignment_targets(c), allocator=context.temp_allocator)
	if !testing.expect(t, json_err == nil, "encode the source decision targets") do return false
	e := h.tasks.assignments.insert(h.tasks.ctx, {
		owner=PH_OWNER, request_id=request, work_task_id=domain.Task_ID(request), card_id=c.card_id, chain_id=PH_CHAIN,
		agent_id="agt_rev", instance_id="inst_prop", source_task_id=ticket, source_marker=assignment_marker(c),
		decision_targets_json=string(targets), status="assigned",
	})
	return testing.expect(t, e.code == .None, e.message)
}

assignment_reviewer_token :: proc() -> contracts.Auth_Context {
	return {kind=.Instance_Token, user_id=string(PH_OWNER), agent_instance_id="inst_prop"}
}

assignment_assert_card_denied :: proc(t: ^testing.T, h: ^Projector_Harness, id: domain.Card_ID) {
	token := assignment_reviewer_token()
	_, accepted, e := accept_card(&h.svc, token, id)
	testing.expect(t, !accepted && e.code == .Forbidden && strings.contains(e.details_json, "assigned_agent_cannot_decide"), e.message)
	_, rejected, re := reject_card(&h.svc, token, id, {summary="No"})
	testing.expect(t, !rejected && re.code == .Forbidden && strings.contains(re.details_json, "assigned_agent_cannot_decide"), re.message)
	_, discarded, de := discard_card(&h.svc, token, id)
	testing.expect(t, !discarded && de.code == .Forbidden && strings.contains(de.details_json, "assigned_agent_cannot_decide"), de.message)
}

@(test)
test_attention_assignment_refuses_memory_generic_and_alias_card_decisions :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "assign_card_authority", in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	pm_seed_memory_fixtures(t, &h)
	memory := pm_propose(t, &h, "Keep this memory")
	original, found := ph_card(t, &h, attention_memory_card_id(memory.memory_id))
	if !testing.expect(t, found, "memory card exists") || !assignment_guard_fixture(t, &h, original) do return
	assignment_assert_card_denied(t, &h, original.card_id)
	alias, created, err := create_card(&h.svc, assignment_reviewer_token(), {
		title="Alternative action for the same memory",
		operations_json=strings.concatenate({`[{"op":"memory.reject","args":{"id":"`, memory.memory_id, `"}}]`}, context.temp_allocator),
	})
	if !testing.expect(t, created, err.message) do return
	assignment_assert_card_denied(t, &h, alias.card_id)
	generic, g_ok, gerr := create_card(&h.svc, ph_auth(), {title="Decide this proposal", operations_json="[]"})
	if !testing.expect(t, g_ok, gerr.message) || !assignment_guard_fixture(t, &h, generic) do return
	assignment_assert_card_denied(t, &h, generic.card_id)
	_, approved, ae := accept_card(&h.svc, ph_auth(), original.card_id)
	testing.expect(t, approved, ae.message)
	fresh, exists, _ := iface.content_get_memory(&h.content, memory.memory_id)
	testing.expect(t, exists && fresh.status == "active", "the owner retains memory authority")
	_, user_accepted, ue := accept_card(&h.svc, ph_auth(), generic.card_id)
	testing.expect(t, user_accepted, ue.message)
	// An unrelated legacy action by the same agent did not become user-only.
	unrelated, uok, uerr := create_card(&h.svc, assignment_reviewer_token(), {title="Unrelated action", operations_json="[]"})
	if !testing.expect(t, uok, uerr.message) do return
	_, agent_accepted, aerr := accept_card(&h.svc, assignment_reviewer_token(), unrelated.card_id)
	testing.expect(t, agent_accepted, aerr.message)
}

@(test)
test_attention_assignment_cancel_recommendation_returns_source_and_cancel_fix_resolves :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "assign_cancel_feed", in_memory=true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	h.engine.uow_factory = &h.factory
	h.engine.attention = &h.svc.attention_notifier
	for is_fix in ([]bool{false, true}) {
		source := ph_task("task_fix" if is_fix else "task_question", .In_Validation, ph_ago(0))
		if is_fix do source.blocked_on_json = `{"kind":"human","reason":"merge_conflict"}`
		ph_save_task(t, &h, source)
		migrated := strings.concatenate({`{"state":"backlog","published":true,"blocked_on":`, source.blocked_on_json, "}"}, context.temp_allocator)
		_, seeded, seed_err := taskv2.append_event(&h.tasks, &h.clock, source, taskv2.actor_from_auth(ph_auth()), taskv2.EV_MIGRATED, migrated)
		if !testing.expect(t, seeded, seed_err.message) do return
		c, found := ph_card(t, &h, attention_task_card_id(source.task_id))
		if !testing.expect(t, found, "source card exists") do return
		work := source
		if !is_fix {
			work.task_id = "task_recommend_cancel"
			work.state = .Ready
			work.blocked_on_json = ""
			work.generated_by_json = `{"kind":"attention_recommendation"}`
			_, saved, save_err := iface.taskchain_save_task(&h.tasks, work)
			if !testing.expect(t, saved, save_err.message) do return
		}
		e := h.tasks.assignments.insert(h.tasks.ctx, {
			owner=PH_OWNER, chain_id=PH_CHAIN, request_id=string(source.task_id), card_id=c.card_id,
			fix=is_fix, work_task_id=work.task_id, source_task_id=source.task_id, source_marker=assignment_marker(c),
			agent_id="agt_fix", status="assigned",
		})
		if !testing.expect(t, e.code == .None, e.message) do return
		e = taskv2.cancel_task(&h.engine, work, taskv2.actor_from_auth(ph_auth()), "Do not do this work")
		if !testing.expect(t, e.code == .None, e.message) do return
		fresh, exists := ph_card(t, &h, c.card_id)
		expected := domain.CARD_STATUS_RESOLVED if is_fix else domain.CARD_STATUS_PENDING
		testing.expect(t, exists && fresh.status == expected, "only the cancelled Fix source retires")
		rows, read_err := iface.attention_assignment_list(&h.tasks, PH_OWNER, .Card, string(c.card_id))
		testing.expect(t, read_err.code == .None && len(rows) == 0, "a terminal work item leaves no open receipt")
	}
}

@(test)
test_attention_assignment_approval_revision_fences_existing_cursor :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "assign_approval_cursor", in_memory=true)
	defer ph_close(&h)
	make_card :: proc(t: ^testing.T, h: ^Projector_Harness, id: domain.Card_ID) -> domain.Card {
		c, ok, e := iface.card_create(&h.cards, {
			card_id=id, owner_user_id=PH_OWNER, kind=domain.CARD_KIND_APPROVAL, title="Approve an action",
			status=domain.CARD_STATUS_PENDING, operations_json="[]", source_marker="version-1",
			attention_since="2026-10-16T00:00:00Z", created_at="2026-10-16T00:00:00Z", updated_at="2026-10-16T00:00:00Z",
		})
		testing.expect(t, ok, e.message)
		return c
	}
	_ = make_card(t, &h, "crd_a")
	unseen := make_card(t, &h, "crd_b")
	first, e := list_attention(&h.svc, ph_auth(), "all", domain.CARD_KIND_APPROVAL, true, {limit=1})
	defer delete(first.items)
	if !testing.expect(t, e.code == .None && first.next_cursor != "" && first.counts.approval == 2, e.message) do return
	if !assignment_guard_fixture(t, &h, unseen) do return
	stale, se := list_attention(&h.svc, ph_auth(), "all", domain.CARD_KIND_APPROVAL, true, {limit=1, cursor=first.next_cursor})
	defer delete(stale.items)
	testing.expect(t, se.code == .None && stale.restart_required && stale.counts.approval == 1 && stale.counts.assigned == 1, "assigning an unseen approval invalidates the regular cursor without double counting")
	assigned, ae := list_attention(&h.svc, ph_auth(), "all", "assigned", true, {chain_id=string(PH_CHAIN)})
	defer delete(assigned.items)
	if !testing.expect(t, ae.code == .None && len(assigned.items) == 1 && assigned.items[0].card.card_id == unseen.card_id, "chainless approval appears in its assignment chain") do return
	rows, _ := iface.attention_assignment_list(&h.tasks, PH_OWNER, .Card, string(unseen.card_id))
	if !testing.expect_value(t, len(rows), 1) do return
	a := rows[0]
	a.status = "taken_back"
	e = h.tasks.assignments.update(h.tasks.ctx, a)
	if !testing.expect(t, e.code == .None, e.message) do return
	stale_after, sae := list_attention(&h.svc, ph_auth(), "all", domain.CARD_KIND_APPROVAL, true, {limit=1, cursor=first.next_cursor})
	defer delete(stale_after.items)
	testing.expect(t, sae.code == .None && stale_after.restart_required && stale_after.counts.approval == 2 && stale_after.counts.assigned == 0, "Take back uses the combined approval revision trigger")
}
