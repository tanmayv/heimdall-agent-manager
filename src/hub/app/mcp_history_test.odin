#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import sqlite "odin_test:hub/repository/sqlite"
import content "odin_test:hub/service/content"
import mcp "odin_test:hub/service/mcp"
import http "odin_test:hub/transport/http"

// messages.read and topics.read against a real database, with a grant that holds
// mcp:messages:read and mcp:topics:open but not mcp:topics:read.
@(test)
test_mcp_reads_chats_and_topics_as_text :: proc(t: ^testing.T) {
	mcp_task_test_fixture(t, #load("../../../tests/fixtures/mcp_history_v2.json", string), true, history = true)
}

@(private = "file")
history_ids :: proc(output: json.Object) -> string {
	rows, _ := output["records"].(json.Array)
	ids := make([dynamic]string, context.temp_allocator)
	for row in rows {
		record, _ := row.(json.Object)
		append(&ids, string(record["message_id"].(json.String) or_else ""))
	}
	return strings.join(ids[:], ",", context.temp_allocator)
}

mcp_history_test :: proc(t: ^testing.T, g: ^App_Graph, h: ^http.MCP_Control_Handlers, headers: []contracts.HTTP_Header, view: mcp.Access_View, raw: string) {
	g.repos.content = sqlite.new_content_repository(&g.sqlite_content, &g.db)
	g.content = content.new_content_service_with_runtime(&g.repos.content, &g.repos.agents, &g.repos.bridges, nil, &g.repos.taskchains, {}, &g.clock, &g.ids)
	h.history = mcp_history_read
	seal :: proc(t: ^testing.T, g: ^App_Graph, h: ^http.MCP_Control_Handlers, view: mcp.Access_View, raw, text: string) -> string {return mcp_apps_test_seal(t, g, h, view, raw, text)}
	body := seal(t, g, h, view, raw, "We reject the short timeout")
	header := seal(t, g, h, view, raw, `{"title":"How do we deploy?","pinned":true,"last_updated":"2026-10-01T00:00:00Z","last_verified":"2026-10-02T00:00:00Z"}`)
	section := seal(t, g, h, view, raw, `{"title":"Rollout","claims":[{"text":"Promote after the smoke tests","sources":[{"kind":"task","id":"task_123"}]}],"last_updated":"2026-10-01T00:00:00Z"}`)
	if body == "" || header == "" || section == "" do return
	seed := strings.builder_make(context.temp_allocator)
	for chat in ([][2]string{{"chat_h", view.owner}, {"chat_foreign", "usr_other"}}) {
		fmt.sbprintf(&seed, "INSERT INTO chat_conversations(conversation_id,owner_user_id,agent_id,agent_instance_id,title,created_at,updated_at) VALUES ('%s','%s','agt_h','inst_%s','T','t','t');", chat[0], chat[1], chat[0])
	}
	message :: proc(b: ^strings.Builder, id, chat, owner, direction, type, body: string, second: int) {
		fmt.sbprintf(b, "INSERT INTO chat_messages(message_id,conversation_id,owner_user_id,direction,sender_agent_instance_id,body,message_type,message_status,created_at) VALUES ('%s','%s','%s','%s','inst_h','%s','%s','complete','2026-10-30T10:00:%02dZ');", id, chat, owner, direction, body, type, second)
	}
	message(&seed, "msg_1", "chat_h", view.owner, "user_to_agent", "text", body, 1)
	message(&seed, "msg_2", "chat_h", view.owner, "agent_to_user", "text", body, 2)
	message(&seed, "msg_tool", "chat_h", view.owner, "agent_to_user", "tool_activity", "tool noise", 3)
	message(&seed, "msg_agents", "chat_h", view.owner, "agent_to_agent", "text", "between agents", 4)
	// Two in one second: the page boundary must lose neither.
	message(&seed, "msg_3", "chat_h", view.owner, "user_to_agent", "text", body, 5)
	message(&seed, "msg_4", "chat_h", view.owner, "agent_to_user", "text", body, 5)
	message(&seed, "msg_foreign", "chat_foreign", "usr_other", "user_to_agent", "text", "foreign secret", 6)
	for topic in ([][2]string{{"ktop_mine", view.owner}, {"ktop_foreign", "usr_other"}}) {
		fmt.sbprintf(&seed, `INSERT INTO knowledge_topics(topic_id,owner_user_id,key_tag,sealed_key,header,sections_json) VALUES ('%s','%s','%s','k','%s','["%s"]');`, topic[0], topic[1], topic[0], header, section)
	}
	if !testing.expect(t, sqlite.exec(&g.db, strings.to_string(seed)), "seed history") do return

	listed := mcp_skills_test_listed(t, h, headers)
	for tool in ([]string{"messages.read", "topics.read", "recall.search"}) do testing.expect(t, strings.contains(listed, fmt.tprintf(`"%s"`, tool)), tool)
	testing.expect(t, !strings.contains(listed, `"topics.get"`), "mcp:topics:open does not imply mcp:topics:read")
	testing.expect(t, !mcp.scope_allows_tool("mcp:chains mcp:topics:read", "topics.read") && !mcp.scope_allows_tool("mcp:chains mcp:claims", "messages.read"))

	call :: proc(t: ^testing.T, h: ^http.MCP_Control_Handlers, headers: []contracts.HTTP_Header, tool: string, args: json.Object) -> json.Object {return mcp_task_test_output(t, mcp_task_test_call(h, headers, tool, args))}
	latest := call(t, h, headers, "messages.read", json.Object{"conversation_id" = json.String("chat_h")})
	testing.expect_value(t, history_ids(latest), "msg_1,msg_2,msg_3,msg_4")
	testing.expect(t, latest["next_cursor"] == nil)
	first, _ := latest["records"].(json.Array)[0].(json.Object)
	testing.expect_value(t, string(first["body"].(json.String) or_else ""), "We reject the short timeout")

	page := call(t, h, headers, "messages.read", json.Object{"conversation_id" = json.String("chat_h"), "limit" = json.Integer(1)})
	testing.expect_value(t, history_ids(page), "msg_4")
	page = call(t, h, headers, "messages.read", json.Object{"conversation_id" = json.String("chat_h"), "limit" = json.Integer(1), "cursor" = page["next_cursor"]})
	testing.expect_value(t, history_ids(page), "msg_3")
	page = call(t, h, headers, "messages.read", json.Object{"conversation_id" = json.String("chat_h"), "limit" = json.Integer(5), "cursor" = page["next_cursor"]})
	testing.expect_value(t, history_ids(page), "msg_1,msg_2")

	around := call(t, h, headers, "messages.read", json.Object{"conversation_id" = json.String("chat_h"), "message_id" = json.String("msg_2"), "limit" = json.Integer(3)})
	testing.expect_value(t, history_ids(around), "msg_1,msg_2,msg_3")

	for bad in ([]json.Object{
		{"conversation_id" = json.String("chat_foreign")}, {"conversation_id" = json.String("chat_missing")},
		{"conversation_id" = json.String("chat_h"), "message_id" = json.String("msg_foreign")},
		{"conversation_id" = json.String("chat_h"), "message_id" = json.String("msg_agents")},
	}) {
		refused := mcp_task_test_call(h, headers, "messages.read", bad).body
		testing.expect(t, strings.contains(refused, "not_found") && !strings.contains(refused, "foreign secret"), refused)
	}
	testing.expect(t, strings.contains(mcp_task_test_call(h, headers, "messages.read", json.Object{"conversation_id" = json.String("chat_h"), "message_id" = json.String("msg_2"), "cursor" = json.String("2026-10-30T10:00:05Z|msg_4")}).body, "-32602"))

	topic := call(t, h, headers, "topics.read", json.Object{"topic_id" = json.String("ktop_mine")})
	head, _ := topic["header"].(json.Object)
	testing.expect_value(t, string(head["title"].(json.String) or_else ""), "How do we deploy?")
	opened := mcp_task_test_call(h, headers, "topics.read", json.Object{"topic_id" = json.String("ktop_mine")}).body
	testing.expect(t, strings.contains(opened, "Promote after the smoke tests") && strings.contains(opened, "task_123") && !strings.contains(opened, "vault:v2:"), opened)
	testing.expect(t, strings.contains(mcp_task_test_call(h, headers, "topics.read", json.Object{"topic_id" = json.String("ktop_foreign")}).body, "not_found"))

	// U5 (REQ-NMU-7): a chat of 30 long messages (about 20 KB each, 600 KB in
	// all) is read in pages under the result budget, each message exactly once.
	long_body := seal(t, g, h, view, raw, strings.repeat("m", 20000, context.temp_allocator))
	if long_body == "" do return
	big := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&big, "INSERT INTO chat_conversations(conversation_id,owner_user_id,agent_id,agent_instance_id,title,created_at,updated_at) VALUES ('chat_big','%s','agt_h','inst_big','T','t','t');", view.owner)
	for i in 0 ..< 30 do message(&big, fmt.tprintf("msg_big_%02d", i), "chat_big", view.owner, "agent_to_user", "text", long_body, i)
	if !testing.expect(t, sqlite.exec(&g.db, strings.to_string(big)), "seed long chat") do return
	seen := make(map[string]bool, 30, context.temp_allocator)
	args := json.Object{"conversation_id" = json.String("chat_big"), "limit" = json.Integer(mcp.MESSAGES_READ_LIMIT_MAX)}
	pages := 0
	for pages < 30 {
		resp := mcp_task_test_call(h, headers, "messages.read", args)
		testing.expectf(t, len(resp.body) <= mcp.MCP_RESULT_BUDGET_BYTES + 1024, "page %d is %d bytes", pages, len(resp.body))
		out := mcp_task_test_output(t, resp)
		if out == nil do return
		pages += 1
		rows, _ := out["records"].(json.Array)
		testing.expect(t, len(rows) > 0 && len(rows) < 30)
		for row in rows {
			id := string(row.(json.Object)["message_id"].(json.String) or_else "")
			testing.expectf(t, !seen[id], "%s read twice", id);seen[id] = true
		}
		next, more := out["next_cursor"].(json.String)
		if !more do break
		args["cursor"] = next
	}
	testing.expect_value(t, len(seen), 30)
	testing.expect(t, pages >= 3, "long messages end a page before the limit")
}
