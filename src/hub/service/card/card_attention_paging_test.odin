package card

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskv2 "odin_test:hub/service/taskv2"

@(test)
test_attention_cursor_same_second_changes_and_scoped_counts :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_cursor", in_memory = true)
	defer ph_close(&h)
	h.clock = platform.Clock{now = proc(_: rawptr) -> string { return "2026-10-02T00:00:00Z" }}
	born :: "2026-10-01T16:00:00Z"
	for i in 0 ..< 55 {
		id := fmt.tprintf("task_page_%02d", i)
		ph_save_task(t, &h, ph_task(id, .In_Validation, born))
	}
	other := ph_task("task_page_other", .In_Validation, born)
	other.chain_id = "chain_other"
	_, _, _ = iface.taskchain_save_chain(&h.tasks, {chain_id = other.chain_id, owner_user_id = PH_OWNER, title = "Another chain", status = .Active})
	ph_save_task(t, &h, other)

	p1, e1 := list_attention(&h.svc, ph_auth(), "all", "", true, {chain_id = string(PH_CHAIN)})
	defer delete(p1.items)
	if !testing.expect(t, e1.code == .None && len(p1.items) == 50 && p1.next_cursor != "", e1.message) do return
	testing.expect_value(t, p1.counts.task, 55)
	testing.expect_value(t, p1.items[0].card.card_id, attention_task_card_id("task_page_00"))
	testing.expect_value(t, p1.items[49].card.card_id, attention_task_card_id("task_page_49"))

	// A deletion and an insertion in the same clock second must not make
	// a seen row reappear or push an unseen, unchanged row out of this scan.
	_, deleted, derr := discard_card(&h.svc, ph_auth(), p1.items[0].card.card_id)
	testing.expect(t, deleted, derr.message)
	ph_save_task(t, &h, ph_task("task_page_55", .In_Validation, born))
	p2, e2 := list_attention(&h.svc, ph_auth(), "all", "", true, {chain_id = string(PH_CHAIN), cursor = p1.next_cursor})
	defer delete(p2.items)
	if !testing.expect(t, e2.code == .None && len(p2.items) == 5 && p2.next_cursor == "", e2.message) do return
	testing.expect_value(t, p2.counts.task, 55)
	for row, i in p2.items do testing.expect_value(t, row.card.card_id, attention_task_card_id(domain.Task_ID(fmt.tprintf("task_page_%02d", 50 + i))))

	_, wrong := list_attention(&h.svc, ph_auth(), "all", "", true, {chain_id = "chain_other", cursor = p1.next_cursor})
	testing.expect_value(t, wrong.code, domain.Error_Code.Validation_Failed)
}

@(test)
test_attention_combines_chain_instance_and_memory_groups :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_groups", in_memory = true)
	defer ph_close(&h)
	pm_seed_memory_fixtures(t, &h)
	first := pm_propose(t, &h, "First decision")
	second := pm_propose(t, &h, "Second decision")
	ph_conversation(t, &h, "chat_matching", "inst_prop")
	ph_message(t, &h, "msg_matching", "chat_matching", "inst_prop", "agent_to_user", ph_ago(0), `{"options":["Yes","No"]}`)
	ph_conversation(t, &h, "chat_unrelated", "inst_other")
	ph_message(t, &h, "msg_unrelated", "chat_unrelated", "inst_other", "agent_to_user", ph_ago(0), `{"options":["Yes","No"]}`)
	task := ph_task("task_instance_scope", .In_Validation, ph_ago(0))
	task.attempt_no = 1
	_, _, _ = iface.taskchain_save_task(&h.tasks, task)
	_, attempt_saved, attempt_err := iface.taskchain_save_attempt(&h.tasks, {
		task_id = task.task_id, chain_id = PH_CHAIN, owner_user_id = PH_OWNER, attempt_no = 1,
		holder_instance_id = "inst_prop", started_at = task.updated_at,
	})
	if !testing.expect(t, attempt_saved, attempt_err.message) do return
	ph_save_task(t, &h, task)
	q := Attention_Filters{chain_id = string(PH_CHAIN), instance_id = "inst_prop"}
	r, err := list_attention(&h.svc, ph_auth(), "all", "", true, q)
	defer delete(r.items)
	if !testing.expect(t, err.code == .None && len(r.items) == 4, err.message) do return
	testing.expect_value(t, r.counts.message, 1)
	for item in r.items do testing.expect_value(t, item.ctx.chain_id, string(PH_CHAIN))
	testing.expect_value(t, r.counts.task, 1)
	testing.expect_value(t, r.counts.memory, 2)
	groups := attention_memory_groups(r.items)
	if !testing.expect(t, len(groups) == 1 && len(groups[0].members) == 2, "matching memories grouped under their chain") do return
	testing.expect_value(t, groups[0].chain_id, string(PH_CHAIN))
	ids := make(map[string]bool)
	for member in groups[0].members do ids[member.memory_id] = true
	defer delete(ids)
	testing.expect(t, ids[first.memory_id] && ids[second.memory_id], "group retains each proposal's distinct action ID")
	q.chain_id = "chain_other"
	no_rows, _ := list_attention(&h.svc, ph_auth(), "all", "", true, q)
	defer delete(no_rows.items)
	testing.expect_value(t, len(no_rows.items), 0)
	testing.expect_value(t, no_rows.counts.message + no_rows.counts.memory + no_rows.counts.task, 0)
}

