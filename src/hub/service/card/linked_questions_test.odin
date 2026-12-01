package card

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import content "odin_test:hub/service/content"
import taskv2 "odin_test:hub/service/taskv2"
import vault "odin_test:lib/vault"

PHQ_ASK :: `{"v":1,"headline":"Which environment?","gist":["Choose the deployment target."],"options":[{"id":"stage","label":"Staging"}]}`
PHQ_NOW :: "2026-10-01T01:00:00Z"

phq_seal :: proc(text: string) -> string {
	key: [32]byte
	kr, _ := vault.keyring_from_single_key(string(PH_OWNER), {1,2,3,4,5,6,7,8}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	seal, _ := vault.seal(transmute([]byte)text, &kr, context.temp_allocator)
	return seal
}

phq_group :: proc() -> string {
	group := contracts.Multi_Question_Group{version = 1, questions = {{
		id = "target", text = phq_seal("Which environment?"), selection_mode = "single",
		options = {{id = "stage", label = phq_seal("Staging")}},
	}}}
	raw, _ := json.marshal(struct{multi_question: contracts.Multi_Question_Group}{group}, allocator = context.temp_allocator)
	return string(raw)
}

phq_inst :: proc(t: ^testing.T, h: ^Projector_Harness, instance: string) {
	_, saved, err := iface.agent_save_instance(&h.agents, {
		agent_instance_id = instance, agent_id = "agt_question", owner_user_id = PH_OWNER,
		chain_id = string(PH_CHAIN), bridge_id = "br_question", runtime_status = "idle",
	})
	testing.expectf(t, saved, "agent instance: %s", err.message)
}

phq_wire :: proc(h: ^Projector_Harness) {
	h.engine.uow_factory = &h.factory
	h.engine.question_content = &h.content
	h.engine.attention = &h.svc.attention_notifier
	h.svc.uow_factory = &h.factory
	h.content_svc.question_tasks = &h.engine
}

phq_auth :: proc(instance: string) -> contracts.Auth_Context {
	return {kind = .Instance_Token, user_id = string(PH_OWNER), agent_instance_id = instance}
}

phq_save_lease :: proc(t: ^testing.T, h: ^Projector_Harness, id, instance: string, task: domain.Task_ID) {
	now := platform.clock_now(&h.clock)
	_, ok, err := iface.taskchain_save_lease(&h.tasks, {
		lease_id = id, task_id = task, chain_id = PH_CHAIN, owner_user_id = PH_OWNER,
		holder_instance_id = instance, kind = domain.LEASE_KIND_WORK, attempt_no = 1,
		bridge_id = "br_question", granted_at = now, confirmed_at = now, last_beat_at = now,
		phase = domain.LEASE_PHASE_ACTIVE, delivery = domain.LEASE_DELIVERY_INLINE,
	})
	testing.expectf(t, ok, "save lease: %s", err.message)
}

phq_task :: proc(t: ^testing.T, h: ^Projector_Harness, id: string) -> domain.Task {
	task := ph_task(id, .In_Progress, PHQ_NOW)
	task.attempt_no = 1
	task.brief_json = `{"goal":"Choose the target","assignee":"agt_question"}`
	_, saved, err := iface.taskchain_save_task(&h.tasks, task)
	testing.expectf(t, saved, "seed task: %s", err.message)
	_, event_ok, event_err := taskv2.append_event(&h.tasks, &h.clock, task, taskv2.actor_from_auth(ph_auth()), taskv2.EV_MIGRATED, `{"from_status":"in_progress","state":"in_progress","published":true,"attempt_no":1}`)
	testing.expectf(t, event_ok, "seed task event: %s", event_err.message)
	return task
}

phq_source :: proc(t: ^testing.T, h: ^Projector_Harness, id, instance, cid: string, owner := PH_OWNER) -> domain.Chat_Message {
	msg, ok, err := content.save_message(&h.content_svc, {
		message_id = id, owner_user_id = owner, conversation_id = cid, sender_agent_instance_id = instance,
		direction = "agent_to_user", body = phq_seal("Which environment?"), message_type = "multi_question",
		metadata_json = phq_group(), created_at = PHQ_NOW,
	})
	testing.expectf(t, ok, "project source: %s", err.message)
	return msg
}

phq_block :: proc(h: ^Projector_Harness, instance, source: string) -> (domain.Task, bool, domain.Domain_Error) {
	return taskv2.lease_block(&h.engine, phq_auth(instance), {
		waiting_on_json = `{"kind":"user","reason":"Choose a target"}`, user_ask_json = PHQ_ASK, source_message_id = source,
	})
}

phq_submission :: proc() -> contracts.Multi_Question_Submission {
	options := make([]string, 1, context.temp_allocator)
	options[0] = "stage"
	answers := make([]contracts.Multi_Question_Answer, 1, context.temp_allocator)
	answers[0] = {question_id = "target", option_ids = options}
	return {version = 1, idempotency_key = "target-1", body = phq_seal("Staging"), answers = answers}
}

@(test)
test_linked_question_one_card_sealed_answer_and_claim_fetch :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "linked_question_success", in_memory = true)
	defer ph_close(&h)
	phq_wire(&h)
	phq_inst(t, &h, "inst_q")
	phq_inst(t, &h, "inst_q_later")
	ph_conversation(t, &h, "chat_q", "inst_q")
	task := phq_task(t, &h, "task_q")
	phq_save_lease(t, &h, "lease_q", "inst_q", task.task_id)
	source := phq_source(t, &h, "msg_q", "inst_q", "chat_q")
	standalone, ok := ph_card(t, &h, attention_message_card_id("inst_q"))
	if !testing.expect(t, ok && standalone.status == domain.CARD_STATUS_PENDING, "grouped question appears before blocking") do return

	blocked, blocked_ok, block_err := phq_block(&h, "inst_q", source.message_id)
	if !testing.expectf(t, blocked_ok, "bind block: %s", block_err.message) do return
	list, list_err := list_attention(&h.svc, ph_auth(), "all", "", true)
	if !testing.expectf(t, list_err.code == .None && len(list.items) == 1, "one card: %s / %d", list_err.message, len(list.items)) do return
	item := list.items[0]
	testing.expect_value(t, item.card.card_id, attention_task_card_id(task.task_id))
	testing.expect(t, item.type == "answer" && item.question_group != nil, "linked card has grouped controls")
	if item.question_group != nil {
		testing.expect(t, domain.is_vault_armored(item.question_group.questions[0].options[0].label), "option label still sealed")
	}
	_, marked, _ := content.mark_read(&h.content_svc, ph_auth(), source.conversation_id)
	testing.expect(t, marked, "mark conversation read")
	_, blocked_direct, direct_err := taskv2.task_answer(&h.engine, blocked, taskv2.actor_from_auth(ph_auth()), "bypass")
	testing.expect(t, !blocked_direct && direct_err.code == .Conflict, "direct task answer cannot bypass fresh linked controls")
	sub := phq_submission()
	raw, _ := json.marshal(sub, allocator = context.temp_allocator)
	decision := Card_Decision{expected_message_id = source.message_id, question_answer_json = string(raw)}
	_, answered, answer_err := accept_card(&h.svc, ph_auth(), item.card.card_id, decision)
	if !testing.expectf(t, answered, "card answer: %s", answer_err.message) do return
	_, again, retry_err := accept_card(&h.svc, ph_auth(), item.card.card_id, decision)
	testing.expectf(t, again, "same idempotency key replays safely: %s", retry_err.message)
	after, _, _ := iface.taskchain_get_task(&h.tasks, task.task_id)
	testing.expect(t, after.blocked_on_json == "", "chat answer cleared the exact block")
	evs, _ := iface.taskchain_list_events_by_task(&h.tasks, task.task_id, PH_OWNER)
	answers := 0
	for ev in evs {
		if ev.kind != taskv2.EV_ANSWERED do continue
		answers += 1
		testing.expect(t, strings.contains(ev.payload_json, `"answer_message_id"`) && !strings.contains(ev.payload_json, sub.body), "task stores only the answer reference")
	}
	testing.expect_value(t, answers, 1)
	_, accessible, auth_err := taskv2.fetch_linked_question_answer(&h.engine, phq_auth("inst_q_later"), after)
	testing.expect(t, !accessible && auth_err.code == .Forbidden, "same-owner nonholder cannot read sealed answer")
	if lease, held, _ := iface.taskchain_get_lease_by_holder(&h.tasks, "inst_q"); held {
		_, _ = iface.taskchain_delete_lease(&h.tasks, lease.lease_id)
	}
	phq_save_lease(t, &h, "lease_q_later", "inst_q_later", task.task_id)
	got, fetched, fetch_err := taskv2.fetch_linked_question_answer(&h.engine, phq_auth("inst_q_later"), after)
	testing.expectf(t, fetched && strings.contains(got, sub.body), "later holder retrieves sealed answer: %s", fetch_err.message)
	_, old_fetch, _ := taskv2.fetch_linked_question_answer(&h.engine, phq_auth("inst_q"), after)
	testing.expect(t, !old_fetch, "old holder loses fetch access")
}

