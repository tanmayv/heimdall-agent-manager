package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent_service "odin_test:hub/service/agent"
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
	testing.expect_value(t, strings.to_string(b), `{"card_id":"crd_task_task_1","kind":"task","provider":"task_validation","reason":"awaiting_review","urgency":"warn","status":"pending","snoozed":false,"snooze_until":"","attention_since":"2026-10-01T02:00:00Z","title":"vault:v2:abc==","rationale":"Waiting on your review","primary_op":"task.vote","operations":[{"op":"task.vote","label":"Approve","args":{"task_id":"task_1","result":"lgtm"}}],"details":{"priority":"p1","status":"in_validation","bridge_id":"brg_1","assignee_name":"soloist #1","excerpt":null},"action_refs":{"chain_id":"chain_1","task_id":"task_1"},"context":{"chain_id":"","chain_title":"vault:v2:chain==","agent_name":"soloist #1","project_name":""}}`)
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
	testing.expect_value(t, strings.to_string(b), `{"card_id":"crd_msg_inst_1","kind":"message","provider":"message_options","reason":"question","urgency":"info","status":"pending","snoozed":false,"snooze_until":"","attention_since":"2026-10-01T01:05:00Z","title":"vault:v2:q==","rationale":"Waiting on your reply","primary_op":null,"operations":[],"details":{"excerpt":{"author_name":"soloist #1","body":"vault:v2:q==","at":"2026-10-01T01:05:00Z"},"options":["Yes","No"],"other_unread":2},"action_refs":{"conversation_id":"chat_1","agent_instance_id":"inst_1","message_id":"msg_1"},"context":{"chain_id":"","chain_title":"","agent_name":"soloist #1","project_name":""}}`)
}

@(test)
test_attention_counts_json_golden :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	write_attention_counts_json(&b, iface.Attention_Counts{message = 1, task = 2, memory = 3, approval = 2, older = 4})
	testing.expect_value(t, strings.to_string(b), `{"total":8,"older":4,"message":1,"task":2,"memory":3,"approval":2,"automation":0,"snoozed":0,"agent_blocker":0}`)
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
		ctx = card_service.Attention_Item_Context{chain_title = "vault:v2:c==", agent_name = "soloist #21", has_scope = true, legacy_scope = true, scope_projects = []string{"vault:v2:p=="}},
	}
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item)
	testing.expect_value(t, strings.to_string(b), `{"card_id":"crd_mem_mem_1","kind":"memory","provider":"memory_proposal","reason":"memory_proposal","urgency":"info","status":"pending","snoozed":false,"snooze_until":"","attention_since":"2026-10-01T03:00:00Z","title":"vault:v2:t==","rationale":"Waiting on your approval","primary_op":"memory.approve","operations":[{"op":"memory.approve","label":"Approve","args":{"memory_id":"mem_1"}}],"details":{"type":"fact","title":"vault:v2:t==","description":"","body":"vault:v2:b==","expires_at":"2026-10-02T03:00:00Z","proposer_name":"soloist #21","agent_ids":["agt_1"],"project_ids":[],"bridge_ids":[],"template_ids":[]},"action_refs":{"memory_id":"mem_1","agent_instance_id":"inst_1","chain_id":"chain_1"},"context":{"chain_id":"","chain_title":"vault:v2:c==","agent_name":"soloist #21","project_name":"","scope":{"legacy":true,"projects":["vault:v2:p=="],"templates":[],"agents":[]}}}`)
}

@(test)
test_attention_item_json_request_key_golden :: proc(t: ^testing.T) {
	item := card_service.Attention_Item{
		card = domain.Card{
			card_id = "crd_task_task_2", kind = "task", provider = "task_validation", status = "pending",
			attention_since = "2026-10-01T02:00:00Z", title = "t", rationale = "r", operations_json = "[]", details_json = "{}", action_refs_json = "{}",
		},
		reason = "awaiting_review", urgency = "warn", request_key = "abc123",
	}
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item)
	testing.expect_value(t, strings.to_string(b), `{"card_id":"crd_task_task_2","kind":"task","provider":"task_validation","reason":"awaiting_review","urgency":"warn","status":"pending","snoozed":false,"snooze_until":"","request_key":"abc123","attention_since":"2026-10-01T02:00:00Z","title":"t","rationale":"r","primary_op":null,"operations":[],"details":{},"action_refs":{},"context":{"chain_id":"","chain_title":"","agent_name":"","project_name":""}}`)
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

