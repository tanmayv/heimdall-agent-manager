package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

@(test)
agent_search_routes_to_local_merge :: proc(t: ^testing.T) {
	route := bridge_agent_route("agent.search", `{"query":"tunnel"}`)
	testing.expect_value(t, route.kind, Bridge_Agent_Route_Kind.Local)
	testing.expect_value(t, route.local_op, "search")
}

agent_search_test_relay :: proc(path: []string, method, params: string, rec: Bridge_Local_Agent_Token_Record, timeout_ms: int) -> Bridge_Local_Relay_Result {
	if method != "agent.search" || len(path) != 4 || path[3] != "search" do return {}
	parsed, _ := json.parse_string(params, allocator = context.temp_allocator)
	object := parsed.(json.Object) or_else nil
	query := object["query"].(json.String) or_else ""
	cursor := object["cursor"].(json.String) or_else ""
	if query != "public catalog term" || object["scopes"].(json.String) != "agents" do return {}
	if cursor == "hub-next" {
		return {status = 200, ok = true, body = strings.clone(`{"data":{"groups":[{"type":"agent","hits":[{"id":"b"}]}]},"page":{"has_more":false,"next_cursor":null}}`)}
	}
	if cursor != "" do return {status = 400, ok = true}
	return {status = 200, ok = true, body = strings.clone(`{"data":{"groups":[{"type":"agent","hits":[{"id":"a"}]}]},"page":{"has_more":true,"next_cursor":"hub-next"}}`)}
}

agent_search_test_request :: proc(t: ^testing.T, state: ^Task_Chain_Search_State, params: string) -> json.Object {
	reply := bridge_agent_search_rpc_via("request", params, {instance_token = "synthetic"}, "owner", state, agent_search_test_relay)
	defer delete(reply)
	value, err := json.parse(transmute([]byte)reply, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	object := value.(json.Object) or_else nil
	testing.expectf(t, bool(object["ok"].(json.Boolean) or_else false), "search RPC returned %s", reply)
	return object
}

agent_search_test_group :: proc(result: json.Object, kind: string) -> json.Array {
	body := result["data"].(json.Object) or_else nil
	data := body["data"].(json.Object) or_else nil
	groups := data["groups"].(json.Array) or_else nil
	for item in groups {
		group := item.(json.Object)
		if (group["type"].(json.String) or_else "") == kind do return group["hits"].(json.Array) or_else nil
	}
	return nil
}

agent_search_test_next :: proc(result: json.Object) -> string {
	body := result["data"].(json.Object) or_else nil
	page := body["page"].(json.Object) or_else nil
	return string(page["next_cursor"].(json.String) or_else "")
}

// Both cursor streams must advance without dropping filtered decrypted hits,
// duplicating a Hub match, or exceeding the caller's global limit.
@(test)
agent_search_pages_mixed_scopes_locally_without_relay :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	state := Task_Chain_Search_State{index = index}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	sealed, ok := vault.seal_string("quasar", &kr)
	if !testing.expect(t, ok) do return
	defer delete(sealed)
	other, other_ok := vault.seal_string("quasar blocked", &kr)
	if !testing.expect(t, other_ok) do return
	defer delete(other)
	docs := []contracts.Recall_Feed_Document{
		{revision = 1, operation = "upsert", kind = "task", id = "task_1", task_id = "task_1", chain_id = "chain_1", project_id = "p1", owner_user_id = "owner", title = sealed},
		{revision = 2, operation = "upsert", kind = "comment", id = "comment_1", task_id = "task_1", chain_id = "chain_1", project_id = "p1", owner_user_id = "owner", body = sealed},
		{revision = 3, operation = "upsert", kind = "handoff", id = "task_1", attempt_no = 3, task_id = "task_1", chain_id = "chain_1", project_id = "p1", owner_user_id = "owner", decisions = []string{sealed}, dead_ends = []string{sealed}},
		{revision = 4, operation = "upsert", kind = "memory", id = "mem_1", project_ids = []string{"p2", "p1"}, owner_user_id = "owner", title = sealed},
		{revision = 5, operation = "upsert", kind = "task", id = "task_wrong_chain", task_id = "task_wrong_chain", chain_id = "other", project_id = "p1", owner_user_id = "owner", title = other},
		{revision = 6, operation = "upsert", kind = "comment", id = "comment_wrong_project", task_id = "task_1", chain_id = "chain_1", project_id = "other", owner_user_id = "owner", body = other},
	}
	if !testing.expect(t, recall_feed_apply_page(&state.index, {next_revision = 6, documents = docs}, "owner", &kr)) do return
	base :: `"query":"quasar","scopes":["tasks","comment","memory","agent"],"limit":2,"project_ids":["p1","p3"],"chain_ids":"chain_1"`
	result := agent_search_test_request(t, &state, strings.concatenate({"{", base, "}"}, context.temp_allocator))
	token := agent_search_test_next(result)
	first_token := token
	queued := make(map[string]int, allocator = context.temp_allocator)
	for page_no in 0..<4 {
		count := 0
		for kind in ([?]string{"task", "comment", "decision", "dead_end", "agent", "memory"}) {
			for hit in agent_search_test_group(result, kind) {
				obj := hit.(json.Object)
				id := string(obj["id"].(json.String))
				queued[id] += 1
				count += 1
				{
					testing.expect_value(t, obj["source"].(json.String) or_else "", json.String("bridge"))
					testing.expect(t, strings.contains(string(obj["preview"].(json.String) or_else ""), "quasar"))
				}
			}
		}
		testing.expect(t, count <= 2)
		if token == "" do break
		result = agent_search_test_request(t, &state, fmt.tprintf(`{{%s,"cursor":"%s"}}`, base, token))
		token = agent_search_test_next(result)
	}
	testing.expect_value(t, len(queued), 4)
	for id in ([?]string{"task_1", "comment_1", "task_1:3:decision:1", "task_1:3:dead_end:1"}) do testing.expect_value(t, queued[id], 1)
	testing.expect_value(t, token, "")

	// A project-only scope can find a memory with that project in its list.
	memory_result := agent_search_test_request(t, &state, `{"query":"quasar","scopes":"memory","project_ids":"p1"}`)
	memory := agent_search_test_group(memory_result, "memory")
	if testing.expect_value(t, len(memory), 1) do testing.expect_value(t, memory[0].(json.Object)["id"].(json.String), json.String("mem_1"))

	// A filter change cannot consume a cursor issued for another result set.
	reply := bridge_agent_search_rpc_via("request",
		fmt.tprintf(`{{"query":"quasar","limit":2,"cursor":"%s"}}`, first_token),
		{instance_token = "synthetic"}, "owner", &state, agent_search_test_relay)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, "validation_failed"))
	state.vault_generation += 1
	stale := bridge_agent_search_rpc_via("request", fmt.tprintf(`{{%s,"cursor":"%s"}}`, base, first_token),
		{instance_token = "synthetic"}, "owner", &state, agent_search_test_relay)
	defer delete(stale)
	testing.expect(t, strings.contains(stale, "stale_search_cursor") && !strings.contains(stale, "quasar"))
}