@(test)
test_linked_question_rejects_foreign_and_falls_back_on_supersession :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "linked_question_fallback", in_memory = true)
	defer ph_close(&h)
	phq_wire(&h)
	phq_inst(t, &h, "inst_q")
	ph_conversation(t, &h, "chat_q", "inst_q")
	task := phq_task(t, &h, "task_q")
	phq_save_lease(t, &h, "lease_q", "inst_q", task.task_id)
	// A different-owner message fails even if the sender ID is the same.
	foreign_chat, saved, _ := iface.content_save_conversation(&h.content, {
		conversation_id = "chat_foreign", owner_user_id = "other_owner", agent_instance_id = "inst_foreign", created_at = PHQ_NOW, updated_at = PHQ_NOW,
	})
	testing.expect(t, saved, "seed foreign conversation")
	foreign_msg := phq_source(t, &h, "msg_foreign", "inst_q", foreign_chat.conversation_id, "other_owner")
	_, bound, err := phq_block(&h, "inst_q", foreign_msg.message_id)
	testing.expect(t, !bound && err.code == .Not_Found, "foreign owner refused")
	wrong := phq_source(t, &h, "msg_wrong_instance", "inst_other", "chat_q")
	_, bound, err = phq_block(&h, "inst_q", wrong.message_id)
	testing.expect(t, !bound && err.code == .Not_Found, "wrong sender instance refused")
	source := phq_source(t, &h, "msg_q", "inst_q", "chat_q")
	blocked, ok, berr := phq_block(&h, "inst_q", source.message_id)
	if !testing.expectf(t, ok, "bind exact source: %s", berr.message) do return
	cid := attention_task_card_id(task.task_id)
	ph_message(t, &h, "msg_q_newer", "chat_q", "inst_q", "agent_to_user", PHQ_NOW, "{}")
	list, _ := list_attention(&h.svc, ph_auth(), "all", "", true)
	if !testing.expect_value(t, len(list.items), 1) do return
	item := list.items[0]
	testing.expect_value(t, item.card.card_id, cid)
	testing.expect(t, item.question_group == nil && len(item.ask.options) == 1, "same card falls back to the native exact block")
	_, _, stale_chat := content.answer_questions(&h.content_svc, ph_auth(), "chat_q", source.message_id, phq_submission())
	testing.expect_value(t, stale_chat.code, domain.Error_Code.Question_Stale)
	_, _, stale_opt := accept_card(&h.svc, ph_auth(), cid, Card_Decision{option_id = "stage", expected_block = "other-block"})
	testing.expect_value(t, stale_opt.code, domain.Error_Code.Conflict)
	_, _, invalid_opt := accept_card(&h.svc, ph_auth(), cid, Card_Decision{option_id = "unknown", expected_block = attention_block_id(blocked.blocked_on_json)})
	testing.expect_value(t, invalid_opt.code, domain.Error_Code.Validation_Failed)
	_, answered, aerr := accept_card(&h.svc, ph_auth(), cid, Card_Decision{option_id = "stage", expected_block = attention_block_id(blocked.blocked_on_json)})
	testing.expectf(t, answered, "block option selected by ID: %s", aerr.message)
}

