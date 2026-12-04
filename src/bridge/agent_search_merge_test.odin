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
		{revision = 1, operation = "upsert", kind = "task", id = "task_1", task_id = "task_1", chain_id = "chain_1", project_id = "p1", owner_user_id = "owner", title = sealed, history_complete = true,
			history = []contracts.Recall_Feed_History_Source{{kind = "blocked", event_id = 8, attempt_no = 1, text = sealed}}},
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
		for kind in ([?]string{"task", "comment", "decision", "dead_end", "hiccup", "agent", "memory"}) {
			for hit in agent_search_test_group(result, kind) {
				obj := hit.(json.Object)
				id := string(obj["id"].(json.String))
				queued[id] += 1
				count += 1
				if kind == "hiccup" {
					evidence := obj["evidence"].(json.Object) or_else nil
					testing.expect_value(t, evidence["task_id"].(json.String) or_else "", "task_1")
					testing.expect_value(t, evidence["event_id"].(json.Integer) or_else 0, json.Integer(8))
					testing.expect_value(t, evidence["attempt_no"].(json.Integer) or_else 0, json.Integer(1))
				}
				testing.expect_value(t, obj["source"].(json.String) or_else "", json.String("bridge"))
				testing.expect(t, strings.contains(string(obj["preview"].(json.String) or_else ""), "quasar"))
			}
		}
		testing.expect(t, count <= 2)
		if token == "" do break
		result = agent_search_test_request(t, &state, fmt.tprintf(`{{%s,"cursor":"%s"}}`, base, token))
		token = agent_search_test_next(result)
	}
	testing.expect_value(t, len(queued), 5)
	for id in ([?]string{"task_1", "comment_1", "task_1:3:decision:1", "task_1:3:dead_end:1", "task_1:event:8:blocker"}) do testing.expect_value(t, queued[id], 1)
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


// IDs emitted by either front door must be re-queryable without a vector
// worker. The task's storage key is not a child citation's exact identifier.
@(test)
recall_citation_ids_round_trip_in_lexical_search_and_recall :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	state := Task_Chain_Search_State{index = index}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	plain := [?]string{"orbital rollout", "orbital summary referencing task_ref", "orbital approval", "orbital rollback"}
	sealed: [len(plain)]string
	for text, i in plain {
		armor, ok := vault.seal_string(text, &kr)
		if !testing.expect(t, ok) do return
		defer delete(armor)
		// The defer belongs to the loop iteration. Keep an owned copy for the page.
		sealed[i] = strings.clone(armor, context.temp_allocator)
	}
	documents := []contracts.Recall_Feed_Document{
		{revision = 1, operation = "upsert", kind = "task", id = "task_ref", task_id = "task_ref", owner_user_id = "owner", title = sealed[0], history_complete = true,
			history = []contracts.Recall_Feed_History_Source{{kind = "blocked", event_id = 9, attempt_no = 2, text = sealed[2]}}},
		{revision = 2, operation = "upsert", kind = "handoff", id = "task_ref", attempt_no = 2, task_id = "task_ref", owner_user_id = "owner",
			summary = sealed[1], decisions = sealed[2:3], dead_ends = sealed[3:4]},
	}
	if !testing.expect(t, recall_feed_apply_page(&state.index, {next_revision = 2, documents = documents}, "owner", &kr)) do return

	bundle_for :: proc(t: ^testing.T, state: ^Task_Chain_Search_State, params: string) -> contracts.Agent_Recall_Bundle {
		reply, _ := bridge_agent_recall_rpc_via("recall", params, "owner", state)
		defer delete(reply)
		typed: struct {ok: bool, data: contracts.Agent_Recall_Bundle}
		err := json.unmarshal_string(reply, &typed, allocator = context.temp_allocator)
		testing.expectf(t, err == nil && typed.ok, "recall reply: %s", reply)
		testing.expect_value(t, typed.data.mode, "lexical")
		return typed.data
	}
	initial := agent_search_test_request(t, &state, `{"query":"orbital","scopes":"task"}`)
	for kind in ([?]string{"handoff", "decision", "dead_end", "hiccup"}) {
		citations := agent_search_test_group(initial, kind)
		if !testing.expect_value(t, len(citations), 1) do continue
		id := citations[0].(json.Object)["id"].(json.String)
		testing.expect(t, string(id) != "task_ref")
		params := fmt.tprintf(`{{"query":"%s","scopes":"task"}}`, id)
		round_trip := agent_search_test_request(t, &state, params)
		found := agent_search_test_group(round_trip, kind)
		if testing.expect_value(t, len(found), 1) do testing.expect_value(t, found[0].(json.Object)["id"].(json.String), id)
		testing.expect_value(t, len(agent_search_test_group(round_trip, "task")), 0)
		bundle := bundle_for(t, &state, params)
		if testing.expect_value(t, len(bundle.items), 1) {
			testing.expect_value(t, bundle.items[0].source.id, string(id))
			testing.expect_value(t, bundle.items[0].source.kind, kind)
		}
	}

	task_params :: `{"query":"task_ref","scopes":"task","limit":1}`
	task_page := agent_search_test_request(t, &state, task_params)
	hits := agent_search_test_group(task_page, "task")
	if testing.expect_value(t, len(hits), 1) do testing.expect_value(t, hits[0].(json.Object)["id"].(json.String), json.String("task_ref"))
	task := bundle_for(t, &state, `{"query":"task_ref","scopes":"task"}`)
	// The handoff legitimately mentions the task ID in prose. It remains a
	// phrase match, behind the task itself. Its children do not mention the ID.
	if testing.expect_value(t, len(task.items), 2) {
		testing.expect_value(t, task.items[0].source.id, "task_ref")
		testing.expect_value(t, task.items[1].source.kind, "handoff")
	}
}

@(test)
agent_search_message_aliases_never_relay_queries :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	opened: bool
	state.index, opened = task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&state.index)
	state.index.recall_ready = true
	relay_spy :: proc(path: []string, method, params: string, rec: Bridge_Local_Agent_Token_Record, timeout_ms: int) -> Bridge_Local_Relay_Result {
		return {ok=true, status=200, body=strings.clone(`{"data":{"relay_invoked_for_private_query":true}}`)}
	}
	for scope in ([?]string{"message", "messages", "msg", "chat-message", "msg,agent"}) {
		params := fmt.tprintf(`{{"query":"synthetic secret quasar","scopes":"%s"}}`, scope)
		reply := bridge_agent_search_rpc_via("req", params, {instance_token="test"}, "owner", &state, relay_spy)
		defer delete(reply)
		testing.expect(t, strings.contains(reply, `"ok":true`) && !strings.contains(reply, "relay_invoked_for_private_query"), reply)
		parsed, _ := json.parse_string(params, allocator=context.temp_allocator)
		plan := bridge_agent_search_local_plan(parsed.(json.Object), "owner")
		testing.expect_value(t, plan.filter.kinds, "message")
	}
}