@(test)
test_attention_task_asks_are_read_from_the_bound_source :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_asks", in_memory = true)
	defer ph_close(&h)
	task := ph_task("task_ask", .In_Validation, ph_ago(0))
	task.blocked_on_json = `{"kind":"human","reason":"Audit inst_hidden /tmp/example git status","user_ask":{"v":1,"headline":"Choose a rollout","gist":["You can try a small group first."],"options":[{"id":"pilot","label":"Pilot rollout"}],"recommended":"pilot","links":[{"label":"Rollout notes","ref":"artifact://art_notes"}],"shots":["art_screen"]}}`
	ph_save_task(t, &h, task)
	result, err := list_attention(&h.svc, ph_auth(), "all", "", true, {light = true})
	defer delete(result.items)
	if !testing.expect(t, err.code == .None && len(result.items) == 1, err.message) do return
	card := result.items[0]
	testing.expect_value(t, card.type, "answer")
	testing.expect_value(t, card.ask.headline, "Choose a rollout")
	testing.expect_value(t, card.ask.recommended, "pilot")
	testing.expect_value(t, len(card.ask.options) + len(card.ask.links) + len(card.ask.shots), 3)
	stored, found := ph_card(t, &h, card.card.card_id)
	if !testing.expect(t, found, "backing card exists") do return
	for row in ([]string{stored.source_marker, stored.details_json}) {
		testing.expect(t, !strings.contains(row, "Choose a rollout") && !strings.contains(row, "inst_hidden"), "ask and raw reason are not copied into the card")
	}

	review := ph_task("task_legacy_review", .In_Progress, ph_ago(0))
	review.title = "Review task_hidden rollout"
	review.state = .In_Review
	review.requires_user_approval = true
	review.attempt_no = 2
	_, _, _ = iface.taskchain_save_task(&h.tasks, review)
	_, _ = taskv2.save_facet_verbatim(&h.engine, review, 1, taskv2.FACET_USER_ASK, `{"v":1,"headline":"Old text","gist":["Old gist."]}`, taskv2.FACET_WRITER_AGENT)
	_, _ = taskv2.save_facet_verbatim(&h.engine, review, 2, taskv2.FACET_HANDOFF, `{"summary":"Rollout is ready. See inst_hidden at /tmp/example and run git status."}`, taskv2.FACET_WRITER_AGENT)
	_, _ = taskv2.save_facet_verbatim(&h.engine, review, 2, taskv2.FACET_PLAN, `{"content":"private plan body"}`, taskv2.FACET_WRITER_AGENT)
	ph_save_task(t, &h, review)
	second, _ := list_attention(&h.svc, ph_auth(), "all", "task", true)
	defer delete(second.items)
	if !testing.expect(t, len(second.items) == 2, "both projected task rows") do return
	item := second.items[1]
	testing.expect_value(t, item.type, "approve")
	testing.expect_value(t, item.ask.headline, "Review rollout")
	testing.expect_value(t, item.ask.gist[0], "Rollout is ready.")
	if testing.expect(t, item.plan_count == 1 && len(item.plan_refs) == 1, "one plan reference") {
		testing.expect_value(t, item.plan_refs[0].attempt_no, 2)
	}
}