@(test)
test_linked_question_clear_first_retires_controls_and_refuses_late_answer :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "linked_question_cleared", in_memory = true)
	defer ph_close(&h)
	phq_wire(&h)
	phq_inst(t, &h, "inst_q")
	ph_conversation(t, &h, "chat_q", "inst_q")
	task := phq_task(t, &h, "task_q")
	phq_save_lease(t, &h, "lease_q", "inst_q", task.task_id)
	source := phq_source(t, &h, "msg_q", "inst_q", "chat_q")
	_, ok, berr := phq_block(&h, "inst_q", source.message_id)
	if !testing.expectf(t, ok, "bind exact source: %s", berr.message) do return
	_, cancelled, cerr := taskv2.task_cancel(&h.engine, task, taskv2.actor_from_auth(ph_auth()), {reason = "no longer needed", request_id = "cancel-question"})
	if !testing.expectf(t, cancelled, "cancel linked task: %s", cerr.message) do return
	testing.expect(t, !content.message_is_latest_visible(&h.content_svc, source), "cancel retires controls even when there is no newer chat row")
	_, inserted, err := content.answer_questions(&h.content_svc, ph_auth(), "chat_q", source.message_id, phq_submission())
	testing.expect(t, !inserted && err.code == .Question_Stale, "late grouped answer conflicts")
	_, found, _ := iface.content_get_message(&h.content, content.question_answer_id(source.message_id))
	testing.expect(t, !found, "no orphaned chat answer")
}