@(test)
test_card_delete_wire_and_snooze_refusal :: proc(t: ^testing.T) {
	f: MQ_HTTP_Fixture
	mq_http_open(t, &f, "card_delete_wire")
	defer mq_http_base_close(f.base)
	card_impl: sqlite.Card_Repo_SQLite
	repo := sqlite.new_card_repository(&card_impl, &f.base.conn)
	attention_impl: sqlite.Attention_Repo_SQLite
	attention := sqlite.new_attention_repository(&attention_impl, &f.base.conn)
	svc := card_service.new_card_service(cards = &repo, projects = nil, taskchains = nil, content = &f.svc, clock = &f.base.clock, ids = &f.base.ids)
	card_service.init_attention(&svc, &attention)
	f.agent_handlers.cards = &svc
	source := mq_http_source(t, &f)
	projected, perr := card_service.project_message_card(&svc, source.owner_user_id, source.sender_agent_instance_id)
	if !testing.expect(t, projected, perr.message) do return
	id := card_service.attention_message_card_id(source.sender_agent_instance_id)
	card, found, _ := iface.card_get(&repo, id)
	if !testing.expect(t, found, "question card") do return
	handlers := Card_Handlers{auth = &f.base.auth_svc, cards = &svc, clock = &f.base.clock}
	act :: proc(h: ^Card_Handlers, f: ^MQ_HTTP_Fixture, id: domain.Card_ID, action, body: string) -> Response {
		return card_action_handler(h, mq_http_req(f.base, strings.concatenate({"/api/v1/cards/", string(id), "/", action}, context.temp_allocator), body))
	}

	// An older client gets a clear refusal, and the card stays.
	res := act(&handlers, &f, id, "snooze", `{"snooze_until":"2099-01-01T00:00:00Z"}`)
	testing.expect(t, res.status == 400 || res.status == 422, res.body)
	testing.expect(t, strings.contains(res.body, "snooze was removed"), res.body)

	// An agent cannot delete the question, not even its own.
	agent_req := mq_http_req(f.base, "/api/v1/agent-actions/cards/discard", strings.concatenate({`{"agent_instance_id":"inst_mq","params":{"card_id":"`, string(id), `"}}`}, context.temp_allocator))
	agent_req.headers = {{name = "Authorization", value = strings.concatenate({"Bearer ", f.base.bridge_token}, context.temp_allocator)}}
	res = agent_action_card_discard_handler(&f.agent_handlers, agent_req)
	testing.expect_value(t, res.status, 403)

	res = act(&handlers, &f, id, "discard", `{"expected_message_id":"msg_other"}`)
	testing.expect_value(t, res.status, 409)
	res = act(&handlers, &f, id, "discard", `{"expected_request":"another"}`)
	testing.expect_value(t, res.status, 409)
	kept, _, _ := iface.card_get(&repo, id)
	testing.expect_value(t, kept.status, domain.CARD_STATUS_PENDING)

	// The key a client sends back is the one the light list gave it.
	list := mq_http_req(f.base, "/api/v1/attention", "")
	list.method = "GET"
	list.query = "since=all&kind=message&view=light"
	listed := attention_handler(&handlers, list)
	key := card_service.attention_request_key(card)
	testing.expect(t, strings.contains(listed.body, strings.concatenate({`"request_key":"`, key, `"`}, context.temp_allocator)), listed.body)
	res = act(&handlers, &f, id, "discard", strings.concatenate({`{"expected_request":"`, key, `","expected_message_id":"`, source.message_id, `"}`}, context.temp_allocator))
	testing.expect(t, res.status == 200 && strings.contains(res.body, `"status":"discarded"`), res.body)
	msg, has, _ := iface.content_get_message(f.svc.content, source.message_id)
	testing.expect(t, has && msg.read_at == source.read_at, "the question itself is untouched")
}

@(test)
test_attention_rows_say_has_body_without_the_body :: proc(t: ^testing.T) {
	item := card_service.Attention_Item{
		type = "approve",
		card = {card_id = "crd_task_task_body", kind = "task", status = "pending"},
		ask = {v = 1, headline = "Approve the rollout", gist = {"Ready."}, body = "Private body"},
	}
	for light in ([]bool{true, false}) {
		b := strings.builder_make(context.temp_allocator)
		write_attention_item_json(&b, item, light)
		row := strings.to_string(b)
		testing.expect(t, strings.contains(row, `"has_body":true`) && !strings.contains(row, "Private body"), row)
	}
	item.ask.body = ""
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item, true)
	testing.expect(t, strings.contains(strings.to_string(b), `"has_body":false`), "a row without a body says so")
}

@(test)
test_attention_light_wire_carries_the_launch_error :: proc(t: ^testing.T) {
	item := card_service.Attention_Item{
		type = "fix",
		card = {card_id = "crd_task_task_error", kind = "task", status = "pending"},
		ask = {v = 1, headline = "Publish", gist = {"Its agent is not running."}},
		launch_error = `exec "claude": denied`,
		hub_options = true,
	}
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item, true)
	row := strings.to_string(b)
	testing.expect(t, strings.contains(row, `"launch_error":"exec \"claude\": denied"`) && strings.contains(row, `"hub_options":true`), row)
	item.launch_error = ""
	b = strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item, true)
	testing.expect(t, !strings.contains(strings.to_string(b), "launch_error"), "no error, no field")
}

