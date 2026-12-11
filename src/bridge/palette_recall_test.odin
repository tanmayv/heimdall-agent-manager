package main

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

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

@(test)
task_chain_search_cancel_registry_is_owner_scoped_and_expires :: proc(t: ^testing.T) {
	now: i64 = 1_900_000_000_000
	task_chain_search_cancel_note("cancel_owner_a", "cancel_req_1", now)
	testing.expect(t, task_chain_search_cancel_requested("cancel_owner_a", "cancel_req_1", now + 1))
	testing.expect(t, !task_chain_search_cancel_requested("cancel_owner_b", "cancel_req_1", now + 1), "another owner cannot cancel it")
	testing.expect(t, !task_chain_search_cancel_requested("cancel_owner_a", "cancel_req_2", now + 1))
	testing.expect(t, !task_chain_search_cancel_requested("", "", now + 1))
	testing.expect(t, !task_chain_search_cancel_requested("cancel_owner_a", "cancel_req_1", now + contracts.TASK_CHAIN_SEARCH_CANCEL_TTL_MS + 1), "forgotten after the TTL")

	// The reader-side handler ignores frames for another bridge or without ids.
	daemon := bridge_config.daemon_id
	other := fmt.tprintf(`{{"type":"task_chain_search_cancel","bridge_id":"%s-other","owner_user_id":"cancel_owner_c","request_id":"cancel_req_3"}}`, daemon)
	bridge_task_chain_search_handle_cancel(nil, other)
	testing.expect(t, !task_chain_search_cancel_requested("cancel_owner_c", "cancel_req_3"))
	ours := fmt.tprintf(`{{"type":"task_chain_search_cancel","bridge_id":"%s","owner_user_id":"cancel_owner_c","request_id":"cancel_req_3"}}`, daemon)
	bridge_task_chain_search_handle_cancel(nil, ours)
	testing.expect(t, task_chain_search_cancel_requested("cancel_owner_c", "cancel_req_3"))
	spec, known := bridge_command_spec(contracts.TASK_CHAIN_SEARCH_CANCEL_COMMAND)
	testing.expect(t, known && !spec.queued, "cancel runs on the reader, ahead of queued searches")
}

@(test)
task_chain_search_cancelled_requests_are_skipped :: proc(t: ^testing.T) {
	// A queued search the owner cancelled answers `cancelled` before it opens the
	// envelope or reads the keyring (which would otherwise answer vault_locked).
	daemon := bridge_config.daemon_id
	expires := time.to_unix_nanoseconds(time.now()) / 1_000_000 + 4_000
	task_chain_search_cancel_note("cancel_owner_d", "cancel_req_4")
	command := fmt.tprintf(`{{"type":"task_chain_search","command_id":"cmd_cancel_skip","bridge_id":"%s","owner_user_id":"cancel_owner_d","request_id":"cancel_req_4","expires_at_ms":%d,"envelope":"search:v2:e4:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="}}`, daemon, expires)
	bridge_task_chain_search_handle_command(nil, command)
	result, cached := bridge_runtime_cached_command("cmd_cancel_skip") // borrowed
	testing.expect(t, cached && strings.contains(result, "cancelled"), result)

	// A palette recall cancelled while it ran stops before querying the index.
	state, ok := palette_recall_test_state(t)
	defer task_chain_search_index_close(&state.index)
	if !ok do return
	task_chain_search_cancel_note("owner", "cancel_req_5")
	response, code := task_chain_search_recall_response(`{"op":"recall","request_id":"cancel_req_5","query":"garnet rollout","limit":10}`,
		"owner", "cancel_req_5", "bridge_1", &state, enrolled_owner = "owner")
	defer recall_feed_destroy_plain(response)
	testing.expect_value(t, code, "cancelled")
	testing.expect_value(t, response, "")
	live, live_code := task_chain_search_recall_response(`{"op":"recall","request_id":"cancel_req_6","query":"garnet rollout","limit":10}`,
		"owner", "cancel_req_6", "bridge_1", &state, enrolled_owner = "owner")
	defer recall_feed_destroy_plain(live)
	testing.expect_value(t, live_code, "")
}