@(test)
test_attention_lists_approval_cards_with_existing_guards :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "linked_question_approvals", in_memory = true)
	defer ph_close(&h)
	curator, c_ok, _ := create_card(&h.svc, ph_auth(), {title = "Approve workspace changes", provider = domain.CARD_PROVIDER_CURATOR_LLM})
	testing.expect(t, c_ok, "curator card created")
	agent, a_ok, _ := create_card(&h.svc, ph_auth(), {
		title = "Approve project changes", provider = "agent",
		guard_json = `{"task_id":"task_missing","expected_status":"in_review"}`,
	})
	testing.expect(t, a_ok, "agent card created")
	list, err := list_attention(&h.svc, ph_auth(), "all", "approval", true)
	testing.expect(t, err.code == .None && len(list.items) == 2 && list.counts.approval == 2, "both approval cards appear")
	for item in list.items do testing.expect_value(t, item.type, "approve")
	_, accepted, guard_err := accept_card(&h.svc, ph_auth(), agent.card_id)
	testing.expect(t, !accepted && guard_err.code == .Conflict, "action guard still blocks stale operation")
	_, accepted, guard_err = accept_card(&h.svc, ph_auth(), curator.card_id)
	testing.expect(t, accepted && guard_err.code == .None, "normal approval still works")
}

