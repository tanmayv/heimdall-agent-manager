package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import card_service "odin_test:hub/service/card"

// Golden wire contract for the attention API, one item per provider. The UI
// builds on these exact shapes; ciphertext must pass through byte-for-byte.

@(test)
test_attention_item_json_task_golden :: proc(t: ^testing.T) {
	item := card_service.Attention_Item{
		card = domain.Card{
			card_id = "crd_task_task_1", kind = "task", provider = "task_validation", status = "pending",
			attention_since = "2026-10-01T02:00:00Z", title = "vault:v2:abc==", rationale = "Waiting on your review",
			operations_json = `[{"op":"task.vote","label":"Approve","args":{"task_id":"task_1","result":"lgtm"}}]`,
			details_json = `{"priority":"p1","status":"in_validation","bridge_id":"brg_1","assignee_name":"soloist #1","excerpt":null}`,
			action_refs_json = `{"chain_id":"chain_1","task_id":"task_1"}`,
		},
		reason = "awaiting_review", urgency = "warn", primary_op = "task.vote",
		ctx = card_service.Attention_Item_Context{chain_title = "vault:v2:chain==", agent_name = "soloist #1"},
	}
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item)
	testing.expect_value(t, strings.to_string(b), `{"card_id":"crd_task_task_1","kind":"task","provider":"task_validation","reason":"awaiting_review","urgency":"warn","status":"pending","snoozed":false,"snooze_until":"","attention_since":"2026-10-01T02:00:00Z","title":"vault:v2:abc==","rationale":"Waiting on your review","primary_op":"task.vote","operations":[{"op":"task.vote","label":"Approve","args":{"task_id":"task_1","result":"lgtm"}}],"details":{"priority":"p1","status":"in_validation","bridge_id":"brg_1","assignee_name":"soloist #1","excerpt":null},"action_refs":{"chain_id":"chain_1","task_id":"task_1"},"context":{"chain_title":"vault:v2:chain==","agent_name":"soloist #1","project_name":""}}`)
}

@(test)
test_attention_item_json_message_golden :: proc(t: ^testing.T) {
	item := card_service.Attention_Item{
		card = domain.Card{
			card_id = "crd_msg_inst_1", kind = "message", provider = "message_options", status = "pending",
			attention_since = "2026-10-01T01:05:00Z", title = "vault:v2:q==", rationale = "Waiting on your reply",
			operations_json = "[]",
			details_json = `{"excerpt":{"author_name":"soloist #1","body":"vault:v2:q==","at":"2026-10-01T01:05:00Z"},"options":["Yes","No"],"other_unread":2}`,
			action_refs_json = `{"conversation_id":"chat_1","agent_instance_id":"inst_1","message_id":"msg_1"}`,
		},
		reason = "question", urgency = "info",
		ctx = card_service.Attention_Item_Context{chain_title = "", agent_name = "soloist #1"},
	}
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item)
	testing.expect_value(t, strings.to_string(b), `{"card_id":"crd_msg_inst_1","kind":"message","provider":"message_options","reason":"question","urgency":"info","status":"pending","snoozed":false,"snooze_until":"","attention_since":"2026-10-01T01:05:00Z","title":"vault:v2:q==","rationale":"Waiting on your reply","primary_op":null,"operations":[],"details":{"excerpt":{"author_name":"soloist #1","body":"vault:v2:q==","at":"2026-10-01T01:05:00Z"},"options":["Yes","No"],"other_unread":2},"action_refs":{"conversation_id":"chat_1","agent_instance_id":"inst_1","message_id":"msg_1"},"context":{"chain_title":"","agent_name":"soloist #1","project_name":""}}`)
}

@(test)
test_attention_counts_json_golden :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	write_attention_counts_json(&b, iface.Attention_Counts{message = 1, task = 2, memory = 3, approval = 2, older = 4, snoozed = 5})
	testing.expect_value(t, strings.to_string(b), `{"total":8,"older":4,"message":1,"task":2,"memory":3,"approval":2,"snoozed":5,"agent_blocker":0}`)
}

