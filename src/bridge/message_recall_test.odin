package main

import "core:fmt"
import "core:encoding/json"
import vault "odin_test:lib/vault"
import "core:strings"
import "core:sync"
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

@(test)
message_recall_pty_and_acp_attach_to_realistic_unread_inputs :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	question :: "Before we retry the zircon multiplexer handshake, how should we verify the transport generation?"
	topic :: "ktop_recovery:section:1"
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id="ktop_recovery",part=1,owner_user_id="owner",project_id="proj_here",template_id="tmpl_here",
		 title="Zircon multiplexer handshake",description="Verify the transport generation before retrying."},
		{kind="topic-section",id="ktop_other",part=1,owner_user_id="owner",project_id="proj_other", title="Zircon multiplexer handshake"},
		{kind="task",id="task_a",owner_user_id="owner",title="Normalizing manifest keys"},
		{kind="task",id="task_b",owner_user_id="owner",title="Locating the test fixtures"},
		{kind="task",id="task_c",owner_user_id="owner",title="Rendering attachment cards"},
		{kind="task",id="task_d",owner_user_id="owner",title="Measuring clip boundaries"},
		{kind="task",id="task_e",owner_user_id="owner",title="Updating package metadata"},
	})) { return }
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	sealed, sealed_ok := vault.seal_string(question, &kr, context.temp_allocator)
	if !testing.expect(t, sealed_ok) do return
	wire := fmt.tprintf(`{{"data":{{"mode":"inbox_unread","conversation":{{"conversation_id":"chat_pty","agent_instance_id":"inst_pty"}},
		"recall_scope":{{"conversation_id":"chat_pty","project_id":"proj_here","template_id":"tmpl_here"}},
		"messages":[{{"message_id":"msg_pty","direction":"user_to_agent","message_status":"complete","metadata":{{}},"body":"%s"}}]}}}}`, sealed)
	deadline := time.tick_add(time.tick_now(), time.Second)
	pty := bridge_chat_attach_recall_via(wire, "inst_pty", "owner", &kr, &state, deadline)
	data, _ := acp_event_object(pty)["data"].(json.Object)
	rows, _ := data["messages"].(json.Array)
	if !testing.expect(t, len(rows) == 1) do return
	row, _ := rows[0].(json.Object)
	testing.expect_value(t, acp_event_string(row, "body"), sealed)
	hint := acp_event_string(row, "context_you_may_need")
	testing.expect(t, strings.contains(hint, topic) && !strings.contains(hint, "ktop_other"))
	testing.expect_value(t, bridge_chat_attach_recall_via(wire, "inst_pty", "owner", &kr, &state, deadline), wire)
	testing.expect_value(t, bridge_chat_attach_recall_via(wire, "inst_wrong", "owner", &kr, &state, deadline), wire)

	row["message_id"] = json.String("msg_acp")
	query: string
	opened, ok := acp_chat_input_text(row, &kr, recall_body=&query)
	if !testing.expect(t, ok) do return
	testing.expect_value(t, query, question)
	testing.expect(t, strings.contains(opened, question))
	check_queue :: proc(chat: ^ACP_Chat, id, text: string, voice: bool) -> bool {
		return id == "msg_acp" && strings.contains(text, question) &&
			strings.contains(text, "\n\nContext you may need\n") && strings.contains(text, topic) &&
			!strings.contains(text, "ktop_other")
	}
	audience := Recall_Audience{conversation_id="chat_acp",project_id="proj_here",template_id="tmpl_here"}
	testing.expect(t, acp_chat_queue_recalled_input(nil, row, opened, query, false, &state, true, "owner", audience, deadline, check_queue))
	testing.expect_value(t, bridge_message_recall(&state, true, "owner", "Go ahead, thanks.", "", "", audience, deadline), "")
}

@(test)
message_recall_copied_topic_citation_uses_scoped_key :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id="ktop_lookuponly",part=1,owner_user_id="owner",project_id="project_a",template_id="role_a",
		 title="Locking the checkpoint handle",description="Warm the schema before a passive checkpoint."},
		{kind="topic-section",id="ktop_lookuponly",part=2,owner_user_id="owner",project_id="project_a",template_id="role_b",
		 title="Other role",description="Never show this to role A."},
	})) { return }
	cite :: "ktop_lookuponly:section:1"
	lex, ok := recall_index_arm(&state.index, cite, {owner="owner",kinds="topic-section",viewer_project="project_a",viewer_template="role_a"}, 1, .Lexical)
	defer task_chain_search_hits_destroy(lex)
	testing.expect(t, ok && len(lex) == 0, "fixture citation must not match indexed prose")
	deadline := time.tick_add(time.tick_now(), time.Second)
	viewer := Recall_Audience{project_id="project_a",template_id="role_a",conversation_id="chat_own"}
	block := bridge_message_recall(&state, true, "owner", cite, "", "", viewer, deadline)
	testing.expect(t, strings.contains(block, cite) && strings.contains(block, "Warm the schema"))
	testing.expect(t, !strings.contains(block, "Other role"))
	testing.expect_value(t, bridge_message_recall(&state, true, "owner", cite, "", "", viewer, deadline), "")
	viewer.conversation_id = "chat_new"
	testing.expect_value(t, bridge_message_recall(&state, true, "owner", "ktop_lookuponly:section:2", "", "", viewer, deadline), "")
	viewer.project_id = "project_other"
	testing.expect_value(t, bridge_message_recall(&state, true, "owner", cite, "", "", viewer, deadline), "")
}

@(test)
message_recall_attaches_when_busy_index_releases_within_budget :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id="ktop_busy",part=1,owner_user_id="owner",title="Tungsten recovery",description="Use the alternate drain."},
	})) { return }
	// Simulate the current writer releasing during the first retry interval.
	// No threads or wall-clock sleep are needed to order that release.
	state.ready = false
	sync.rw_mutex_lock(&state.mutex)
	defer if !state.ready do sync.rw_mutex_unlock(&state.mutex)
	release :: proc(s: ^Task_Chain_Search_State, _: time.Duration) {
		if !s.ready {
			s.ready = true
			sync.rw_mutex_unlock(&s.mutex)
		}
	}
	trace: Recall_Delivery_Trace
	block := bridge_message_recall(&state, true, "owner", "tungsten", "", "", {conversation_id="chat_ready"},
		time.tick_add(time.tick_now(), RECALL_MESSAGE_BUDGET), trace=&trace, pause=release)
	testing.expect(t, state.ready && trace.attached == 1 && strings.contains(block, "ktop_busy:section:1"))
}