@(test)
test_attention_gate_prompt_fallback_and_hidden_pin_staleness :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_gate", in_memory = true)
	defer ph_close(&h)
	h.engine.uow_factory = &h.factory
	h.svc.uow_factory = &h.factory
	uow, opened, open_err := iface.unit_of_work_begin(&h.factory)
	if !testing.expect(t, opened, open_err.message) do return
	_, run_saved, run_err := iface.taskchain_insert_workflow_run(&h.tasks, {
		run_id = "run_att_gate", chain_id = PH_CHAIN, owner_user_id = PH_OWNER,
		title = "Review the rollout", definition_ref = "gate@1", spec_json = `{"schema":"workflow.v1","name":"gate","stages":[{"key":"approve","kind":"gate","approver":"user"},{"key":"pinned","kind":"gate","approver":"user"}]}`,
		inputs_json = "{}", current_execution_no = 1, request_id = "gate", request_hash = "hash", created_by_kind = "user", created_by_id = string(PH_OWNER), revision = 1,
	})
	if !testing.expect(t, run_saved, run_err.message) {
		iface.unit_of_work_rollback(&uow)
		return
	}
	_, execution_saved, execution_err := iface.taskchain_insert_workflow_execution(&h.tasks, {
		run_id = "run_att_gate", execution_no = 1, chain_id = PH_CHAIN, owner_user_id = PH_OWNER,
		state = domain.WORKFLOW_EXECUTION_RUNNING, resolved_inputs_json = "{}", output_manifest_json = "{}", revision = 1,
	})
	if !testing.expect(t, execution_saved, execution_err.message) {
		iface.unit_of_work_rollback(&uow)
		return
	}
	committed, commit_err := iface.unit_of_work_commit(&uow)
	if !testing.expect(t, committed, commit_err.message) do return
	gate := ph_task("task_gate", .In_Progress, ph_ago(0))
	gate.workflow_run_id, gate.workflow_execution_no, gate.stage_key = "run_att_gate", 1, "approve"
	gate.kind = .Gate
	gate.title = "Approve the rollout"
	gate.brief_json = `{"approver":"user","prompt":"Try a limited rollout first. See c9d6c229."}`
	gate.state = .In_Review
	gate.requires_user_approval = true
	ph_save_task(t, &h, gate)
	legacy, _ := list_attention(&h.svc, ph_auth(), "all", "task", true)
	defer delete(legacy.items)
	if !testing.expect_value(t, len(legacy.items), 1) do return
	testing.expect_value(t, legacy.items[0].plan_count, 0)
	testing.expect_value(t, legacy.items[0].ask.gist[0], "Try a limited rollout first.")
	testing.expect_value(t, legacy.items[0].ask.links[0].label, "Ticket")

	pm_seed_memory_fixtures(t, &h)
	if assignment_guard_fixture(t, &h, legacy.items[0].card, gate.task_id) {
		assignment_assert_card_denied(t, &h, legacy.items[0].card.card_id)
		rows, _ := iface.attention_assignment_list(&h.tasks, PH_OWNER, .Card, string(legacy.items[0].card.card_id))
		if testing.expect_value(t, len(rows), 1) {
			row := rows[0]
			row.status = "taken_back"
			testing.expect_value(t, h.tasks.assignments.update(h.tasks.ctx, row).code, domain.Error_Code.None)
		}
	}

	for i in 0..<4 {
		source := ph_task(fmt.tprintf("task_plan_%d", i), .Completed, ph_ago(0))
		source.attempt_no = 1
		ph_save_task(t, &h, source)
	}
	// A generated gate's brief is immutable. Insert a distinct post-change
	// gate rather than editing the legacy gate's definition.
	gate.task_id, gate.stage_key = "task_gate_with_pins", "pinned"
	gate.brief_json = `{"approver":"user","prompt":"Try a limited rollout first.","plan_pins":[{"task_id":"task_plan_0","attempt_no":1},{"task_id":"task_plan_1","attempt_no":1},{"task_id":"task_plan_2","attempt_no":1},{"task_id":"task_plan_3","attempt_no":1}]}`
	ph_save_task(t, &h, gate)
	current, _ := list_attention(&h.svc, ph_auth(), "all", "task", true)
	defer delete(current.items)
	if !testing.expect_value(t, len(current.items), 2) do return
	testing.expect_value(t, current.items[1].plan_count, 4)
	testing.expect_value(t, len(current.items[1].plan_refs), 3)
	testing.expect(t, !current.items[1].plan_stale, "all pinned attempts still current")
	last := ph_task("task_plan_3", .Completed, ph_ago(0))
	last.attempt_no = 2
	ph_save_task(t, &h, last)
	stale, _ := list_attention(&h.svc, ph_auth(), "all", "task", true)
	defer delete(stale.items)
	if !testing.expect_value(t, len(stale.items), 2) do return
	testing.expect(t, stale.items[1].plan_stale, "even a pin past the display limit invalidates approval")
	testing.expect(t, strings.contains(stale.items[1].ask.gist[0], "plan changed"), "the card explains why approval is stale")
	_, success, err := accept_card(&h.svc, ph_auth(), stale.items[1].card.card_id)
	testing.expect(t, !success && err.code == .Conflict && strings.contains(err.details_json, "stale_gate_plan"), err.message)
}

