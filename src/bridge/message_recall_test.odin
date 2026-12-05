package main

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
message_recall_filters_fused_scores_before_capping :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	opened: bool
	state.index, opened = task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_set_vault_locked(&state, true)
	state.index.recall_ready = true
	audience := Recall_Audience{conversation_id="chat_here", chain_id="chain_here"}
	rows := [?]Task_Chain_Search_Document{
		{kind="message", id="msg_weak", description="chalcedony", owner_user_id="owner", conversation_id="chat_here"},
		{kind="message", id="msg_current", description="hematite", owner_user_id="owner", conversation_id="chat_here",
			chain_id="chain_here", updated_at="2099-01-01T00:00:00Z"},
	}
	for row in rows {
		if !testing.expect(t, task_chain_search_index_upsert(&state.index, row)) do return
	}
	now := time.now()
	unfiltered, ok := recall_message_candidates(&state.index, "owner", "chalcedony unavailable", "", "", audience, now, 0, nil)
	defer task_chain_search_hits_destroy(unfiltered)
	if !testing.expect(t, ok && len(unfiltered) == 1) do return
	at_boundary, found := recall_message_candidates(&state.index, "owner", "chalcedony unavailable", "", "",
		audience, now, unfiltered[0].score, nil)
	defer task_chain_search_hits_destroy(at_boundary)
	testing.expect(t, found && len(at_boundary) == 0, "equal fused scores do not qualify")
	deadline := time.tick_add(time.tick_now(), time.Second)
	testing.expect_value(t, bridge_message_recall(&state, true, "owner", "chalcedony unavailable", "", "", audience, deadline), "")
	got := bridge_message_recall(&state, true, "owner", "hematite", "", "", audience, deadline)
	testing.expect(t, strings.contains(got, "msg_current"))
}

@(test)
message_recall_caps_and_dedupes_by_conversation_until_vault_lock :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	open_fixture :: proc(s: ^Task_Chain_Search_State) -> bool {
		opened: bool
		s.index, opened = task_chain_search_index_open()
		if !opened do return false
		s.index.recall_ready = true
		for i in 0..<5 {
			if !task_chain_search_index_upsert(&s.index, {
				kind="topic-section", id=fmt.tprintf("ktop_%d", i), part=1,
				title="Hematite recovery", description="Always check the drain.",
				owner_user_id="owner", project_id="proj_shared", updated_at="2099-01-01T00:00:00Z",
			}) { return false }
		}
		return true
	}
	if !testing.expect(t, open_fixture(&state)) do return
	first_audience := Recall_Audience{project_id="proj_shared", conversation_id="chat_first"}
	second_audience := Recall_Audience{project_id="proj_shared", conversation_id="chat_second"}
	deliver :: proc(s: ^Task_Chain_Search_State, a: Recall_Audience, max_bytes: int = max(int)) -> string {
		return bridge_message_recall(s, true, "owner", "hematite", "", "", a, time.tick_add(time.tick_now(), time.Second), max_bytes)
	}
	testing.expect_value(t, deliver(&state, first_audience, 1), "")
	first := deliver(&state, first_audience)
	testing.expect_value(t, strings.count(first, "\n- "), RECALL_MESSAGE_ITEMS)
	testing.expect(t, strings.contains(first, "ktop_0:section:1"))
	testing.expect_value(t, deliver(&state, second_audience), first)
	second := deliver(&state, first_audience)
	testing.expect_value(t, strings.count(second, "\n- "), 2)
	testing.expect(t, !strings.contains(second, "ktop_0:section:1"))
	for i in 0..<5 {
		cite := fmt.tprintf("ktop_%d:section:1", i)
		testing.expect(t, !(strings.contains(first, cite) && strings.contains(second, cite)))
	}

	// An unlocked keyring refresh invalidates the index but does not end the
	// conversation's dedupe history. A rebuilt index must still skip old IDs.
	task_chain_search_set_vault_locked(&state, false)
	if !testing.expect(t, open_fixture(&state)) do return
	testing.expect_value(t, deliver(&state, first_audience), "")

	task_chain_search_set_vault_locked(&state, true)
	testing.expect(t, state.message_recall_seen == nil)
	testing.expect_value(t, deliver(&state, first_audience), "")
	task_chain_search_set_vault_locked(&state, false)
	if !testing.expect(t, open_fixture(&state)) do return
	testing.expect_value(t, deliver(&state, first_audience), first)
}
