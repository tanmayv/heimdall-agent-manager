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
}