@(test)
test_attention_actions_reject_an_older_displayed_attempt_or_block :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_stale_actions", in_memory = true)
	defer ph_close(&h)
	task := ph_task("task_old_question", .In_Validation, ph_ago(0))
	task.attempt_no = 1
	ph_save_task(t, &h, task)
	id := attention_task_card_id(task.task_id)
	old_block := attention_block_id(task.blocked_on_json)

	task.blocked_on_json = `{"kind":"human","reason":"Which rollout should I start?"}`
	ph_save_task(t, &h, task)
	_, deleted, derr := discard_card(&h.svc, ph_auth(), id, {expected_block = old_block})
	testing.expect(t, !deleted && derr.code == .Conflict, "a new question cannot be deleted using the prior question's context")
	_, accepted, aerr := accept_card(&h.svc, ph_auth(), id, {note = "Use the first database", expected_block = old_block})
	testing.expect(t, !accepted && aerr.code == .Conflict, "the old answer cannot clear the new question")

	review := ph_task("task_new_review", .In_Progress, ph_ago(0))
	review.state = .In_Review
	review.requires_user_approval = true
	review.attempt_no = 2
	ph_save_task(t, &h, review)
	review_id := attention_task_card_id(review.task_id)
	old := Card_Decision{expected_attempt_no = 1, has_expected_attempt = true, summary = "Review the older submission"}
	_, rejected, rerr := reject_card(&h.svc, ph_auth(), review_id, old)
	testing.expect(t, !rejected && rerr.code == .Conflict, "a new submission cannot be rejected using the prior attempt")
	_, deleted, derr = discard_card(&h.svc, ph_auth(), review_id, old)
	testing.expect(t, !deleted && derr.code == .Conflict, "a new submission cannot be deleted using the prior attempt")
	still, has, _ := iface.card_get(&h.cards, review_id)
	testing.expect(t, has && still.status == domain.CARD_STATUS_PENDING, "the new submission's card remains actionable")
}

