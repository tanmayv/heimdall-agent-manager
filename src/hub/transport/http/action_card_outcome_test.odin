package http

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content_service "odin_test:hub/service/content"
import jsonx "odin_test:lib/jsonx"

// Deciding an action card tells its agent the outcome in the same chat. That
// message must not close a question that waits there (REQ-Q7).
ACO_Fixture :: struct {
	using mq: MQ_HTTP_Fixture,
	cards_impl: sqlite.Card_Repo_SQLite,
	cards: iface.Card_Repository,
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	repos: iface.Repositories,
	factory: iface.Unit_Of_Work_Factory,
}

aco_open :: proc(t: ^testing.T, f: ^ACO_Fixture) {
	mq_http_open(t, &f.mq, "action_card_outcome")
	f.cards = sqlite.new_card_repository(&f.cards_impl, &f.base.conn)
	f.repos = {content = f.repo, agents = f.base.ag_repo}
	f.factory = sqlite.new_unit_of_work_factory(&f.factory_impl, &f.base.conn, &f.repos)
	f.svc.uow_factory = &f.factory
	f.handlers.agents = nil // the agent runs; nothing to start before a send
	f.svc.cards = &f.cards
}

// A card this agent sent in its chat (`chat send --actions`).
aco_card :: proc(t: ^testing.T, f: ^ACO_Fixture, id, status: string, owner := "", sender := "inst_mq", cid := "chat_mq") {
	owner := domain.User_ID(owner if owner != "" else f.base.owner_user_id)
	_, created, err := iface.card_create(&f.cards, {
		card_id = domain.Card_ID(id), owner_user_id = owner, title = "Approve", provider = "agent",
		source_refs_json = "[]", operations_json = "[]", guard_json = "{}", status = status,
		kind = domain.CARD_KIND_APPROVAL, created_at = "2026-10-22T09:00:00Z", updated_at = "2026-10-22T09:00:00Z",
	})
	testing.expectf(t, created, "card: %s", err.message)
	if sender == "" do return
	aco_row(t, f, fmt.tprintf("msg_%s", id), "agent_to_user", fmt.tprintf(`{{"action_ids":["%s"]}}`, id), sender, cid)
}

aco_row :: proc(t: ^testing.T, f: ^ACO_Fixture, id, direction, metadata: string, sender := "inst_mq", cid := "chat_mq") -> domain.Chat_Message {
	m, saved, err := iface.content_save_message(&f.repo, {
		message_id = id, conversation_id = cid, owner_user_id = domain.User_ID(f.base.owner_user_id),
		direction = direction, sender_agent_instance_id = sender, body = mq_http_seal("row"),
		metadata_json = metadata, created_at = "2026-10-22T10:00:00Z",
	})
	testing.expectf(t, saved, "row: %s", err.message)
	return m
}

aco_send :: proc(t: ^testing.T, f: ^ACO_Fixture, extra: string) -> domain.Chat_Message {
	raw := fmt.tprintf(`{{"body":"%s"%s}}`, mq_http_seal("outcome"), extra)
	response := send_chat_message_handler(&f.handlers, mq_http_req(f.base, "/api/v1/chats/chat_mq/messages", raw))
	testing.expectf(t, response.status == 201, "send: %s", response.body)
	m, _, _ := iface.content_get_message(&f.repo, jsonx.extract_string(response.body, "message_id", allocator = context.temp_allocator))
	return m
}

aco_decided :: proc(t: ^testing.T, f: ^ACO_Fixture, card: string) -> domain.Chat_Message {
	return aco_send(t, f, fmt.tprintf(`,"action_card_id":"%s"`, card))
}

@(test)
test_action_card_outcome_keeps_grouped_question :: proc(t: ^testing.T) {
	f: ACO_Fixture
	aco_open(t, &f)
	defer mq_http_base_close(f.base)
	for status, i in ([]string{domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_REJECTED, domain.CARD_STATUS_DISCARDED}) {
		aco_card(t, &f, fmt.tprintf("crd_%s", status), status)
		source := mq_http_source(t, &f.mq)
		before := sync.atomic_load(&f.notifications)
		outcome := aco_decided(t, &f, fmt.tprintf("crd_%s", status))
		testing.expect_value(t, outcome.message_type, "text")
		testing.expect_value(t, sync.atomic_load(&f.notifications), before + 1) // the agent is still woken
		list := list_chat_messages_handler(&f.handlers, mq_http_req(f.base, "/api/v1/chats/chat_mq/messages", ""))
		testing.expect(t, strings.contains(list.body, outcome.message_id), "the outcome stays visible")
		testing.expect(t, strings.contains(list.body, `"is_latest_message":true`), "the chat keeps its controls")
		answered := mq_http_answer(&f.mq, source.message_id, mq_http_submission(fmt.tprintf("request_%d", i)))
		testing.expectf(t, answered.status == 201, "%s: the question is still answerable: %s", status, answered.body)
	}
}