@(test)
test_task_list_rows_leave_out_the_ask_body :: proc(t: ^testing.T) {
	raw := `{"kind":"user","reason":"Choose","user_ask":{"v":1,"headline":"Choose","gist":["Ready."],"body":"Private body"}}`
	render :: proc(raw: string, with_body: bool) -> string {
		wire, _ := json.marshal(task_blocked_on_wire(raw, with_body), allocator = context.temp_allocator)
		return string(wire)
	}
	row := render(raw, false)
	testing.expect(t, !strings.contains(row, "Private body") && strings.contains(row, `"headline":"Choose"`) && strings.contains(row, `"reason":"Choose"`), row)
	testing.expect(t, strings.contains(render(raw, true), "Private body"), "the task's own read keeps it")
	testing.expect_value(t, render("", false), "null")
}

@(test)
test_attention_body_endpoint_access_and_errors :: proc(t: ^testing.T) {
	f: MQ_HTTP_Fixture
	mq_http_open(t, &f, "attention_body")
	defer mq_http_base_close(f.base)
	card_impl: sqlite.Card_Repo_SQLite
	repo := sqlite.new_card_repository(&card_impl, &f.base.conn)
	attention_impl: sqlite.Attention_Repo_SQLite
	attention := sqlite.new_attention_repository(&attention_impl, &f.base.conn)
	svc := card_service.new_card_service(cards = &repo, projects = nil, taskchains = nil, content = &f.svc, clock = &f.base.clock, ids = &f.base.ids)
	card_service.init_attention(&svc, &attention)
	source := mq_http_source(t, &f)
	projected, perr := card_service.project_message_card(&svc, source.owner_user_id, source.sender_agent_instance_id)
	if !testing.expect(t, projected, perr.message) do return
	id := string(card_service.attention_message_card_id(source.sender_agent_instance_id))
	card, _, _ := iface.card_get(&repo, domain.Card_ID(id))
	key := card_service.attention_request_key(card)
	handlers := Card_Handlers{auth = &f.base.auth_svc, cards = &svc, clock = &f.base.clock}
	read :: proc(h: ^Card_Handlers, f: ^MQ_HTTP_Fixture, id, query: string, anonymous := false) -> Response {
		req := mq_http_req(f.base, strings.concatenate({"/api/v1/attention/", id, "/body"}, context.temp_allocator), "")
		req.method = "GET"
		req.query = query
		if anonymous do req.headers = nil
		return attention_body_handler(h, req)
	}
	res := read(&handlers, &f, id, strings.concatenate({"request_key=", key}, context.temp_allocator))
	testing.expect(t, res.status == 200 && strings.contains(res.body, `"body":""`) && strings.contains(res.body, key), res.body)
	testing.expect_value(t, read(&handlers, &f, id, "request_key=other").status, 409)
	testing.expect_value(t, read(&handlers, &f, id, "").status, 400)
	testing.expect_value(t, read(&handlers, &f, "crd_unknown", "request_key=other").status, 404)
	testing.expect_value(t, read(&handlers, &f, id, "request_key=other", anonymous = true).status, 401)
}

// The deck reads view=light, which has no details: a sandbox's boundary_access
// card still needs what it asks to reach, or it shows "(sealed)" and seals an
// Allow the bridge refuses (M1.8b). The target stays vault text.
@(test)
test_attention_light_wire_carries_the_boundary_target :: proc(t: ^testing.T) {
	blk := agent_service.Owner_Blocker{
		agent_instance_id = "inst_box", chain_id = "chain_box", blocker_id = "bxa_1", kind = agent_service.AGENT_BLOCKER_KIND_BOUNDARY_ACCESS,
		json = `{"tool_name":"host","input":{"resource":"host","target_sealed":"vault:v2:k:e1:abc","target_key":"00ff","chain_id":"chain_box","project_id":"prj"},"created_at":"2026-12-20T09:00:00Z"}`,
	}
	item := card_service.attention_blocker_item(blk)
	b := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&b, item, true)
	row := strings.to_string(b)
	testing.expect(t, strings.contains(row, `"boundary":{"resource":"host","target_sealed":"vault:v2:k:e1:abc"}`), row)
	testing.expect(t, !strings.contains(row, `"details"`) && !strings.contains(row, "target_key"), "light keeps only resource and sealed target")

	full := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&full, item, false)
	testing.expect(t, !strings.contains(strings.to_string(full), `"boundary":`), "the full view has details.input instead")

	blk.kind = agent_service.AGENT_BLOCKER_KIND_PERMISSION
	perm := strings.builder_make(context.temp_allocator)
	write_attention_item_json(&perm, card_service.attention_blocker_item(blk), true)
	testing.expect(t, !strings.contains(strings.to_string(perm), `"boundary":`), "other blockers carry no boundary field")
}