@(test)
test_attention_changed_unseen_row_requires_cursor_restart :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_restart", in_memory = true)
	defer ph_close(&h)
	born := ph_ago(0)
	for i in 0..<53 do ph_save_task(t, &h, ph_task(fmt.tprintf("task_restart_%02d", i), .In_Validation, born))
	first, first_err := list_attention(&h.svc, ph_auth(), "all", "task", true, {light = true, limit = 50})
	defer delete(first.items)
	if !testing.expect(t, first_err.code == .None && len(first.items) == 50 && first.next_cursor != "" && !first.restart_required, "fresh page has a continuation") do return
	changed := ph_task("task_restart_51", .In_Validation, born)
	changed.blocked_on_json = `{"kind":"human","reason":"Can we start the new rollout?"}`
	ph_save_task(t, &h, changed)
	rest, rest_err := list_attention(&h.svc, ph_auth(), "all", "task", true, {light = true, limit = 50, cursor = first.next_cursor})
	defer delete(rest.items)
	testing.expect(t, rest_err.code == .None && rest.next_cursor == "" && rest.restart_required, "a final page with a fenced unseen card must explicitly request restart")
	testing.expect_value(t, rest.counts.task, 53)
	testing.expect_value(t, len(rest.items), 2)

	// A client patched to the change (card_attention_changes.odin) pages on.
	patch, patch_err := list_attention_changes(&h.svc, ph_auth(), {string(attention_task_card_id(changed.task_id))}, {{"all", "", ""}})
	testing.expect(t, patch_err.code == .None && patch.revision > 0, patch_err.message)
	patched, patched_err := list_attention(&h.svc, ph_auth(), "all", "task", true, {light = true, limit = 50, cursor = first.next_cursor, revision = patch.revision})
	defer delete(patched.items)
	testing.expect(t, patched_err.code == .None && !patched.restart_required && len(patched.items) == 3, "no restart for a change the client already has")

	fresh, fresh_err := list_attention(&h.svc, ph_auth(), "all", "task", true, {light = true, limit = 100})
	defer delete(fresh.items)
	if !testing.expect(t, fresh_err.code == .None && len(fresh.items) == 53 && !fresh.restart_required, "fresh traversal sees all current rows") do return
	testing.expect_value(t, fresh.items[51].card.card_id, attention_task_card_id(changed.task_id))
	testing.expect_value(t, fresh.items[51].ask.gist[0], "Can we start the new rollout?")
}

@(test)
test_attention_legacy_totals_do_not_starve_other_card_kinds :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_legacy_buckets", in_memory = true)
	defer ph_close(&h)
	born := ph_ago(0)
	for i in 0..<55 do ph_save_task(t, &h, ph_task(fmt.tprintf("task_legacy_%02d", i), .In_Validation, born))
	pm_seed_memory_fixtures(t, &h)
	memory := pm_propose(t, &h, "Approve a reusable note")
	_, deleted, _ := discard_card(&h.svc, ph_auth(), attention_task_card_id("task_legacy_00"))
	if !testing.expect(t, deleted, "a deleted task leaves its bucket") do return
	legacy, err := list_attention(&h.svc, ph_auth(), "all", "", true, {legacy_unpaged = true})
	defer delete(legacy.items)
	if !testing.expect(t, err.code == .None && len(legacy.items) == 51 && legacy.next_cursor == "", "50 live tasks and one memory") do return
	testing.expect_value(t, legacy.counts.task, 54)
	testing.expect_value(t, legacy.counts.memory, 1)
	testing.expect_value(t, legacy.items[50].card.card_id, attention_memory_card_id(memory.memory_id))
}

@(test)
test_attention_light_keeps_sealed_titles_for_cards_and_memory_members :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_sealed_titles", in_memory = true)
	defer ph_close(&h)
	task_title :: "vault:v2:0123456789abcdef:e1:AQID"
	mem_title :: "vault:v2:0123456789abcdef:e1:AQIE"
	task := ph_task("task_sealed", .In_Validation, ph_ago(0))
	task.title = task_title
	ph_save_task(t, &h, task)
	pm_seed_memory_fixtures(t, &h)
	sealed := pm_propose(t, &h, mem_title)
	plain := pm_propose(t, &h, "A separate memory")
	result, err := list_attention(&h.svc, ph_auth(), "all", "", true, {light = true})
	defer delete(result.items)
	if !testing.expect(t, err.code == .None && len(result.items) == 3, "all entitled cards are returned") do return
	for item in result.items {
		switch item.card.card_id {
		case attention_task_card_id(task.task_id): testing.expect_value(t, item.sealed_title, task_title)
		case attention_memory_card_id(sealed.memory_id): testing.expect_value(t, item.sealed_title, mem_title)
		case attention_memory_card_id(plain.memory_id): testing.expect_value(t, item.sealed_title, "")
		}
		testing.expect(t, !strings.contains(item.ask.headline, "vault:"), "ciphertext is for decryption, not headline display")
	}
	groups := attention_memory_groups(result.items)
	if !testing.expect(t, len(groups) == 1 && len(groups[0].members) == 2, "a chain grouping includes both proposals") do return
	for member in groups[0].members {
		if member.memory_id == sealed.memory_id {
			testing.expect_value(t, member.sealed_title, mem_title)
		} else {
			testing.expect_value(t, member.headline, "A separate memory")
			testing.expect_value(t, member.sealed_title, "")
		}
	}
}