@(test)
test_linked_question_atomic_rollback_after_chat_insert :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "linked_question_atomicity", in_memory = true)
	defer ph_close(&h)
	phq_wire(&h)
	phq_inst(t, &h, "inst_q")
	ph_conversation(t, &h, "chat_q", "inst_q")
	task := phq_task(t, &h, "task_q")
	phq_save_lease(t, &h, "lease_q", "inst_q", task.task_id)
	source := phq_source(t, &h, "msg_q", "inst_q", "chat_q")
	_, ok, berr := phq_block(&h, "inst_q", source.message_id)
	if !testing.expectf(t, ok, "bind exact source: %s", berr.message) do return
	trigger := `CREATE TRIGGER reject_test_answer BEFORE INSERT ON task_events WHEN new.kind = 'answered'
		BEGIN SELECT RAISE(ABORT, 'test: task answer write unavailable'); END;`
	if !testing.expect(t, sqlite.exec(&h.conn, trigger), "inject failure specifically after the chat write") do return
	sub := phq_submission()
	_, inserted, err := content.answer_questions(&h.content_svc, ph_auth(), "chat_q", source.message_id, sub)
	testing.expect(t, !inserted && err.code != .None, "task failure is reported")
	_, found, _ := iface.content_get_message(&h.content, content.question_answer_id(source.message_id))
	testing.expect(t, !found && content.message_is_latest_visible(&h.content_svc, source), "rolled back chat answer, so controls remain eligible")
	row, _, _ := iface.taskchain_get_task(&h.tasks, task.task_id)
	testing.expect(t, taskv2.block_matches_question(row, source.message_id), "exact block remains")
	if !testing.expect(t, sqlite.exec(&h.conn, "DROP TRIGGER reject_test_answer;"), "restore task writes") do return
	_, inserted, err = content.answer_questions(&h.content_svc, ph_auth(), "chat_q", source.message_id, sub)
	testing.expectf(t, inserted, "same request can retry after rollback: %s", err.message)
}

@(test)
test_linked_quick_reply_reuses_sealed_chat_answer :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "linked_quick_reply", in_memory = true)
	defer ph_close(&h)
	phq_wire(&h)
	phq_inst(t, &h, "inst_q")
	ph_conversation(t, &h, "chat_q", "inst_q")
	task := phq_task(t, &h, "task_q")
	phq_save_lease(t, &h, "lease_q", "inst_q", task.task_id)
	id := "msg_q"
	label := phq_seal("Staging")
	raw, _ := json.marshal(struct{options: []string}{{label}}, allocator = context.temp_allocator)
	ph_message(t, &h, id, "chat_q", "inst_q", "agent_to_user", PHQ_NOW, string(raw))
	_, ok, berr := phq_block(&h, "inst_q", id)
	if !testing.expectf(t, ok, "bind exact source: %s", berr.message) do return
	page, _ := list_attention(&h.svc, ph_auth(), "all", "", true)
	if !testing.expect_value(t, len(page.items), 1) do return
	options := page.items[0].question_options
	testing.expect(t, len(options) == 1 && options[0].id == "0" && options[0].label == label, "stable ID with opaque label")
	_, inserted, inerr := content.answer_flat_question(&h.content_svc, ph_auth(), "chat_q", id, "0", "Staging")
	testing.expect(t, !inserted && inerr.code == .Question_Invalid, "plaintext never persists")
	_, inserted, inerr = content.answer_flat_question(&h.content_svc, ph_auth(), "chat_q", id, "99", label)
	testing.expect(t, !inserted && inerr.code == .Question_Invalid, "unrecognized option is refused")
	answer: domain.Chat_Message
	answer, inserted, inerr = content.answer_flat_question(&h.content_svc, ph_auth(), "chat_q", id, "0", label)
	testing.expect(t, inserted && inerr.code == .None && answer.body == label, "chat answer stayed sealed")
	row, _, _ := iface.taskchain_get_task(&h.tasks, task.task_id)
	testing.expect(t, row.blocked_on_json == "", "chat quick reply settles the linked block")
}

phq_open_link :: proc(t: ^testing.T, h: ^Projector_Harness) -> (domain.Task, domain.Chat_Message, bool) {
	ph_open(t, h, "linked_question_state", in_memory = true)
	phq_wire(h)
	phq_inst(t, h, "inst_q")
	ph_conversation(t, h, "chat_q", "inst_q")
	task := phq_task(t, h, "task_q")
	phq_save_lease(t, h, "lease_q", "inst_q", task.task_id)
	source := phq_source(t, h, "msg_q", "inst_q", "chat_q")
	blocked, ok, err := phq_block(h, "inst_q", source.message_id)
	return blocked, source, testing.expectf(t, ok, "bind exact source: %s", err.message)
}