@(test)
test_action_card_outcome_keeps_single_choice :: proc(t: ^testing.T) {
	f: ACO_Fixture
	aco_open(t, &f)
	defer mq_http_base_close(f.base)
	aco_card(t, &f, "crd_done", domain.CARD_STATUS_ACCEPTED)
	source := aco_row(t, &f, "msg_quick", "agent_to_user", `{"options":["Staging"]}`)
	aco_decided(t, &f, "crd_done")
	testing.expect(t, content_service.message_is_latest_visible(&f.svc, source), "the chat keeps its choices")
	raw := fmt.tprintf(`{{"quick_reply":{{"option_id":"0","body":"%s"}}}}`, mq_http_seal("Staging"))
	answered := mq_http_answer(&f.mq, source.message_id, raw)
	testing.expectf(t, answered.status == 201, "the question is still answerable: %s", answered.body)
}

// Each of these is stored as an ordinary message, which replaces the question.
@(test)
test_action_card_outcome_is_not_client_controlled :: proc(t: ^testing.T) {
	f: ACO_Fixture
	aco_open(t, &f)
	defer mq_http_base_close(f.base)
	aco_card(t, &f, "crd_ok", domain.CARD_STATUS_ACCEPTED)
	aco_card(t, &f, "crd_open", domain.CARD_STATUS_PENDING)
	aco_card(t, &f, "crd_retired", domain.CARD_STATUS_RESOLVED)
	aco_card(t, &f, "crd_foreign", domain.CARD_STATUS_ACCEPTED, owner = "usr_other")
	aco_card(t, &f, "crd_other_agent", domain.CARD_STATUS_ACCEPTED, sender = "inst_other", cid = "chat_other")
	aco_card(t, &f, "crd_unsent", domain.CARD_STATUS_ACCEPTED, sender = "")
	refused := []string{
		``,
		`,"metadata":{"action_card_outcome":{"card_id":"crd_ok"}}`,
		`,"metadata_json":"{\"action_card_outcome\":{\"card_id\":\"crd_ok\"}}"`,
		`,"action_card_outcome":{"card_id":"crd_ok"}`,
		`,"metadata":{"action_card_id":"crd_ok"}`,
		`,"action_card_id":"crd_open"`,
		`,"action_card_id":"crd_retired"`,
		`,"action_card_id":"crd_foreign"`,
		`,"action_card_id":"crd_other_agent"`,
		`,"action_card_id":"crd_unsent"`,
		`,"action_card_id":"crd_missing"`,
	}
	for extra, i in refused {
		source := mq_http_source(t, &f.mq)
		m := aco_send(t, &f, extra)
		testing.expectf(t, !strings.contains(m.metadata_json, "action_card_outcome"), "%s: stored %s", extra, m.metadata_json)
		testing.expectf(t, mq_http_answer(&f.mq, source.message_id, mq_http_submission(fmt.tprintf("no_%d", i))).status == 409, "%s: the question expires", extra)
	}
	// One decision, one outcome: the card cannot cover a second message.
	source := mq_http_source(t, &f.mq)
	aco_decided(t, &f, "crd_ok")
	testing.expect(t, content_service.message_is_latest_visible(&f.svc, source), "the outcome keeps the question")
	again := aco_decided(t, &f, "crd_ok")
	testing.expect(t, !strings.contains(again.metadata_json, "action_card_outcome"), "a second message is ordinary")
	testing.expect(t, !content_service.message_is_latest_visible(&f.svc, source), "and expires the question")
}

@(test)
test_action_card_outcome_does_not_cover_other_messages :: proc(t: ^testing.T) {
	f: ACO_Fixture
	aco_open(t, &f)
	defer mq_http_base_close(f.base)
	aco_card(t, &f, "crd_a", domain.CARD_STATUS_ACCEPTED)
	old := mq_http_source(t, &f.mq)
	newer := mq_http_source(t, &f.mq)
	aco_decided(t, &f, "crd_a")
	testing.expect_value(t, mq_http_answer(&f.mq, old.message_id, mq_http_submission("old")).status, 409)
	testing.expect(t, content_service.message_is_latest_visible(&f.svc, newer), "the newer question wins")
	// An agent's own metadata never counts.
	aco_row(t, &f, "msg_agent_marker", "agent_to_user", `{"action_card_outcome":{"card_id":"crd_a"}}`)
	testing.expect_value(t, mq_http_answer(&f.mq, newer.message_id, mq_http_submission("newer")).status, 409)
	// Malformed stored metadata is an ordinary message.
	third := mq_http_source(t, &f.mq)
	aco_row(t, &f, "msg_bad", "user_to_agent", `{"action_card_outcome":`)
	testing.expect(t, !content_service.message_is_latest_visible(&f.svc, third), "bad metadata expires the question")
}