@(test)
test_attention_approval_update_fences_same_second_cursor :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_approval_cursor", in_memory = true)
	defer ph_close(&h)
	h.clock = platform.Clock{now = proc(_: rawptr) -> string { return "2026-10-02T00:00:00Z" }}
	for title in ([]string{"Approve the memory", "Create the issue"}) {
		_, made, err := create_card(&h.svc, ph_auth(), {title = title, provider = domain.CARD_PROVIDER_CURATOR_LLM})
		if !testing.expect(t, made, err.message) do return
	}
	p1, e1 := list_attention(&h.svc, ph_auth(), "all", "", true, {light = true, limit = 1})
	if !testing.expect(t, e1.code == .None && len(p1.items) == 1 && p1.next_cursor != "", "first page cuts between approvals") do return
	seen := p1.items[0].card.card_id
	_, updated, uerr := update_card(&h.svc, ph_auth(), seen, {has_rationale = true, rationale = "Changed"})
	if !testing.expect(t, updated, uerr.message) do return
	p2, e2 := list_attention(&h.svc, ph_auth(), "all", "", true, {light = true, limit = 2, cursor = p1.next_cursor})
	if !testing.expect(t, e2.code == .None, e2.message) do return
	testing.expect(t, p2.restart_required, "changed approval requires a fresh traversal")
	testing.expect(t, len(p2.items) == 1 && p2.items[0].card.card_id != seen, "seen approval is not emitted again")
}

@(test)
test_attention_escalations_are_fix_cards_with_options :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_fix_cards", in_memory = true)
	defer ph_close(&h)
	Case :: struct { id, block, generated, gist, first: string, options: int, hub: bool }
	cases := []Case{
		{"task_failed", `{"kind":"human","reason":"recovery_escalated","cause":"oscillation","escalation":"failed_again","recovery_task_id":"task_secret"}`, "", "It was recovered once and failed again: it is stuck in review rounds.", "retry", 3, true},
		{"task_agent", `{"kind":"agent_not_running","agent_id":"agt_secret","bridge_id":"brg_secret","reason":"Agent agt_secret is not running","recovery_escalated":"coordinator_down"}`, "", "The coordinator is not running, and its agent is not running.", "start", 3, true},
		{"task_merge", `{"kind":"human","reason":"merge_conflict","since_ms":1}`, "", "Its finished branch has a merge conflict that needs you.", "retry", 3, true},
		{"task_ask", `{"kind":"human","reason":"Which way?","user_ask":{"v":1,"headline":"Pick a machine","gist":["The ticket needs another machine."],"options":[{"id":"cancel","label":"Use the laptop"},{"id":"wait","label":"Wait"}]}}`, `{"kind":"recovery","task_id":"task_failed"}`, "The ticket needs another machine.", "cancel", 2, false},
		{"task_plain", `{"kind":"human","reason":"Should it move to the laptop?"}`, `{"kind":"recovery","task_id":"task_failed"}`, "Should it move to the laptop?", "retry", 3, true},
	}
	for c in cases {
		task := ph_task(c.id, .In_Validation, ph_ago(0))
		task.blocked_on_json = c.block
		task.generated_by_json = c.generated
		ph_save_task(t, &h, task)
	}
	result, err := list_attention(&h.svc, ph_auth(), "all", "task", true, {light = true})
	defer delete(result.items)
	if !testing.expect(t, err.code == .None && len(result.items) == len(cases), err.message) do return
	for item in result.items {
		id := attention_json_field(item.card.action_refs_json, "task_id")
		for c in cases {
			if c.id != id do continue
			testing.expect_value(t, item.type, "fix")
			testing.expect_value(t, item.hub_options, c.hub)
			if testing.expect(t, len(item.ask.gist) == 1 && len(item.ask.options) == c.options, id) {
				testing.expect_value(t, item.ask.gist[0], c.gist)
				testing.expect_value(t, item.ask.options[0].id, c.first)
			}
			testing.expect_value(t, contracts.user_ask_validate(item.ask), "")
			stored, _ := ph_card(t, &h, item.card.card_id)
			testing.expect(t, !strings.contains(stored.rationale, "_"), stored.rationale)
		}
	}
	// A sealed title stays the headline of a hub escalation.
	for item in result.items do if item.hub_options do testing.expect(t, item.sealed_title != "", "sealed ticket title")
}

