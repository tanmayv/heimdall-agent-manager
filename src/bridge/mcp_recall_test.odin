package main

import "core:encoding/json"
import "core:strings"
import "core:testing"
import vault "odin_test:lib/vault"

// A recall.search job sees the owner's records of the kinds its consent and its
// request name, and never another owner's records.
@(test)
mcp_recall_searches_only_the_consented_kinds_of_the_owner :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	state := Task_Chain_Search_State{index = index}
	defer task_chain_search_index_close(&state.index)
	state.index.recall_ready = true
	docs := []Task_Chain_Search_Document{
		{kind = "task-chain", id = "chain_g", chain_id = "chain_g", owner_user_id = "owner", title = "Garnet rollout", description = "garnet rollout chain", source_revision = 1},
		{kind = "decision", id = "dec_g", chain_id = "chain_g", task_id = "task_g", owner_user_id = "owner", title = "Decision", description = "garnet rollout rejected the short timeout", source_revision = 2},
		{kind = "comment", id = "cmt_g", chain_id = "chain_other", task_id = "task_o", owner_user_id = "owner", title = "Comment", description = "garnet rollout comment", source_revision = 3},
		{kind = "memory", id = "mem_g", owner_user_id = "owner", title = "Garnet memory", description = "garnet rollout facts", source_revision = 4},
		{kind = "message", id = "msg_g", conversation_id = "chat_g", owner_user_id = "owner", title = "You", description = "garnet rollout chat", source_revision = 5},
		{kind = "topic-section", id = "ktop_g", part = 1, owner_user_id = "owner", title = "Garnet topic", description = "garnet rollout topic", source_revision = 6},
		{kind = "task", id = "task_foreign", chain_id = "chain_f", task_id = "task_foreign", owner_user_id = "stranger", title = "Garnet", description = "garnet rollout of someone else", source_revision = 7},
	}
	for doc in docs do if !testing.expect(t, task_chain_search_index_upsert(&state.index, doc)) do return

	run :: proc(state: ^Task_Chain_Search_State, scope, payload: string) -> (string, bool) {
		consent, _ := json.marshal(vault.Control_Consent{scope = scope})
		return bridge_mcp_recall({operation = "recall", tool = "recall.search", consent = string(consent), payload = payload}, "owner", state)
	}
	has :: proc(text: string, ids: ..string) -> bool {for id in ids do if !strings.contains(text, id) do return false;return true}
	all := "mcp:chains mcp:tasks:read mcp:memories:read"
	text, ok := run(&state, all, `{"query":"garnet rollout","kinds":["chain","task","comment","memory"],"limit":20}`)
	testing.expect(t, ok && has(text, "chain_g", "dec_g", "task_g", "cmt_g", "mem_g", `"kind":"chain"`, `"kind":"decision"`), text)
	for hidden in ([]string{"msg_g", "ktop_g", "task_foreign", "model_fingerprint"}) do testing.expect(t, !strings.contains(text, hidden), text)

	text, ok = run(&state, all, `{"query":"garnet rollout","kinds":["task"],"limit":20}`)
	testing.expect(t, ok && has(text, "dec_g") && !has(text, "cmt_g") && !has(text, "mem_g"), text)
	text, ok = run(&state, all, `{"query":"garnet rollout","kinds":["task","comment"],"chain_id":"chain_other","limit":20}`)
	testing.expect(t, ok && has(text, "cmt_g") && !has(text, "dec_g"), text)

	// The bridge refuses a kind outside the signed consent, whatever the hub asks.
	_, ok = run(&state, "mcp:chains mcp:tasks:read", `{"query":"garnet rollout","kinds":["memory"],"limit":5}`)
	testing.expect(t, !ok)
	for kind in ([]string{"message", "topic"}) {
		_, ok = run(&state, all, strings.concatenate({`{"query":"garnet rollout","kinds":["`, kind, `"],"limit":5}`}))
		testing.expect(t, !ok, kind)
	}
	// With the chat and topic consents both are found, with what opens them.
	text, ok = run(&state, "mcp:chains mcp:tasks:read mcp:messages:read mcp:topics:open", `{"query":"garnet rollout","kinds":["message","topic"],"limit":20}`)
	testing.expect(t, ok && has(text, `"id":"msg_g"`, `"conversation_id":"chat_g"`, `"kind":"topic"`, `"id":"ktop_g"`) && !has(text, "dec_g"), text)

	// A locked index answers with the reason, not a bare empty list.
	state.vault_locked = true
	text, ok = run(&state, all, `{"query":"garnet rollout","kinds":["task"],"limit":5}`)
	testing.expect(t, ok && has(text, "vault_locked") && !has(text, "dec_g"), text)
}