@(test)
test_attention_item_json_memory_golden :: proc(t: ^testing.T) {
	item := card_service.Attention_Item{
		card = domain.Card{
			card_id = "crd_mem_mem_1", kind = "memory", provider = "memory_proposal", status = "pending",
			attention_since = "2026-10-01T03:00:00Z", title = "vault:v2:t==", rationale = "Waiting on your approval",
			operations_json = `[{"op":"memory.approve","label":"Approve","args":{"memory_id":"mem_1"}}]`,
			details_json = `{"type":"fact","title":"vault:v2:t==","description":"","body":"vault:v2:b==","expires_at":"2026-10-02T03:00:00Z","proposer_name":"soloist #21","agent_ids":["agt_1"],"project_ids":[],"bridge_ids":[],"template_ids":[]}`,
			action_refs_json = `{"memory_id":"mem_1","agent_instance_id":"inst_1","chain_id":"chain_1"}`,
		},
		reason = "memory_proposal", urgency = "info", primary_op = "memory.approve",
		ctx = card_service.Attention_Item_Context{chain_title = "vault:v2:c==", agent_name = "soloist #21", has_scope = true, scope_agents = []string{"codex-reviewer"}, scope_projects = []string{"vault:v2:p=="}},
	}
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item)
	testing.expect_value(t, strings.to_string(b), `{"card_id":"crd_mem_mem_1","kind":"memory","provider":"memory_proposal","reason":"memory_proposal","urgency":"info","status":"pending","snoozed":false,"snooze_until":"","attention_since":"2026-10-01T03:00:00Z","title":"vault:v2:t==","rationale":"Waiting on your approval","primary_op":"memory.approve","operations":[{"op":"memory.approve","label":"Approve","args":{"memory_id":"mem_1"}}],"details":{"type":"fact","title":"vault:v2:t==","description":"","body":"vault:v2:b==","expires_at":"2026-10-02T03:00:00Z","proposer_name":"soloist #21","agent_ids":["agt_1"],"project_ids":[],"bridge_ids":[],"template_ids":[]},"action_refs":{"memory_id":"mem_1","agent_instance_id":"inst_1","chain_id":"chain_1"},"context":{"chain_title":"vault:v2:c==","agent_name":"soloist #21","project_name":"","scope":{"agents":["codex-reviewer"],"projects":["vault:v2:p=="],"bridges":[],"templates":[]}}}`)
}

@(test)
test_attention_item_json_snoozed_golden :: proc(t: ^testing.T) {
	item := card_service.Attention_Item{
		card = domain.Card{
			card_id = "crd_task_task_2", kind = "task", provider = "task_validation", status = "snoozed", snooze_until = "2026-10-02T09:00:00Z",
			attention_since = "2026-10-01T02:00:00Z", title = "t", rationale = "r", operations_json = "[]", details_json = "{}", action_refs_json = "{}",
		},
		reason = "awaiting_review", urgency = "warn", snoozed = true,
	}
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item)
	testing.expect_value(t, strings.to_string(b), `{"card_id":"crd_task_task_2","kind":"task","provider":"task_validation","reason":"awaiting_review","urgency":"warn","status":"snoozed","snoozed":true,"snooze_until":"2026-10-02T09:00:00Z","attention_since":"2026-10-01T02:00:00Z","title":"t","rationale":"r","primary_op":null,"operations":[],"details":{},"action_refs":{},"context":{"chain_title":"","agent_name":"","project_name":""}}`)
}

@(test)
test_attention_light_wire_keeps_actions_without_legacy_or_plan_text :: proc(t: ^testing.T) {
	item := card_service.Attention_Item{
		type = "approve",
		sealed_title = "vault:v2:0123456789abcdef:e1:AQID",
		card = {
			card_id = "crd_task_task_gate", kind = "task", status = "pending",
			title = "legacy title", details_json = `{"excerpt":{"body":"legacy audit text"}}`,
			action_refs_json = `{"chain_id":"chain_1","task_id":"task_gate","attempt_no":0}`,
		},
		ask = {
			v = 1, headline = "Approve the rollout", gist = {"Start with volunteers."},
			links = {{label = "Ticket", ref = "task:task_gate"}},
		},
		plan_refs = {{label = "Plan", task_id = "task_source", attempt_no = 2, kind = "plan"}},
		plan_count = 1,
	}
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item, true)
	wire := strings.to_string(b)
	obj, err := json.parse_string(wire, allocator = context.temp_allocator)
	if !testing.expect(t, err == .None, "valid JSON") do return
	root := obj.(json.Object)
	testing.expect_value(t, root["type"].(json.String), json.String("approve"))
	testing.expect_value(t, root["headline"].(json.String), json.String("Approve the rollout"))
	testing.expect_value(t, root["sealed_title"].(json.String), json.String(item.sealed_title))
	refs := root["plan_refs"].(json.Array)
	if testing.expect_value(t, len(refs), 1) {
		plan := refs[0].(json.Object)
		testing.expect_value(t, plan["task_id"].(json.String), json.String("task_source"))
		testing.expect_value(t, plan["label"].(json.String), json.String("Plan"))
	}
	for key in ([?]string{"options", "shots"}) {
		_, array := root[key].(json.Array)
		testing.expect(t, array, "empty list is still an array")
	}
	testing.expect(t, strings.contains(wire, `"action_refs":{"chain_id":"chain_1","task_id":"task_gate","attempt_no":0}`), "action routing preserved")
	testing.expect(t, !strings.contains(wire, "legacy") && !strings.contains(wire, `"details"`), "legacy payload omitted")

	compat := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&compat, item)
	testing.expect(t, strings.contains(strings.to_string(compat), "legacy audit text"), "default response preserves legacy fields")
}