// The light item and the stored details carry the launch error; also
// when recovery handed the block over. An offline machine and an escalation
// about something else do not, and it is never in the sentence.
@(test)
test_attention_fix_card_launch_error :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_launch_error", in_memory = true)
	defer ph_close(&h)
	bridge_impl: sqlite.Bridge_Repo_SQLite
	bridges := sqlite.new_bridge_repository(&bridge_impl, &h.conn)
	h.engine.bridges = &bridges
	_, _, _ = iface.bridge_save_bridge(&bridges, domain.Bridge{bridge_id = "br_off", owner_user_id = PH_OWNER, status = .Offline})
	Case :: struct { id, block, gist, error: string }
	cases := []Case{
		{"task_new", `{"kind":"agent_not_running","reason":"Agent agt_w (claude/opus) on bridge br_1 is not running: denied (failed)","launch_error":"denied"}`, "Its agent is not running.", "denied"},
		{"task_old", `{"kind":"agent_not_running","reason":"Agent agt_w (claude/opus) on bridge br_1 is not running: launch refused"}`, "Its agent is not running.", "launch refused"},
		{"task_none", `{"kind":"agent_not_running","reason":"Agent agt_w (claude/opus) on bridge br_1 is not running: x","launch_error":""}`, "Its agent is not running.", ""},
		{"task_offline", `{"kind":"agent_not_running","bridge_id":"br_off","reason":"x","launch_error":"denied"}`, "Its machine is offline.", ""},
		{"task_escalated", `{"kind":"agent_not_running","reason":"x","launch_error":"denied","recovery_escalated":"coordinator_down"}`, "The coordinator is not running, and its agent is not running.", "denied"},
		{"task_escalated_old", `{"kind":"agent_not_running","reason":"Agent agt_w (claude/opus) on bridge br_1 is not running: launch refused","recovery_escalated":"failed_again"}`, "It was recovered once and failed again: its agent is not running.", "launch refused"},
		{"task_escalated_none", `{"kind":"agent_not_running","reason":"x","launch_error":"","recovery_escalated":"recovery_failed"}`, "It could not be recovered: its agent is not running.", ""},
		{"task_escalated_offline", `{"kind":"agent_not_running","bridge_id":"br_off","reason":"x","launch_error":"denied","recovery_escalated":"failed_again"}`, "Its machine is offline.", ""},
		{"task_reviewers", `{"kind":"agent_not_running","reason":"x","launch_error":"denied","recovery_escalated":"review_gate_weakened"}`, "Its recovery changed who must review it.", ""},
		{"task_cancelled", `{"kind":"human","reason":"recovery_escalated","cause":"agent_not_running","escalation":"recovery_cancelled","launch_error":"denied"}`, "Its recovery was cancelled while its agent is not running.", ""},
	}
	for c in cases {
		task := ph_task(c.id, .In_Validation, ph_ago(0))
		task.blocked_on_json = c.block
		ph_save_task(t, &h, task)
	}
	result, err := list_attention(&h.svc, ph_auth(), "all", "task", true, {light = true})
	defer delete(result.items)
	if !testing.expect(t, err.code == .None && len(result.items) == len(cases), err.message) do return
	for item in result.items {
		id := attention_json_field(item.card.action_refs_json, "task_id")
		for c in cases {
			if c.id != id do continue
			testing.expect_value(t, item.ask.gist[0], c.gist)
			testing.expect_value(t, item.launch_error, c.error)
			stored, _ := ph_card(t, &h, item.card.card_id)
			testing.expect_value(t, attention_json_field(stored.details_json, "launch_error"), c.error)
			testing.expect_value(t, stored.rationale, c.gist)
		}
	}
}

