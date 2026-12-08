package main

import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"

// REQ-HRST: a fresh agent session forgets the hints shown to its conversation;
// a resumed or compacted one keeps them.

@(private = "file")
reset_test_remember :: proc(state: ^Task_Chain_Search_State, conversation, instance: string, hits: []Task_Chain_Search_Hit) {
	sync.mutex_lock(&state.message_recall_seen_mu)
	defer sync.mutex_unlock(&state.message_recall_seen_mu)
	recall_message_remember(state, conversation, hits, instance)
}

@(private = "file")
reset_test_global_cleanup :: proc(conversation: string) {
	hint_route_test_forget(conversation)
	state := &bridge_task_chain_search_state
	sync.mutex_lock(&state.message_recall_seen_mu)
	resets := recall_message_resets_detach(&state.message_recall_resets)
	sync.mutex_unlock(&state.message_recall_seen_mu)
	recall_message_resets_destroy(&resets)
}

@(test)
message_recall_forget_drops_one_conversation :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	hits := []Task_Chain_Search_Hit{{id = "ktop_18ee000000000041:section:1"}}
	reset_test_remember(&state, "chat_a", "inst_a", hits)
	reset_test_remember(&state, "chat_b", "inst_b", hits)

	before := state.message_recall_resets.epoch
	recall_message_forget(&state, "chat_a")
	testing.expect(t, !recall_message_any_shown(&state, "chat_a", hits), "the fresh session's conversation may see the hint again")
	testing.expect(t, recall_message_any_shown(&state, "chat_b", hits), "other conversations keep their record")
	sync.mutex_lock(&state.message_recall_seen_mu)
	testing.expect(t, recall_message_reset_since(&state, "chat_a", before), "a notice reserved before the reset is from the old session")
	testing.expect(t, !recall_message_reset_since(&state, "chat_a", state.message_recall_resets.epoch), "a notice reserved after it is current")
	testing.expect(t, !recall_message_reset_since(&state, "chat_b", before))
	sync.mutex_unlock(&state.message_recall_seen_mu)

	// Shown again once; the next matching message is Already_Sent again.
	reset_test_remember(&state, "chat_a", "inst_a", hits)
	testing.expect(t, recall_message_any_shown(&state, "chat_a", hits))

	// Without a conversation id, the instance's last hinted conversation is used.
	recall_message_forget(&state, "", "inst_a")
	testing.expect(t, !recall_message_any_shown(&state, "chat_a", hits))
	epoch := state.message_recall_resets.epoch
	recall_message_forget(&state, "", "inst_unknown")
	testing.expect_value(t, state.message_recall_resets.epoch, epoch)
	recall_message_forget(&state, "chat_never_hinted")
	testing.expect(t, recall_message_any_shown(&state, "chat_b", hits))

	// A vault lock still ends every record, resets included.
	task_chain_search_set_vault_locked(&state, true)
	testing.expect(t, state.message_recall_seen == nil && state.message_recall_resets.at == nil && state.message_recall_resets.conversation == nil)
}

@(test)
message_recall_only_a_cleared_session_start_resets :: proc(t: ^testing.T) {
	cases := []struct { kind: contracts.Ext_Event_Kind, phase, source: string, want: bool } {
		{.Session, "start", "clear", true},
		{.Session, "start", "startup", false}, // a launch, reset on the launch path
		{.Session, "start", "resume", false},
		{.Session, "start", "compact", false},
		{.Session, "end", "clear", false},
		{.Tool_Start, "start", "clear", false},
	}
	for c in cases {
		ev := contracts.Ext_Event{kind = c.kind, session_phase = c.phase, session_source = c.source}
		testing.expectf(t, recall_message_session_cleared(ev) == c.want, "%v %s %s", c.kind, c.phase, c.source)
	}
}

// A delivery confirmation that lands after its conversation was reset belongs
// to the previous session and must not suppress hints in the new one.
@(test)
message_recall_late_confirmation_after_reset_is_not_remembered :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	previous := hint_route_test_begin(); defer hint_route_test_end(previous)
	instance :: "inst_hint_reset_late"
	room :: "chat_hint_reset_late"
	citation :: "ktop_18ee000000000042:section:1"
	defer reset_test_global_cleanup(room)

	stale := hint_route_test_reserve(t, instance, room, "msg_before_reset", citation)
	recall_message_forget(&bridge_task_chain_search_state, room, instance)
	bridge_hint_notice_resolved(instance, stale, true)
	testing.expect(t, !hint_route_test_seen(room, citation), "the old session's confirmation is dropped")

	current := hint_route_test_reserve(t, instance, room, "msg_after_reset", citation)
	bridge_hint_notice_resolved(instance, current, true)
	testing.expect(t, hint_route_test_seen(room, citation), "a notice reserved after the reset is remembered")
}

// A Hub launch that the ACP runtime resumes (same epoch, session load) returns
// before the spawn path and keeps the record.
@(test)
message_recall_acp_resume_keeps_sent_hints :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	instance :: "inst_hint_reset_acp_resume"
	room :: "chat_hint_reset_acp_resume"
	citation :: "ktop_18ee000000000043:section:1"
	defer reset_test_global_cleanup(room)
	saved := acp_agent_runtime.retry_launch
	defer acp_agent_runtime.retry_launch = saved
	acp_agent_runtime.retry_launch = proc(instance, launch_epoch: string, run_count: int, provider, profile: string) -> (handled, ok: bool) {
		return true, true
	}
	reset_test_remember(&bridge_task_chain_search_state, room, instance, {{id = citation}})
	command := fmt.aprintf(`{{"agent_instance_id":"%s","run_count":3,"launch_epoch":"epoch_3","instance_token":"hit_%s~epoch_3","effective_transport":"acp","provider":"future","model":"model","conversation_id":"%s"}}`, instance, instance, room)
	defer delete(command)
	ok, detail, _ := bridge_runtime_launch_agent("resume", command)
	testing.expect(t, ok, detail)
	testing.expect(t, hint_route_test_seen(room, citation), "a resumed session keeps its sent-hint record")
}