@(test)
test_linked_question_dismissal_survives_fallback_but_not_new_block :: proc(t: ^testing.T) {
	h: Projector_Harness
	task, source, ok := phq_open_link(t, &h)
	defer ph_close(&h)
	if !ok do return
	id := attention_task_card_id(task.task_id)
	old, found := ph_card(t, &h, id)
	if !testing.expect(t, found, "linked card exists") do return
	_, discarded, derr := discard_card(&h.svc, ph_auth(), id)
	if !testing.expect(t, discarded, derr.message) do return
	raw, _ := json.marshal(phq_submission(), allocator = context.temp_allocator)
	_, answered, aerr := accept_card(&h.svc, ph_auth(), id, {expected_message_id = source.message_id, question_answer_json = string(raw)})
	testing.expect(t, !answered && aerr.code == .Question_Stale, "discarded card refuses a chat answer")
	page, _ := list_attention(&h.svc, ph_auth(), "all", "", true)
	testing.expect_value(t, len(page.items), 0)
	ph_message(t, &h, "msg_newer", "chat_q", "inst_q", "agent_to_user", PHQ_NOW, "{}")
	fallback, _ := ph_card(t, &h, id)
	testing.expect_value(t, fallback.status, domain.CARD_STATUS_DISCARDED)
	testing.expect(t, fallback.source_marker == old.source_marker && attention_json_field(fallback.action_refs_json, "message_id") == "", "same block, native controls, same dismissal")

	next := task
	next.blocked_on_json = `{"kind":"user","reason":"Choose a different target","since_ms":2}`
	ph_save_task(t, &h, next)
	reopened, _ := ph_card(t, &h, id)
	testing.expect(t, reopened.status == domain.CARD_STATUS_PENDING && reopened.source_marker != old.source_marker, "a genuinely new block reopens the card")
	res, accepted, err := mark_card_accepted(&h.svc, old)
	testing.expect(t, accepted && err.code == .None && res.status == domain.CARD_STATUS_PENDING && res.source_marker == reopened.source_marker, "late accept of old block leaves replacement pending")
}

@(test)
test_coordinator_unblock_retires_linked_question :: proc(t: ^testing.T) {
	h: Projector_Harness
	task, source, ok := phq_open_link(t, &h)
	defer ph_close(&h)
	if !ok do return
	phq_inst(t, &h, "inst_coord")
	chain, found, _ := iface.taskchain_get_chain(&h.tasks, task.chain_id)
	if !testing.expect(t, found, "find the owning chain") do return
	chain.coordinator_agent_instance_id = "inst_coord"
	_, saved, serr := iface.taskchain_save_chain(&h.tasks, chain)
	if !testing.expect(t, saved, serr.message) do return
	after, cleared, cerr := taskv2.task_answer(&h.engine, task, {kind = taskv2.ACTOR_COORDINATOR, id = "inst_coord"}, "Proceed with staging")
	if !testing.expect(t, cleared && after.blocked_on_json == "", cerr.message) do return
	testing.expect(t, !content.message_is_latest_visible(&h.content_svc, source), "the still-latest chat row is no longer eligible")
	_, inserted, aerr := content.answer_questions(&h.content_svc, ph_auth(), source.conversation_id, source.message_id, phq_submission())
	testing.expect(t, !inserted && aerr.code == .Question_Stale, "late chat answer conflicts after coordinator unblock")
}