// With recovery on none of the four problems projects a card while the hub or
// the coordinator has it; the same ticket escalated does.
@(test)
test_projector_recovery_on_hides_system_problems :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_recovery_hidden", in_memory = true)
	defer ph_close(&h)
	h.engine.recovery_tasks = true
	Case :: struct { id, block: string, visible: bool }
	for c in ([]Case{
		{"task_stuck", `{"kind":"human","reason":"oscillation","since_ms":1}`, false},
		{"task_spent", `{"kind":"human","reason":"budget_exhausted","since_ms":1}`, false},
		{"task_down", `{"kind":"agent_not_running","agent_id":"agt_x","reason":"Agent agt_x is not running","since_ms":1}`, false},
		{"task_wait", `{"kind":"recovery","ref":"task_r","cause":"oscillation","since_ms":1}`, false},
		{"task_up", `{"kind":"human","reason":"recovery_escalated","cause":"oscillation","escalation":"failed_again"}`, true},
		{"task_up2", `{"kind":"agent_not_running","agent_id":"agt_x","reason":"x","recovery_escalated":"coordinator_down"}`, true},
		{"task_q", PH_BLOCK, true},
	}) {
		task := ph_task(c.id, .In_Validation, ph_ago(0))
		task.blocked_on_json = c.block
		ph_save_task(t, &h, task)
		_, found := ph_card(t, &h, attention_task_card_id(task.task_id))
		testing.expectf(t, found == c.visible, "%s", c.id)
	}
	place := ph_task("task_place", .In_Progress, ph_ago(0))
	place.state = .Ready
	ph_save_task(t, &h, place)
	// (No fmt: it reads `}}` as one brace.)
	snapshot :: proc(reason: string) -> string {
		return strings.concatenate({`{"schema_version":1,"failures":[{"phase":"work","agent_id":"agt_w","bridge_id":"br_x","reason":"`, reason, `","message":"m","fingerprint":"fp","configuration":"cfg"}]}`}, context.temp_allocator)
	}
	_, _ = taskv2.save_facet_verbatim(&h.engine, place, 0, taskv2.FACET_PLACEMENT, snapshot("provider_ineligible"), taskv2.FACET_WRITER_HUB)
	projected, perr := project_task_card(&h.svc, PH_OWNER, place.task_id)
	testing.expect(t, projected, perr.message)
	_, found := ph_card(t, &h, attention_placement_card_id(place))
	testing.expect(t, !found, "no placement card")
	// An offline machine: quiet for two minutes, then one sentence and two buttons.
	_, _ = taskv2.save_facet_verbatim(&h.engine, place, 0, taskv2.FACET_PLACEMENT, snapshot("bridge_offline"), taskv2.FACET_WRITER_HUB)
	_, _ = project_task_card(&h.svc, PH_OWNER, place.task_id)
	_, found = ph_card(t, &h, attention_placement_card_id(place))
	testing.expect(t, !found, "brief outage")
	saved_old, old_err := iface.taskchain_save_facet(&h.tasks, domain.Task_Attempt_Facet{task_id = place.task_id, chain_id = PH_CHAIN, v = 1, owner_user_id = PH_OWNER, attempt_no = 0, kind = taskv2.FACET_PLACEMENT, body_json = snapshot("bridge_offline"), writer = taskv2.FACET_WRITER_HUB, written_at = "2026-10-01T00:00:00Z"})
	testing.expect(t, saved_old, old_err.message)
	_, _ = project_task_card(&h.svc, PH_OWNER, place.task_id)
	_, found = ph_card(t, &h, attention_placement_card_id(place))
	if !testing.expect(t, found, "a long outage is never hidden") do return
	result, _ := list_attention(&h.svc, ph_auth(), "all", "task", true, {light = true})
	defer delete(result.items)
	for item in result.items {
		if item.card.provider != CARD_PROVIDER_TASK_PLACEMENT do continue
		testing.expect(t, item.type == "fix" && item.hub_options && len(item.ask.options) == 2, "buttons")
		testing.expect_value(t, item.ask.gist[0], "Its machine is offline.")
	}
}
