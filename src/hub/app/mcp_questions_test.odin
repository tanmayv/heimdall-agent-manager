#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content "odin_test:hub/service/content"
import mcp "odin_test:hub/service/mcp"
import project "odin_test:hub/service/project"
import http "odin_test:hub/transport/http"
import vault "odin_test:lib/vault"

// N9: messages.read shows grouped questions, quick replies and action cards;
// messages.answer answers a question as the UI does and never decides a card.
@(test)
test_nmu9_question_cards_read_and_answer_hosted :: proc(t: ^testing.T) {
	mcp_task_test_fixture(t, #load("../../../tests/fixtures/mcp_questions_v2.json", string), false, questions = true)
}
@(test)
test_nmu9_question_cards_read_and_answer_device :: proc(t: ^testing.T) {
	mcp_task_test_fixture(t, #load("../../../tests/fixtures/mcp_questions_v2.json", string), false, message_device = true, questions = true)
}

@(private = "file")
Q_Fixture :: struct {t: ^testing.T, g: ^App_Graph, h: ^http.MCP_Control_Handlers, headers: []contracts.HTTP_Header, kr: ^vault.Vault_Keyring, owner: domain.User_ID}

@(private = "file")
q_seal :: proc(f: Q_Fixture, text: string) -> string {
	token, ok := vault.seal_string(text, f.kr, context.temp_allocator)
	testing.expect(f.t, ok)
	return token
}

@(private = "file")
q_message :: proc(f: Q_Fixture, id, type, body, metadata: string, second: int) {
	_, ok, err := iface.content_save_message(&f.g.repos.content, {
		message_id = id, conversation_id = "chat_q", owner_user_id = f.owner, direction = "agent_to_user",
		sender_agent_instance_id = "inst_q", body = body, artifact_ids_json = "[]", message_type = type, message_status = "complete",
		metadata_json = metadata, created_at = fmt.tprintf("2026-10-30T10:00:%02dZ", second),
	})
	testing.expectf(f.t, ok && err.code == .None, "seed %s: %s", id, err.message)
}

@(private = "file")
q_call :: proc(f: Q_Fixture, tool: string, args: json.Object) -> string {
	return mcp_task_test_call(f.h, f.headers, tool, args).body
}

@(private = "file")
q_record :: proc(out: json.Object, id: string) -> json.Object {
	rows, _ := out["records"].(json.Array)
	for row in rows {
		r, _ := row.(json.Object)
		if string(r["message_id"].(json.String) or_else "") == id do return r
	}
	return nil
}

@(private = "file")
q_str :: proc(o: json.Object, key: string) -> string {return string(o[key].(json.String) or_else "")}

mcp_questions_test :: proc(t: ^testing.T, g: ^App_Graph, h: ^http.MCP_Control_Handlers, headers: []contracts.HTTP_Header, view: mcp.Access_View, vector_text: string) {
	owner := domain.User_ID(view.owner);now := mcp_task_test_now(nil)
	g.repos.agents = sqlite.new_agent_repository(&g.sqlite_agents, &g.db)
	g.repos.bridges = sqlite.new_bridge_repository(&g.sqlite_bridges, &g.db)
	g.repos.content = sqlite.new_content_repository(&g.sqlite_content, &g.db)
	g.repos.cards = sqlite.new_card_repository(&g.sqlite_cards, &g.db)
	g.provider_repo = sqlite.new_provider_repository(&g.sqlite_providers, &g.db)
	g.agents.agents = &g.repos.agents;g.agents.bridges = &g.repos.bridges;g.agents.providers = &g.provider_repo;g.agents.clock = &g.clock;g.agents.ids = &g.ids;g.agents.taskchains = &g.repos.taskchains
	g.agents.bridge_runtime_registry = &g.bridge_runtime_registry
	defer project.bridge_runtime_registry_destroy(&g.bridge_runtime_registry)
	sink := MCP_Runtime_Test_Sink{g = g};defer mcp_runtime_test_sink_destroy(&sink)
	g.agents.bridge_command_sink = {ctx = &sink, send_runtime_command = mcp_runtime_test_send}
	g.agents.fixture_start_fact = app_fixture_process_fact
	g.content = content.new_content_service_with_runtime(&g.repos.content, &g.repos.agents, &g.repos.bridges, nil, &g.repos.taskchains, g.agents.bridge_command_sink, &g.clock, &g.ids)
	g.content.uow_factory = &g.uow_factory
	g.content.title_nudge_cooldown_seconds = 3600
	g.content_handlers = {content = &g.content, agents = &g.agents, event_bus = &g.event_bus}
	h.history = mcp_history_read;h.answer = mcp_answer_question
	_, _, _ = iface.agent_save(&g.repos.agents, {agent_id = "agt_q", owner_user_id = owner, name = "Synthetic coordinator", slug = "synthetic-coordinator", template_id = domain.TEMPLATE_EMPTY_ID, state = .Active})
	_, _, _ = iface.bridge_save_bridge(&g.repos.bridges, {bridge_id = "brg_q", owner_user_id = owner, label = "Synthetic", status = .Online})
	_, _, _ = project.bridge_runtime_registry_accept_live(&g.bridge_runtime_registry, "brg_q", false, "", view.owner)
	iface.bridge_provider_status_upsert(&g.provider_repo, {bridge_id = "brg_q", provider = "codex", state = "present"})
	iface.bridge_provider_setting_upsert(&g.provider_repo, {bridge_id = "brg_q", provider = "codex", enabled = true})
	entry, _, _ := iface.provider_catalog_get(&g.provider_repo, "codex")
	_, iok, _ := iface.agent_save_instance(&g.repos.agents, {agent_instance_id = "inst_q", owner_user_id = owner, agent_id = "agt_q", bridge_id = "brg_q", provider = "codex", model = entry.models[0].model_id, kind = "agent", runtime_status = "running", conversation_id = "chat_q", created_at = now, updated_at = now})
	_, cok, _ := iface.content_save_conversation(&g.repos.content, {conversation_id = "chat_q", owner_user_id = owner, agent_id = "agt_q", agent_instance_id = "inst_q", title = "Synthetic", created_at = now, updated_at = now, last_title_nudge_at = now})
	if !testing.expect(t, iok && cok) do return

	vector: struct {worker_keyring_hex: string, directory: struct {root_device_id: string}, now_ms: i64}
	json.unmarshal_string(vector_text, &vector, .JSON, context.temp_allocator)
	bytes := make([]byte, len(vector.worker_keyring_hex) / 2, context.temp_allocator)
	if !testing.expect(t, vault.hex_decode_into(bytes, vector.worker_keyring_hex)) do return
	kr, valid := vault.keyring_parse(bytes, view.owner);if !testing.expect(t, valid) do return
	defer vault.keyring_wipe(&kr)
	worker := MCP_Message_Test_Worker{kr = kr, device = vector.directory.root_device_id, owner = view.owner, resource = g.mcp_delegation.resource, now = vector.now_ms}
	if view.mode == "device" {h.bridge_ctx = &worker;h.bridge_transform = mcp_message_test_transform}
	f := Q_Fixture{t, g, h, headers, &kr, owner}

	// Seed: a card-only message, a quick reply, then the grouped question (latest).
	_, _, _ = iface.card_create(&g.repos.cards, {card_id = "crd_q", owner_user_id = owner, title = q_seal(f, "Approve the memory"), kind = "memory", status = "pending", operations_json = "[]", guard_json = "{}", source_refs_json = "[]", created_at = now, updated_at = now})
	_, _, _ = iface.user_save(&g.repos.users, {user_id = "usr_q_other", name = "Foreign", status = .Active})
	_, _, _ = iface.card_create(&g.repos.cards, {card_id = "crd_q_foreign", owner_user_id = "usr_q_other", title = "Foreign secret card", kind = "memory", status = "pending", operations_json = "[]", guard_json = "{}", source_refs_json = "[]", created_at = now, updated_at = now})
	// fmt escapes braces by doubling them.
	group := fmt.tprintf(`{{"multi_question":{{"version":1,"questions":[{{"id":"deploy","text":"%s","selection_mode":"single","options":[{{"id":"yes","label":"%s"}},{{"id":"no","label":"%s"}}]}},{{"id":"notes","text":"%s","selection_mode":"multiple","options":[{{"id":"none","label":"%s"}}]}}]}},"action_ids":["crd_q","crd_q_foreign"]}}`,
		q_seal(f, "Deploy now?"), q_seal(f, "Yes, deploy"), q_seal(f, "Not yet"), q_seal(f, "Anything else?"), q_seal(f, "Nothing"))
	q_message(f, "msg_cards", "text", q_seal(f, "Please approve the card"), `{"action_ids":["crd_q"]}`, 1)
	q_message(f, "msg_flat", "text", q_seal(f, "Ship?"), `{"options":["Ship it","Wait"]}`, 2)
	q_message(f, "msg_q1", "multi_question", q_seal(f, "Two questions"), group, 3)
	_, why := content.question_group_from_metadata(group)
	testing.expectf(t, why == "", "seeded group: %s", why)

	// messages.read: the questions, quick replies and cards, opened like the body.
	listed := mcp_skills_test_listed(t, h, headers)
	testing.expect(t, strings.contains(listed, `"messages.answer"`), "messages.answer is listed with mcp:messages:read and mcp:chains:message")
	testing.expect(t, mcp.scope_allows_tool("mcp:chains mcp:chains:message mcp:messages:read", mcp.MESSAGES_ANSWER_TOOL))
	testing.expect(t, !mcp.scope_allows_tool("mcp:chains mcp:messages:read", mcp.MESSAGES_ANSWER_TOOL) && !mcp.scope_allows_tool("mcp:chains mcp:chains:message", mcp.MESSAGES_ANSWER_TOOL))
	read_text := q_call(f, "messages.read", {"conversation_id" = json.String("chat_q")})
	testing.expectf(t, !strings.contains(read_text, "vault:v2:") && !strings.contains(read_text, "Foreign secret") && !strings.contains(read_text, `\"part\"`), "%s", read_text)
	read := mcp_task_test_output(t, mcp_task_test_call(h, headers, "messages.read", {"conversation_id" = json.String("chat_q")}));if read == nil do return
	testing.expect_value(t, len(read["records"].(json.Array) or_else nil), 3)
	q1 := q_record(read, "msg_q1");flat := q_record(read, "msg_flat");cards := q_record(read, "msg_cards")
	if !testing.expect(t, q1 != nil && flat != nil && cards != nil) do return
	testing.expect_value(t, q_str(q1, "question_status"), "open")
	testing.expect_value(t, q_str(q1, "body"), "Two questions")
	questions, _ := q1["questions"].(json.Array)
	if !testing.expect_value(t, len(questions), 2) do return
	deploy, _ := questions[0].(json.Object)
	testing.expect(t, q_str(deploy, "id") == "deploy" && q_str(deploy, "text") == "Deploy now?" && q_str(deploy, "selection_mode") == "single")
	options, _ := deploy["options"].(json.Array)
	if testing.expect_value(t, len(options), 2) {
		yes, _ := options[0].(json.Object)
		testing.expect(t, q_str(yes, "id") == "yes" && q_str(yes, "label") == "Yes, deploy")
	}
	attached, _ := q1["action_cards"].(json.Array)
	if testing.expect_value(t, len(attached), 1) {
		card, _ := attached[0].(json.Object)
		testing.expect(t, q_str(card, "card_id") == "crd_q" && q_str(card, "title") == "Approve the memory" && q_str(card, "status") == "pending" && (card["needs_ninjy_app"].(json.Boolean) or_else false))
	}
	testing.expect_value(t, q_str(flat, "question_status"), "stale")
	flat_options, _ := flat["options"].(json.Array)
	testing.expect(t, len(flat_options) == 2 && string(flat_options[0].(json.String) or_else "") == "Ship it")
	testing.expect(t, cards["question_status"] == nil && len(cards["action_cards"].(json.Array) or_else nil) == 1)

	// messages.answer refusals, before anything is stored.
	answer :: proc(request, message: string, answers: json.Array = nil, option: string = "") -> json.Object {
		args := json.Object{"request_id" = json.String(request), "conversation_id" = json.String("chat_q"), "message_id" = json.String(message)}
		if answers != nil do args["answers"] = answers
		if option != "" do args["option"] = json.String(option)
		return args
	}
	choice :: proc(question: string, options: ..string) -> json.Object {
		ids := make(json.Array, 0, len(options))
		for o in options do append(&ids, json.String(o))
		return json.Object{"question_id" = json.String(question), "option_ids" = ids}
	}
	written := json.Object{"question_id" = json.String("notes"), "custom_text" = json.String("Ship after lunch")}
	good := json.Array{choice("deploy", "yes"), written}
	for step in ([]struct {args: json.Object, want: string}{
		// An action card is decided only in the Ninjy app (no approval authority).
		{answer("r_cards", "msg_cards", option = "Approve"), "needs_ninjy_app"},
		{answer("r_stale", "msg_flat", option = "Ship it"), "question_stale"},
		{answer("r_kind", "msg_q1", option = "yes"), "question_invalid: this is a grouped question"},
		{answer("r_unknown", "msg_q1", json.Array{choice("deploy", "maybe"), written}), "question_invalid: unknown option id"},
		{answer("r_single", "msg_q1", json.Array{choice("deploy", "yes", "no"), written}), "question_invalid: single selection question accepts one option"},
		{answer("r_partial", "msg_q1", json.Array{choice("deploy", "yes")}), "question_invalid: answer every question"},
		{answer("r_missing", "msg_missing", good), "not_found"},
	}) {
		body := q_call(f, mcp.MESSAGES_ANSWER_TOOL, step.args)
		testing.expectf(t, strings.contains(body, step.want) && strings.contains(body, `"isError":true`), "want %s: %s", step.want, body)
	}
	testing.expect(t, strings.contains(mcp_task_test_call(h, headers, mcp.MESSAGES_ANSWER_TOOL, json.Object{"request_id" = json.String("r_both"), "conversation_id" = json.String("chat_q"), "message_id" = json.String("msg_q1"), "answers" = good, "option" = json.String("yes")}).body, "-32602"))
	stored, _, _ := iface.card_get(&g.repos.cards, "crd_q")
	testing.expect_value(t, stored.status, "pending")
	rows, _ := iface.content_list_messages(&g.repos.content, "chat_q", owner, 100, "")
	testing.expect_value(t, len(rows), 3)
	testing.expect(t, len(sink.commands) == 0)

	// The answer: stored as the UI stores it, sealed, and the agent is notified.
	first := mcp_task_test_output(t, mcp_task_test_call(h, headers, mcp.MESSAGES_ANSWER_TOOL, answer("answer_once", "msg_q1", good)));if first == nil do return
	answer_id := contracts.chat_question_answer_id("msg_q1")
	testing.expect(t, q_str(first, "answer_message_id") == answer_id && q_str(first, "message_id") == "msg_q1" && !(first["replayed"].(json.Boolean) or_else true))
	saved, found, _ := iface.content_get_message(&g.repos.content, answer_id)
	if !testing.expect(t, found) do return
	testing.expect(t, saved.direction == "user_to_agent" && saved.message_type == "multi_question_answer" && !strings.contains(saved.metadata_json, "Ship after lunch") && strings.contains(saved.metadata_json, `"custom_text":"vault:v2:`), saved.metadata_json)
	opened, status := vault.open(saved.body, &kr, context.temp_allocator)
	testing.expect(t, status == .Ok && opened == "deploy: yes\nnotes: Ship after lunch", opened)
	notified := len(sink.commands)
	testing.expect(t, notified >= 1 && strings.contains(sink.commands[0].body_json, "notify_agent_message"))
	// Same request: the stored result, replayed. Changed arguments: refused.
	again := mcp_task_test_output(t, mcp_task_test_call(h, headers, mcp.MESSAGES_ANSWER_TOOL, answer("answer_once", "msg_q1", good)));if again == nil do return
	testing.expect(t, q_str(again, "answer_message_id") == answer_id && (again["replayed"].(json.Boolean) or_else false) && len(sink.commands) == notified)
	testing.expect(t, strings.contains(q_call(f, mcp.MESSAGES_ANSWER_TOOL, answer("answer_once", "msg_q1", json.Array{choice("deploy", "no"), written})), "idempotency_conflict"))
	// Another request: already answered (question_answered), as in the UI.
	testing.expect(t, strings.contains(q_call(f, mcp.MESSAGES_ANSWER_TOOL, answer("answer_twice", "msg_q1", good)), "question_answered"))
	// An answer stored before its receipt (an unclear result) is found by its key.
	testing.expect(t, sqlite.exec(&g.db, "DELETE FROM mcp_mutation_receipts WHERE request_id='answer_once';"))
	recovered := mcp_task_test_output(t, mcp_task_test_call(h, headers, mcp.MESSAGES_ANSWER_TOOL, answer("answer_once", "msg_q1", good)));if recovered == nil do return
	testing.expect(t, q_str(recovered, "answer_message_id") == answer_id && (recovered["replayed"].(json.Boolean) or_else false) && len(sink.commands) == notified)
	after := mcp_task_test_output(t, mcp_task_test_call(h, headers, "messages.read", {"conversation_id" = json.String("chat_q"), "message_id" = json.String("msg_q1")}));if after == nil do return
	q1 = q_record(after, "msg_q1")
	testing.expect(t, q1 != nil && q_str(q1, "question_status") == "answered" && q_str(q1, "answer_message_id") == answer_id)

	// A quick reply: stale once a newer message arrives, answered by its label.
	q_message(f, "msg_flat2", "text", q_seal(f, "Ship now?"), `{"options":["Ship it","Wait"]}`, 10)
	q_message(f, "msg_after", "text", q_seal(f, "Never mind"), `{}`, 11)
	testing.expect(t, strings.contains(q_call(f, mcp.MESSAGES_ANSWER_TOOL, answer("flat_stale", "msg_flat2", option = "Wait")), "question_stale"))
	q_message(f, "msg_flat3", "text", q_seal(f, "Ship later?"), `{"options":["Ship it","Wait"]}`, 12)
	testing.expect(t, strings.contains(q_call(f, mcp.MESSAGES_ANSWER_TOOL, answer("flat_bad", "msg_flat3", option = "Maybe")), "question_invalid: unknown option"))
	reply := mcp_task_test_output(t, mcp_task_test_call(h, headers, mcp.MESSAGES_ANSWER_TOOL, answer("flat_once", "msg_flat3", option = "Wait")));if reply == nil do return
	flat_answer, flat_found, _ := iface.content_get_message(&g.repos.content, q_str(reply, "answer_message_id"))
	testing.expect(t, flat_found && strings.contains(flat_answer.metadata_json, `"option_id":"1"`))
	flat_opened, flat_status := vault.open(flat_answer.body, &kr, context.temp_allocator)
	testing.expect(t, flat_status == .Ok && flat_opened == "Wait")
	testing.expect(t, strings.contains(q_call(f, mcp.MESSAGES_ANSWER_TOOL, answer("flat_twice", "msg_flat3", option = "Ship it")), "question_answered"))
	if view.mode == "device" do testing.expect(t, worker.verified > 0)
}