@(test)
agent_search_memory_usage_only_counts_returned_memory_ids :: proc(t: ^testing.T) {
	body := `{"ok":true,"data":{"data":{"groups":[{"type":"task","hits":[{"id":"memory_not_a_memory"}]},{"type":"memory","hits":[{"id":"mem_returned","preview":"private text"}]}]}}}`
	ids := agent_search_returned_memory_ids(body)
	if testing.expect_value(t, len(ids), 1) do testing.expect_value(t, ids[0], "mem_returned")
	testing.expect_value(t, len(agent_search_returned_memory_ids(`{"ok":false,"error":{}}`)), 0)
}

@(test)
agent_search_explicit_hub_only_keeps_legacy_query_and_cursor :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{vault_locked = true}
	first := agent_search_test_request(t, &state, `{"query":"public catalog term","scopes":"agents"}`)
	page := agent_search_test_group(first, "agent")
	if testing.expect_value(t, len(page), 1) do testing.expect_value(t, page[0].(json.Object)["id"].(json.String), json.String("a"))
	cursor := agent_search_test_next(first)
	testing.expect_value(t, cursor, "hub-next")
	second := agent_search_test_request(t, &state, fmt.tprintf(`{{"query":"public catalog term","scopes":"agents","cursor":"%s"}}`, cursor))
	page = agent_search_test_group(second, "agent")
	if testing.expect_value(t, len(page), 1) do testing.expect_value(t, page[0].(json.Object)["id"].(json.String), json.String("b"))
	testing.expect_value(t, agent_search_test_next(second), "")
	private := agent_search_test_request(t, &state, `{"query":"query must not leave the bridge"}`)
	testing.expect_value(t, len(agent_search_test_group(private, "agent")), 0)
	testing.expect_value(t, agent_search_test_next(private), "")
}