// An action card of inst_q that the user decided, with its outcome told in the chat.
phq_decide_action_card :: proc(t: ^testing.T, h: ^Projector_Harness, approve: bool) -> bool {
	agents := agent.Agent_Service{agents = &h.agents}
	h.svc.agents = &agents
	defer h.svc.agents = nil
	h.content_svc.cards = &h.cards
	card, created, err := create_card(&h.svc, phq_auth("inst_q"), {title = "Approve the change", provider = "agent"})
	if !testing.expectf(t, created, "action card: %s", err.message) do return false
	decided: bool
	if approve do _, decided, err = accept_card(&h.svc, ph_auth(), card.card_id)
	else do _, decided, err = reject_card(&h.svc, ph_auth(), card.card_id)
	if !testing.expectf(t, decided, "decide: %s", err.message) do return false
	_, sent, send_err := content.send_message(&h.content_svc, ph_auth(), "chat_q", {body = phq_seal("outcome"), action_card_id = string(card.card_id)})
	return testing.expectf(t, sent, "outcome: %s", send_err.message)
}

@(test)
test_action_card_outcome_keeps_the_deck_question :: proc(t: ^testing.T) {
	for approve in ([]bool{true, false}) {
		for grouped in ([]bool{true, false}) {
			h: Projector_Harness
			ph_open(t, &h, "outcome_deck", in_memory = true)
			defer ph_close(&h)
			phq_wire(&h)
			phq_inst(t, &h, "inst_q")
			ph_conversation(t, &h, "chat_q", "inst_q")
			label := phq_seal("Staging")
			if grouped {
				phq_source(t, &h, "msg_q", "inst_q", "chat_q")
			} else {
				raw, _ := json.marshal(struct{options: []string}{{label}}, allocator = context.temp_allocator)
				ph_message(t, &h, "msg_q", "chat_q", "inst_q", "agent_to_user", PHQ_NOW, string(raw))
			}
			if !phq_decide_action_card(t, &h, approve) do return
			card, found := ph_card(t, &h, attention_message_card_id("inst_q"))
			testing.expect(t, found && card.status == domain.CARD_STATUS_PENDING, "the deck keeps the question")
			reconcile_attention(&h.svc)
			card, _ = ph_card(t, &h, attention_message_card_id("inst_q"))
			testing.expect_value(t, card.status, domain.CARD_STATUS_PENDING)
			if grouped {
				raw, _ := json.marshal(phq_submission(), allocator = context.temp_allocator)
				_, answered, err := accept_card(&h.svc, ph_auth(), card.card_id, {expected_message_id = "msg_q", question_answer_json = string(raw)})
				testing.expectf(t, answered, "answered in the deck: %s", err.message)
			} else {
				_, answered, err := accept_card(&h.svc, ph_auth(), card.card_id, {expected_message_id = "msg_q", option_id = "0", note = label})
				testing.expectf(t, answered, "answered in the deck: %s", err.message)
			}
		}
	}
}

@(test)
test_action_card_outcome_keeps_a_linked_question_which_settles_once :: proc(t: ^testing.T) {
	h: Projector_Harness
	task, source, ok := phq_open_link(t, &h)
	defer ph_close(&h)
	if !ok || !phq_decide_action_card(t, &h, true) do return
	card, found := ph_card(t, &h, attention_task_card_id(task.task_id))
	testing.expect(t, found && card.status == domain.CARD_STATUS_PENDING && attention_json_field(card.action_refs_json, "message_id") == source.message_id, "the ticket card keeps the chat controls")
	for attempt in 0..<2 {
		_, inserted, err := content.answer_questions(&h.content_svc, ph_auth(), "chat_q", source.message_id, phq_submission())
		testing.expectf(t, err.code == .None && inserted == (attempt == 0), "answer %d: %s", attempt, err.message)
	}
	row, _, _ := iface.taskchain_get_task(&h.tasks, task.task_id)
	testing.expect(t, row.blocked_on_json == "", "the answer settles the ticket")
	events, _ := iface.taskchain_list_events_by_task(&h.tasks, task.task_id, PH_OWNER)
	answers := 0
	for event in events do if event.kind == taskv2.EV_ANSWERED do answers += 1
	testing.expect_value(t, answers, 1)
}