@(test)
test_attention_legacy_action_shorthands_keep_display_labels :: proc(t: ^testing.T) {
	f: MQ_HTTP_Fixture
	mq_http_open(t, &f, "attention_action_shorthands")
	defer mq_http_base_close(f.base)
	card_impl: sqlite.Card_Repo_SQLite
	repo := sqlite.new_card_repository(&card_impl, &f.base.conn)
	attention_impl: sqlite.Attention_Repo_SQLite
	attention := sqlite.new_attention_repository(&attention_impl, &f.base.conn)
	svc := card_service.new_card_service(cards = &repo, projects = nil, taskchains = nil, content = &f.svc, clock = &f.base.clock, ids = &f.base.ids)
	card_service.init_attention(&svc, &attention)
	f.agent_handlers.cards = &svc
	// Exact unlabelled operation shapes from installed ham-ctl action create.
	for payload in ([]string{
		`{"agent_instance_id":"inst_mq","params":{"title":"Approve release notes","operations":[{"op":"memory.approve","memory_id":"mem_release"}]}}`,
		`{"agent_instance_id":"inst_mq","params":{"title":"Track the follow-up","operations":[{"op":"issue.create","title":"Track the follow-up"}]}}`,
	}) {
		req := mq_http_req(f.base, "/api/v1/agent-actions/cards/create", payload)
		req.headers = {{name = "Authorization", value = strings.concatenate({"Bearer ", f.base.bridge_token}, context.temp_allocator)}}
		res := agent_action_card_create_handler(&f.agent_handlers, req)
		if !testing.expectf(t, res.status == 201, "legacy create: %s", res.body) do return
		testing.expect(t, !strings.contains(res.body, `"label":`), "create does not rewrite operations")
	}
	handlers := Card_Handlers{auth = &f.base.auth_svc, cards = &svc, clock = &f.base.clock}
	req := mq_http_req(f.base, "/api/v1/attention", "")
	req.method = "GET"
	req.query = "since=all&kind=approval&view=light"
	res := attention_handler(&handlers, req)
	testing.expect_value(t, res.status, 200)
	testing.expect(t, strings.contains(res.body, `"approval":2`) &&
		strings.contains(res.body, `"operation_labels":["Approve the memory"]`) &&
		strings.contains(res.body, `"operation_labels":["Create an issue"]`), "light view includes both proposals with plain labels")
}

@(test)
test_attention_grouped_question_light_serializes_sealed_controls :: proc(t: ^testing.T) {
	f: MQ_HTTP_Fixture
	mq_http_open(t, &f, "attention_group_wire")
	defer mq_http_base_close(f.base)
	card_impl: sqlite.Card_Repo_SQLite
	repo := sqlite.new_card_repository(&card_impl, &f.base.conn)
	attention_impl: sqlite.Attention_Repo_SQLite
	attention := sqlite.new_attention_repository(&attention_impl, &f.base.conn)
	svc := card_service.new_card_service(cards = &repo, projects = nil, taskchains = nil, content = &f.svc, clock = &f.base.clock, ids = &f.base.ids)
	card_service.init_attention(&svc, &attention)
	source := mq_http_source(t, &f)
	if !testing.expect(t, source.message_id != "", "chat question saved") do return
	projected, perr := card_service.project_message_card(&svc, source.owner_user_id, source.sender_agent_instance_id)
	if !testing.expect(t, projected, perr.message) do return
	handlers := Card_Handlers{auth = &f.base.auth_svc, cards = &svc, clock = &f.base.clock}
	req := mq_http_req(f.base, "/api/v1/attention", "")
	req.method = "GET"
	req.query = "since=all&kind=message&view=light"
	res := attention_handler(&handlers, req)
	testing.expect_value(t, res.status, 200)
	testing.expect(t, strings.contains(res.body, `"type":"answer"`) &&
		strings.contains(res.body, `"question_group":`) &&
		strings.contains(res.body, `"id":"stage"`) &&
		!strings.contains(res.body, "Staging"), "light wire keeps grouped controls and sealed labels")
}
