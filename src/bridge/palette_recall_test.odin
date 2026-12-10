package main

import "core:strings"
import "core:testing"

@(private = "file")
palette_recall_test_state :: proc(t: ^testing.T) -> (Task_Chain_Search_State, bool) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return {}, false
	state := Task_Chain_Search_State{index = index}
	state.index.recall_ready = true
	docs := []Task_Chain_Search_Document{
		{kind = "message", id = "msg_room", conversation_id = "chat_room", owner_user_id = "owner", title = "You", description = "garnet rollout plan for the room", source_revision = 1},
		{kind = "message", id = "msg_other", conversation_id = "chat_other", owner_user_id = "owner", title = "You", description = "garnet rollout in another conversation", source_revision = 2},
		{kind = "message", id = "msg_foreign", conversation_id = "chat_foreign", owner_user_id = "stranger", title = "Them", description = "garnet rollout owned by someone else", source_revision = 3},
		{kind = "topic-section", id = "ktop_private", project_id = "proj_private", owner_user_id = "owner", title = "Garnet notes", description = "garnet rollout runbook", source_revision = 4},
		{kind = "memory", id = "mem_garnet", owner_user_id = "owner", title = "Garnet memory", description = "garnet rollout facts", source_revision = 5},
	}
	for doc in docs do if !testing.expect(t, task_chain_search_index_upsert(&state.index, doc)) do return state, false
	return state, true
}

@(test)
palette_recall_owner_view_widens_only_the_owners_messages_and_topics :: proc(t: ^testing.T) {
	state, ok := palette_recall_test_state(t)
	defer task_chain_search_index_close(&state.index)
	if !ok do return

	// The agent path is unchanged: messages need the agent's own conversation and
	// a project-scoped topic needs a matching audience.
	agent, _ := bridge_agent_recall_rpc_via("a", `{"query":"garnet rollout","limit":10}`, "owner", &state,
		audience = {conversation_id = "chat_room"})
	defer delete(agent)
	testing.expect(t, strings.contains(agent, "msg_room"), agent)
	testing.expect(t, !strings.contains(agent, "msg_other") && !strings.contains(agent, "ktop_private"), agent)

	// The owner's palette sees every conversation and topic the owner has, never another owner's.
	response, code := task_chain_search_recall_response(`{"op":"recall","request_id":"r1","query":"garnet rollout","limit":10}`,
		"owner", "r1", "bridge_1", &state, enrolled_owner = "owner")
	defer recall_feed_destroy_plain(response)
	testing.expect_value(t, code, "")
	for want in ([?]string{`"op":"recall"`, `"bridge_id":"bridge_1"`, "msg_room", "msg_other", "ktop_private", "mem_garnet", `"conversation_id":"chat_other"`}) {
		testing.expect(t, strings.contains(response, want), want)
	}
	testing.expect(t, !strings.contains(response, "msg_foreign"), response)
	// conversation_id is set for messages only.
	testing.expect_value(t, strings.count(response, `"conversation_id"`), 2)

	scoped, scoped_code := task_chain_search_recall_response(`{"op":"recall","request_id":"r2","query":"garnet rollout","scopes":"message","limit":10}`,
		"owner", "r2", "bridge_1", &state, enrolled_owner = "owner")
	defer recall_feed_destroy_plain(scoped)
	testing.expect_value(t, scoped_code, "")
	testing.expect(t, strings.contains(scoped, "msg_other") && !strings.contains(scoped, "mem_garnet"), scoped)
}

@(test)
palette_recall_refuses_other_owners_and_agent_only_fields :: proc(t: ^testing.T) {
	state, ok := palette_recall_test_state(t)
	defer task_chain_search_index_close(&state.index)
	if !ok do return
	cases := []struct{ plain, owner, code: string }{
		{`{"op":"recall","request_id":"r","query":"garnet","limit":5}`, "stranger", "invalid_envelope"},
		{`{"op":"recall","request_id":"r","query":"garnet","limit":5,"near_task_id":"task_x"}`, "owner", "invalid_envelope"},
		{`{"op":"recall","request_id":"r","query":"garnet","limit":5,"include_archived":true}`, "owner", "invalid_envelope"},
		{`{"op":"recall","request_id":"r","query":"g","limit":5}`, "owner", "query_too_short"},
		{`{"op":"recall","request_id":"r","query":"garnet"}`, "owner", "limit_exceeded"},
		{`{"op":"recall","request_id":"r","query":"garnet","limit":21}`, "owner", "limit_exceeded"},
		{`{"op":"recall","request_id":"r","query":"vault:v2:abc","limit":5}`, "owner", "query_too_short"},
	}
	for c in cases {
		response, code := task_chain_search_recall_response(c.plain, c.owner, "r", "bridge_1", &state, enrolled_owner = "owner")
		testing.expect_value(t, code, c.code)
		testing.expect_value(t, response, "")
	}
}
