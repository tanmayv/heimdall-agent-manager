package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:thread"
import platform "odin_test:hub/platform"
import "core:encoding/json"

test_message_recall :: proc(s: ^Task_Chain_Search_State, owner, query, omit_id, before_at: string, audience: Recall_Audience,
	deadline := time.Tick{}) -> string {
	stop := time.tick_add(time.tick_now(), RECALL_MESSAGE_BUDGET) if deadline._nsec == 0 else deadline
	trace: Recall_Delivery_Trace
	hits := recall_message_query(s, owner, query, omit_id, before_at, audience, s.vault_generation, stop, &trace)
	defer task_chain_search_hits_destroy(hits)
	count := 0
	shown: [RECALL_MESSAGE_ITEMS]Task_Chain_Search_Hit
	block := recall_message_render(s, audience.conversation_id, hits, &shown, &count)
	if count > 0 do recall_message_remember(s, audience.conversation_id, shown[:count])
	return block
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
				kind="topic-section", id=fmt.tprintf("ktop_%016x", i), part=1,
				title="Hematite recovery procedure", description="Always check the drain.",
				owner_user_id="owner", project_id="proj_shared", updated_at="2099-01-01T00:00:00Z",
			}) { return false }
		}
		return true
	}
	if !testing.expect(t, open_fixture(&state)) do return
	first_audience := Recall_Audience{project_id="proj_shared", conversation_id="chat_first"}
	second_audience := Recall_Audience{project_id="proj_shared", conversation_id="chat_second"}
	deliver :: proc(s: ^Task_Chain_Search_State, a: Recall_Audience) -> string {
		return test_message_recall(s, "owner", "hematite recovery procedure", "", "", a)
	}
	first := deliver(&state, first_audience)
	testing.expect_value(t, strings.count(first, "\n- "), RECALL_MESSAGE_ITEMS)
	testing.expect(t, strings.contains(first, "ktop_0000000000000000:section:1"))
	testing.expect_value(t, deliver(&state, second_audience), first)
	second := deliver(&state, first_audience)
	testing.expect_value(t, strings.count(second, "\n- "), 2)
	testing.expect(t, !strings.contains(second, "ktop_0000000000000000:section:1"))
	for i in 0..<5 {
		cite := fmt.tprintf("ktop_%016x:section:1", i)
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
message_recall_copied_topic_citation_uses_scoped_key :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id="ktop_18ee000000000011",part=1,owner_user_id="owner",project_id="project_a",template_id="role_a",
		 title="Locking the checkpoint handle",description="Warm the schema before a passive checkpoint."},
		{kind="topic-section",id="ktop_18ee000000000011",part=2,owner_user_id="owner",project_id="project_a",template_id="role_b",
		 title="Other role",description="Never show this to role A."},
	})) { return }
	cite :: "ktop_18ee000000000011:section:1"
	lex, ok := recall_index_arm(&state.index, cite, {owner="owner",kinds="topic-section",viewer_project="project_a",viewer_template="role_a"}, 1, .Lexical)
	defer task_chain_search_hits_destroy(lex)
	testing.expect(t, ok && len(lex) == 0, "fixture citation must not match indexed prose")
	viewer := Recall_Audience{project_id="project_a",template_id="role_a",conversation_id="chat_own"}
	block := test_message_recall(&state, "owner", cite, "", "", viewer)
	testing.expect(t, strings.contains(block, cite) && strings.contains(block, "Warm the schema"))
	testing.expect(t, !strings.contains(block, "Other role"))
	testing.expect_value(t, test_message_recall(&state, "owner", cite, "", "", viewer), "")
	viewer.conversation_id = "chat_new"
	testing.expect_value(t, test_message_recall(&state, "owner", "ktop_18ee000000000011:section:2", "", "", viewer), "")
	viewer.project_id = "project_other"
	testing.expect_value(t, test_message_recall(&state, "owner", cite, "", "", viewer), "")
}


@(test)
message_recall_relevance_rejects_incidental_and_legacy_hits :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id="ktop_18ee000000000001",part=1,owner_user_id="owner",title="Zircon multiplexer handshake"},
		{kind="topic-section",id="ktop_18ee000000000002",part=1,owner_user_id="owner",title="Zircon gem grading"},
		{kind="topic-section",id="ktop_legacy",part=1,owner_user_id="owner",title="Zircon multiplexer handshake"},
		{kind="task",id="r10",owner_user_id="owner",chain_id="chain_old",title="Zircon multiplexer handshake"},
		{kind="task",id="ac_assign",owner_user_id="owner",chain_id="chain_old",title="Zircon multiplexer handshake"},
		{kind="task",id="t_rca",owner_user_id="owner",chain_id="chain_old",title="Zircon multiplexer handshake"},
	})) { return }
	audience := Recall_Audience{conversation_id="chat_here"}
	block := test_message_recall(&state, "owner", "Zircon multiplexer handshake", "", "", audience)
	testing.expect(t, strings.contains(block, "ktop_18ee000000000001:section:1"))
	testing.expect_value(t, strings.count(block, "\n- "), 1)
	testing.expect_value(t, test_message_recall(&state, "owner", "Zircon sapphire", "", "", audience), "")
	selection := prompt_recall_select(&state, "Zircon multiplexer handshake", "owner", {chain="chain_here",task="task_here"},
			false, time.now(), time.Second)
	defer prompt_recall_destroy(&selection)
	testing.expect(t, selection.available && len(selection.prior) == 1 && selection.prior[0].id == "ktop_18ee000000000001:section:1")
}

@(test)
message_recall_hint_queue_expires_and_keeps_agents_independent :: proc(t: ^testing.T) {
	q := Recall_Hint_Queue{accepting=true, entries=make([dynamic]Recall_Hint_Entry, 0, RECALL_HINT_CAPACITY, runtime.default_allocator())}
	defer delete(q.entries)
	defer bridge_hint_wipe(&q, false)
	tick := time.tick_now()
	now, _ := time.rfc3339_to_time_utc("2026-07-22T00:00:30Z")
	make_req :: proc(instance, message: string, tick: time.Tick, stamp := "2026-07-22T00:00:29Z") -> Recall_Hint_Request {
		return {instance, instance, message, stamp, tick, 0}
	}
	_, a := bridge_hint_offer(&q, make_req("inst_a", "msg_expired", tick, "2026-07-22T00:00:00Z"))
	_, b := bridge_hint_offer(&q, make_req("inst_a", "msg_elapsed", time.tick_add(tick,-RECALL_HINT_MAX_AGE)))
	_, c := bridge_hint_offer(&q, make_req("inst_a", "msg_1", tick))
	_, d := bridge_hint_offer(&q, make_req("inst_a", "msg_2", tick))
	_, e := bridge_hint_offer(&q, make_req("inst_b", "msg_3", tick))
	duplicate, again := bridge_hint_offer(&q, make_req("inst_a", "msg_1", tick))
	testing.expect(t, a && b && c && d && e && !again && duplicate == .Duplicate)
	one, first := bridge_hint_take(&q, now, tick)
	two, second := bridge_hint_take(&q, now, tick)
	testing.expect(t, first && second && one.message == "msg_1" && two.message == "msg_3")
	_, third := bridge_hint_take(&q, now, tick)
	testing.expect(t, !third)
	bridge_hint_finish(&q, one.serial)
	three, after := bridge_hint_take(&q, now, tick)
	testing.expect(t, after && three.message == "msg_2")
}

@(test)
message_recall_reply_and_vault_lock_cancel_volatile_delivery :: proc(t: ^testing.T) {
	q := Recall_Hint_Queue{accepting=true, entries=make([dynamic]Recall_Hint_Entry, 0, RECALL_HINT_CAPACITY, runtime.default_allocator())}
	defer delete(q.entries)
	defer bridge_hint_wipe(&q, false)
	tick := time.tick_now()
	stamp := platform.format_rfc3339_utc(time.now())
	_, accepted := bridge_hint_offer(&q, {"inst_a", "chat_a", "msg_a", stamp, tick, 0})
	req, took := bridge_hint_take(&q, time.now(), tick)
	testing.expect(t, accepted && took && bridge_hint_reserve(&q, req.serial, {{id="memory_example"}}))
	bridge_hint_note_reply("inst_b", &q)
	testing.expect(t, bridge_hint_ticket(&q, req.serial))
	bridge_hint_note_reply("inst_a", &q)
	testing.expect(t, !bridge_hint_ticket(&q, req.serial))
	_, accepted = bridge_hint_offer(&q, {"inst_b", "chat_b", "msg_b", stamp, tick, 0})
	req, took = bridge_hint_take(&q, time.now(), tick)
	testing.expect(t, accepted && took && bridge_hint_reserve(&q, req.serial, {{id="memory_example"}}))
	bridge_hint_wipe(&q, false)
	testing.expect(t, !bridge_hint_ticket(&q, req.serial) && len(q.entries) == 0)
}

@(test)
message_recall_authoritative_reply_and_non_user_rows_are_ignored :: proc(t: ^testing.T) {
	wire :: `{"conversation":{"conversation_id":"chat_a","agent_instance_id":"inst_a"},"messages":[
	{"direction":"agent_to_user","message_status":"complete","message_id":"msg_reply","created_at":"2026-07-22T00:00:01Z"},
	{"direction":"agent_to_agent","message_status":"complete","message_id":"msg_peer","created_at":"2026-07-22T00:00:00Z"},
	{"direction":"system","message_status":"complete","message_id":"msg_system","created_at":"2026-07-22T00:00:00Z"},
	{"direction":"user_to_agent","message_status":"transcribing","message_id":"msg_pending","created_at":"2026-07-22T00:00:00Z"},
	{"direction":"user_to_agent","message_status":"complete","message_type":"previous_context","message_id":"msg_handoff","created_at":"2026-07-22T00:00:00Z"},
	{"direction":"user_to_agent","message_status":"complete","message_id":"msg_user","body":"sealed","created_at":"2026-07-22T00:00:00Z"}]}`
	data := acp_event_object(wire)
	req := Recall_Hint_Request{instance="inst_a", conversation="chat_a", message="msg_user"}
	row, replied := bridge_hint_find_message(data, req)
	testing.expect(t, row == nil && replied == .Replied)
	for id in ([?]string{"msg_peer","msg_system","msg_pending","msg_handoff"}) {
		req.message = id
		row, reason := bridge_hint_find_message(data, req)
		testing.expect(t, row == nil && reason == .Missing_Message)
	}
	rows := data["messages"].(json.Array)
	ordered_remove(&rows, 0)
	data["messages"] = rows
	req.message = "msg_user"
	after, found := bridge_hint_find_message(data, req)
	testing.expect(t, found == .Sent && acp_event_string(after, "body") == "sealed")
}

@(test)
message_recall_shared_index_allows_another_reader_and_deadline_is_local :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id="ktop_18ee000000000001",part=1,owner_user_id="owner",title="Hematite recovery procedure"},
	})) { return }
	Run :: struct {
		state: ^Task_Chain_Search_State,
		found: int,
	}
	job := Run{state=&state}
	sync.rw_mutex_shared_lock(&state.mutex)
	worker := thread.create_and_start_with_poly_data(&job, proc(job: ^Run) {
		trace: Recall_Delivery_Trace
		hits := recall_message_query(job.state, "owner", "Hematite recovery procedure", "", "", {conversation_id="chat_a"},
			0, time.tick_add(time.tick_now(), time.Second), &trace)
		job.found = len(hits)
		task_chain_search_hits_destroy(hits)
	})
	thread.join(worker)
	thread.destroy(worker)
	sync.rw_mutex_shared_unlock(&state.mutex)
	testing.expect_value(t, job.found, 1)
	trace: Recall_Delivery_Trace
	mock_embed :: proc(_: ^Task_Chain_Search_State, _: string, _: []f32, _: time.Tick) -> Recall_Query_Vector {
		panic("expired query must not invoke embedding")
	}
	hits := recall_message_query(&state, "owner", "Hematite recovery procedure", "", "", {conversation_id="chat_a"}, 0, time.tick_now(), &trace, mock_embed)
	defer task_chain_search_hits_destroy(hits)
	testing.expect(t, len(hits) == 0 && trace.status == .Deadline)
}

@(test)
message_recall_enqueue_does_not_wait_for_busy_worker :: proc(t: ^testing.T) {
	q := Recall_Hint_Queue{accepting=true, entries=make([dynamic]Recall_Hint_Entry, 0, RECALL_HINT_CAPACITY, runtime.default_allocator())}
	defer delete(q.entries)
	defer bridge_hint_wipe(&q, false)
	req := Recall_Hint_Request{instance="inst_a",conversation="chat_a",message="msg_a",queued=time.tick_now()}
	// This lock would deadlock a synchronous admission, just as a worker
	// waiting on recall would stall input delivery if it were inline.
	sync.mutex_lock(&q.mu)
	result, accepted := bridge_hint_offer(&q, req)
	sync.mutex_unlock(&q.mu)
	testing.expect(t, !accepted && result == .Contended)
}


@(test)
message_recall_quote_json_is_not_the_users_recall_query :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id="ktop_18ee000000000010",part=1,owner_user_id="owner",title="Zircon multiplexer handshake"},
	})) { return }
	audience := Recall_Audience{conversation_id="chat_current"}
	wrapped_tail :: "\n\nQuoted context (source material):\n```json\n{\"selectedText\":\"Zircon multiplexer handshake\"}\n```"
	testing.expect_value(t, test_message_recall(&state,"owner","Plan approved." + wrapped_tail,"","",audience), "")
	positive := test_message_recall(&state,"owner","Zircon multiplexer handshake" + wrapped_tail,"","",audience)
	testing.expect(t, strings.contains(positive,"ktop_18ee000000000010:section:1"))
}

@(test)
message_recall_pty_notification_age_precedes_every_worker_fetch :: proc(t: ^testing.T) {
	q := Recall_Hint_Queue{accepting=true, entries=make([dynamic]Recall_Hint_Entry, 0, RECALL_HINT_CAPACITY, runtime.default_allocator())}
	defer delete(q.entries)
	defer bridge_hint_wipe(&q,false)
	now := time.now()
	tick := time.tick_now()
	for stamp, i in ([?]string{platform.format_rfc3339_utc(time.time_add(now,-40*time.Second)), "", "2026-07-22T00:00:00Z extra"}) {
		req := Recall_Hint_Request{"inst_late","chat_late",fmt.tprintf("msg_%d",i),stamp,tick,0}
		_, admitted := bridge_hint_offer(&q, req)
		testing.expect(t, admitted)
		_, picked := bridge_hint_take(&q,now,tick)
		testing.expect(t, !picked,"re-admitting an old message cannot reset its clock")
		never_fetch :: proc(_: Recall_Hint_Request, _: Bridge_Local_Agent_Token_Record) -> (json.Object, Recall_Hint_Result) {
			panic("expired notice made a history fetch")
		}
		query_ms:time.Duration
		trace:Recall_Delivery_Trace
		testing.expect_value(t,bridge_hint_process(req,&query_ms,&trace,never_fetch),Recall_Hint_Result.Expired)
	}
}

@(thread_local) hint_test_drop_counts: [Recall_Hint_Result]u64

@(test)
message_recall_admission_rejections_are_emitted_by_the_worker :: proc(t: ^testing.T) {
	q := Recall_Hint_Queue{accepting=true, trace_rejections=true,
		entries=make([dynamic]Recall_Hint_Entry,0,RECALL_HINT_CAPACITY,runtime.default_allocator())}
	defer delete(q.entries)
	defer bridge_hint_wipe(&q,false)
	tick := time.tick_now()
	for i in 0..<RECALL_HINT_CAPACITY {
		_, accepted := bridge_hint_offer(&q,{"inst","chat",fmt.tprintf("msg_%d",i),"",tick,0})
		if !testing.expect(t,accepted) do return
	}
	dup, _ := bridge_hint_offer(&q,{"inst","chat","msg_0","",tick,0})
	full, _ := bridge_hint_offer(&q,{"inst","chat","msg_new","",tick,0})
	sync.mutex_lock(&q.mu)
	busy, _ := bridge_hint_offer(&q,{"inst","chat","msg_busy","",tick,0})
	sync.mutex_unlock(&q.mu)
	testing.expect(t,dup==.Duplicate && full==.Full && busy==.Contended)
	sink :: proc(req: Recall_Hint_Request, queued, query_time: time.Duration, candidates: int, reason: Recall_Hint_Result) {
		if req.serial > 0 && req.message == "" && queued == 0 && query_time == 0 && candidates == 0 do hint_test_drop_counts[reason] += 1
	}
	hint_test_drop_counts = {}
	bridge_hint_drain_rejections(&q,sink)
	bridge_hint_drain_rejections(&q,sink)
	testing.expect_value(t,hint_test_drop_counts[.Duplicate],u64(1))
	testing.expect_value(t,hint_test_drop_counts[.Full],u64(1))
	testing.expect_value(t,hint_test_drop_counts[.Contended],u64(1))
}

@(test)
message_recall_skips_short_messages_before_any_lookup :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id="ktop_18ee000000000021",part=1,owner_user_id="owner",title="Continue the deploy"},
		{kind="topic-section",id="ktop_18ee000000000022",part=1,owner_user_id="owner",title="Zircon multiplexer handshake"},
	})) { return }
	never_embed :: proc(_: ^Task_Chain_Search_State, _: string, _: []f32, _: time.Tick) -> Recall_Query_Vector {
		panic("a short message must not invoke embedding")
	}
	audience := Recall_Audience{conversation_id="chat_short"}
	quote :: "\n\nQuoted context (source material):\n```json\n{\"selectedText\":\"Zircon multiplexer handshake timeout recovery\"}\n```"
	for short in ([?]string{"ok", "yes please", "continue with the deploy.", "lets test recall is messages and tasks.md?",
		"Zircon multiplexer", "go ahead" + quote}) {
		trace: Recall_Delivery_Trace
		hits := recall_message_query(&state, "owner", short, "", "", audience, 0, time.tick_add(time.tick_now(), time.Second), &trace, never_embed)
		testing.expectf(t, len(hits) == 0 && trace.status == .Too_Short, "%q: status %v", short, trace.status)
		task_chain_search_hits_destroy(hits)
	}
	// Substantive text and a copied citation still reach both arms.
	for query in ([?]string{"Zircon multiplexer handshake", "ktop_18ee000000000022:section:1"}) {
		trace: Recall_Delivery_Trace
		hits := recall_message_query(&state, "owner", query, "", "", audience, 0, time.tick_add(time.tick_now(), time.Second), &trace)
		testing.expectf(t, trace.status == .Ready && len(hits) == 1 && hits[0].id == "ktop_18ee000000000022:section:1",
			"%q: status %v hits %d", query, trace.status, len(hits))
		task_chain_search_hits_destroy(hits)
	}
	testing.expect(t, recall_message_substantive("Does nix develop hang on the Nix store lock, and may I remove the lock?"))
	testing.expect(t, !recall_message_substantive("please continue, thanks"))
}

MESSAGE_WORK_TASK :: "task_18f3968b4981dbbb"
MESSAGE_WORK_OTHER_PROJECT :: "task_18f3968b4981dbbc"
MESSAGE_WORK_OTHER_OWNER :: "task_18f3968b4981dbbd"
MESSAGE_WORK_COMMENT :: "cmt_18f3968b4981dbbe"
MESSAGE_WORK_FOREIGN_MSG :: "msg_18f3968b4981dbbf"
MESSAGE_WORK_COMMENT_OTHER_PROJECT :: "cmt_18f3968b4981dbc0"
MESSAGE_WORK_COMMENT_OTHER_OWNER :: "cmt_18f3968b4981dbc1"
MESSAGE_WORK_TOPIC_A :: "ktop_18f3968b4981dbc2:section:1"
MESSAGE_WORK_TOPIC_B :: "ktop_18f3968b4981dbc3:section:1"
// Three useful terms (watermark, quorum, replicas) that every fixture row
// carries, so the unchanged message-time evidence gate admits them lexically.
MESSAGE_WORK_QUERY :: "did you get any reference of the watermark quorum replicas?"

message_recall_work_fixture :: proc(state: ^Task_Chain_Search_State) -> bool {
	text :: "Watermark check quorum needs three replicas before compaction"
	rows := make([dynamic]Task_Chain_Search_Document, context.temp_allocator)
	append(&rows, ..[]Task_Chain_Search_Document{
		{kind="task-chain",id="chain_other",owner_user_id="owner",project_id="proj_a",title="Storage hardening"},
		{kind="task",id=MESSAGE_WORK_TASK,task_id=MESSAGE_WORK_TASK,owner_user_id="owner",chain_id="chain_other",project_id="proj_a",
		 title="Design the watermark check quorum",description=text,updated_at="2026-12-01T00:00:00Z"},
		{kind="handoff",id=MESSAGE_WORK_TASK,task_id=MESSAGE_WORK_TASK,attempt_no=1,owner_user_id="owner",chain_id="chain_other",project_id="proj_a",
		 description="Watermark check quorum shipped: quorum of three replicas, checked on every compaction",updated_at="2026-12-01T00:00:00Z"},
		{kind="decision",id=MESSAGE_WORK_TASK,task_id=MESSAGE_WORK_TASK,attempt_no=1,part=1,owner_user_id="owner",chain_id="chain_other",project_id="proj_a",
		 description="Watermark check quorum is three because two replicas split",updated_at="2026-12-01T00:00:00Z"},
		{kind="comment",id=MESSAGE_WORK_COMMENT,task_id=MESSAGE_WORK_TASK,owner_user_id="owner",chain_id="chain_other",project_id="proj_a",
		 description="Watermark check quorum flaked once when one of the replicas lagged",updated_at="2026-12-01T00:00:00Z"},
		// The same owner's work in another project: hinted too (REQ-HINT-2b).
		// Newer than proj_a's rows, so only the closeness boost puts proj_a first.
		{kind="task-chain",id="chain_b",owner_user_id="owner",project_id="proj_b",title="Other project"},
		{kind="task",id=MESSAGE_WORK_OTHER_PROJECT,task_id=MESSAGE_WORK_OTHER_PROJECT,owner_user_id="owner",chain_id="chain_b",project_id="proj_b",
		 title="Design the watermark check quorum",description=text,updated_at="2026-12-02T00:00:00Z"},
		{kind="comment",id=MESSAGE_WORK_COMMENT_OTHER_PROJECT,task_id=MESSAGE_WORK_OTHER_PROJECT,owner_user_id="owner",chain_id="chain_b",project_id="proj_b",
		 description="Watermark check quorum flaked once when one of the replicas lagged",updated_at="2026-12-02T00:00:00Z"},
		// Topic sections keep viewer-project scoping.
		{kind="topic-section",id="ktop_18f3968b4981dbc2",part=1,owner_user_id="owner",project_id="proj_a",
		 title="Watermark check quorum runbook",description=text,updated_at="2026-12-01T00:00:00Z"},
		{kind="topic-section",id="ktop_18f3968b4981dbc3",part=1,owner_user_id="owner",project_id="proj_b",
		 title="Watermark check quorum runbook",description=text,updated_at="2026-12-01T00:00:00Z"},
		// Same text everywhere a hint must never reach: other owners' work in
		// either project and chat from another conversation.
		{kind="task",id=MESSAGE_WORK_OTHER_OWNER,task_id=MESSAGE_WORK_OTHER_OWNER,owner_user_id="intruder",chain_id="chain_other",project_id="proj_a",
		 title="Design the watermark check quorum",description=text,updated_at="2026-12-02T00:00:00Z"},
		{kind="comment",id=MESSAGE_WORK_COMMENT_OTHER_OWNER,task_id=MESSAGE_WORK_OTHER_OWNER,owner_user_id="intruder",chain_id="chain_b",project_id="proj_b",
		 description="Watermark check quorum flaked once when one of the replicas lagged",updated_at="2026-12-02T00:00:00Z"},
		{kind="message",id=MESSAGE_WORK_FOREIGN_MSG,owner_user_id="owner",conversation_id="chat_other",project_id="proj_a",
		 description="Watermark check quorum: three replicas before compaction",updated_at="2026-12-01T00:00:00Z"},
	})
	// Unrelated rows keep BM25 IDF meaningful for the shared terms above.
	for i in 0..<40 {
		append(&rows, Task_Chain_Search_Document{kind="memory", id=fmt.tprintf("mem_%016x", i), owner_user_id="owner",
			title=fmt.tprintf("Filler note %d", i), description="Rotate the deploy keys and prune old artifacts"})
	}
	return prompt_test_add(state, rows[:])
}

// Hit ID -> 1-based rank in the fused result.
message_recall_work_ids :: proc(state: ^Task_Chain_Search_State, audience: Recall_Audience) -> (ids: map[string]int, status: Recall_Delivery_Status) {
	trace: Recall_Delivery_Trace
	hits := recall_message_query(state, "owner", MESSAGE_WORK_QUERY, "", "", audience,
		state.vault_generation, time.tick_add(time.tick_now(), RECALL_MESSAGE_BUDGET), &trace)
	defer task_chain_search_hits_destroy(hits)
	ids = make(map[string]int, context.temp_allocator)
	for hit, i in hits do ids[strings.clone(hit.id, context.temp_allocator)] = i + 1
	return ids, trace.status
}

// Exclusions that hold for every viewer: owner isolation and conversation-
// scoped chat.
message_recall_work_expect_isolated :: proc(t: ^testing.T, ids: map[string]int, loc := #caller_location) {
	testing.expectf(t, MESSAGE_WORK_OTHER_OWNER not_in ids && MESSAGE_WORK_COMMENT_OTHER_OWNER not_in ids,
		"another owner's work leaked: %v", ids, loc=loc)
	testing.expectf(t, MESSAGE_WORK_FOREIGN_MSG not_in ids, "chat from another conversation leaked: %v", ids, loc=loc)
}

// Every piece of the owner's task work, in both projects.
message_recall_work_expect_all_projects :: proc(t: ^testing.T, ids: map[string]int, loc := #caller_location) {
	for id in ([?]string{MESSAGE_WORK_TASK, MESSAGE_WORK_TASK + ":1:handoff:0", MESSAGE_WORK_TASK + ":1:decision:1",
		MESSAGE_WORK_COMMENT, MESSAGE_WORK_OTHER_PROJECT, MESSAGE_WORK_COMMENT_OTHER_PROJECT}) {
		testing.expectf(t, id in ids, "owner task work %s missing: %v", id, ids, loc=loc)
	}
}

@(test)
message_recall_includes_owner_task_work_from_every_project :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	if !testing.expect(t, message_recall_work_fixture(&state)) do return
	audience := Recall_Audience{project_id="proj_a", conversation_id="chat_here", chain_id="chain_here"}
	ids, status := message_recall_work_ids(&state, audience)
	testing.expect_value(t, status, Recall_Delivery_Status.Ready)
	message_recall_work_expect_all_projects(t, ids)
	message_recall_work_expect_isolated(t, ids)
	// Topic sections are still confined to the viewer's project.
	testing.expectf(t, MESSAGE_WORK_TOPIC_A in ids, "own-project topic: %v", ids)
	testing.expectf(t, MESSAGE_WORK_TOPIC_B not_in ids, "other-project topic leaked: %v", ids)
	// Mild same-project preference: identical, older proj_a work outranks
	// proj_b's, which is still included.
	testing.expectf(t, ids[MESSAGE_WORK_TASK] < ids[MESSAGE_WORK_OTHER_PROJECT], "same-project task first: %v", ids)
	testing.expectf(t, ids[MESSAGE_WORK_COMMENT] < ids[MESSAGE_WORK_COMMENT_OTHER_PROJECT], "same-project comment first: %v", ids)
	// From proj_b's side the preference flips; nothing is excluded.
	ids, status = message_recall_work_ids(&state, {project_id="proj_b", conversation_id="chat_b"})
	testing.expect_value(t, status, Recall_Delivery_Status.Ready)
	message_recall_work_expect_all_projects(t, ids)
	message_recall_work_expect_isolated(t, ids)
	testing.expectf(t, MESSAGE_WORK_TOPIC_B in ids && MESSAGE_WORK_TOPIC_A not_in ids, "proj_b topics: %v", ids)
	testing.expectf(t, ids[MESSAGE_WORK_OTHER_PROJECT] < ids[MESSAGE_WORK_TASK], "same-project task first: %v", ids)

	// The rendered hint labels task work and cites fetchable IDs, capped at
	// RECALL_MESSAGE_ITEMS. Per-conversation dedup covers task work too: each
	// later hint shows only unseen items until nothing is left.
	cited := make(map[string]bool, context.temp_allocator)
	rounds := 0
	for ; rounds < 8; rounds += 1 {
		block := test_message_recall(&state, "owner", MESSAGE_WORK_QUERY, "", "", audience)
		if block == "" do break
		lines := strings.count(block, "\n- ")
		testing.expectf(t, lines >= 1 && lines <= RECALL_MESSAGE_ITEMS, "round %d: %d items", rounds, lines)
		if rounds == 0 do testing.expect_value(t, lines, RECALL_MESSAGE_ITEMS)
		for line in strings.split_lines(block, context.temp_allocator) {
			if !strings.has_prefix(line, "- [") do continue
			cite: string
			switch {
			case strings.has_prefix(line, "- [task " + MESSAGE_WORK_TASK + "] Design the watermark check quorum"): cite = MESSAGE_WORK_TASK
			case strings.has_prefix(line, "- [task " + MESSAGE_WORK_OTHER_PROJECT + "] Design the watermark check quorum"): cite = MESSAGE_WORK_OTHER_PROJECT
			case strings.has_prefix(line, "- [handoff " + MESSAGE_WORK_TASK + ":1:handoff:0] "): cite = "handoff"
			case strings.has_prefix(line, "- [decision " + MESSAGE_WORK_TASK + ":1:decision:1] "): cite = "decision"
			case strings.has_prefix(line, "- [comment " + MESSAGE_WORK_COMMENT + " on " + MESSAGE_WORK_TASK + "] "): cite = MESSAGE_WORK_COMMENT
			case strings.has_prefix(line, "- [comment " + MESSAGE_WORK_COMMENT_OTHER_PROJECT + " on " + MESSAGE_WORK_OTHER_PROJECT + "] "): cite = MESSAGE_WORK_COMMENT_OTHER_PROJECT
			case strings.has_prefix(line, "- [topic-section " + MESSAGE_WORK_TOPIC_A + "] "): cite = MESSAGE_WORK_TOPIC_A
			}
			testing.expectf(t, cite != "", "unexpected hint line %q", line)
			testing.expectf(t, cite == "" || !cited[cite], "cited twice in one conversation: %q", line)
			if cite != "" do cited[cite] = true
		}
	}
	testing.expectf(t, rounds < 8, "hints never ran dry")
	testing.expectf(t, cited[MESSAGE_WORK_OTHER_PROJECT] && cited[MESSAGE_WORK_COMMENT_OTHER_PROJECT],
		"other-project work reaches the rendered hint: %v", cited)
}

@(test)
message_recall_includes_owner_task_work_without_viewer_project :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	if !testing.expect(t, message_recall_work_fixture(&state)) do return
	ids, status := message_recall_work_ids(&state, {conversation_id="chat_here"})
	testing.expect_value(t, status, Recall_Delivery_Status.Ready)
	message_recall_work_expect_all_projects(t, ids)
	message_recall_work_expect_isolated(t, ids)
	// Without a project only global topic sections apply, as before.
	testing.expectf(t, MESSAGE_WORK_TOPIC_A not_in ids && MESSAGE_WORK_TOPIC_B not_in ids, "project topics leaked: %v", ids)
	filter := recall_message_filter("owner", "", "", {conversation_id="chat_here"})
	testing.expect_value(t, filter.kinds, RECALL_MESSAGE_KINDS + "," + RECALL_MESSAGE_WORK_KINDS)
	testing.expect_value(t, filter.owner, "owner")
	testing.expect_value(t, filter.conversation, "chat_here")
}

@(test)
message_recall_tells_already_sent_from_no_hint :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	hits := []Task_Chain_Search_Hit{{id="ktop_18ee000000000031:section:1"}, {id="ktop_18ee000000000032:section:1"}}
	testing.expect(t, !recall_message_any_shown(&state, "chat_a", hits), "nothing shown yet")
	testing.expect(t, recall_message_any_shown(&state, "chat_a", hits, {"ktop_18ee000000000032:section:1"}), "a queued notice already cites it")
	sync.mutex_lock(&state.message_recall_seen_mu)
	recall_message_remember(&state, "chat_a", hits[:1])
	sync.mutex_unlock(&state.message_recall_seen_mu)
	testing.expect(t, recall_message_any_shown(&state, "chat_a", hits))
	testing.expect(t, !recall_message_any_shown(&state, "chat_b", hits), "seen sets are per conversation")
	testing.expect(t, !recall_message_any_shown(&state, "chat_a", nil))
}

@(test)
agent_recall_reaches_other_projects_topics_only_when_asked :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_set_vault_locked(&state, true)
	OTHER :: "ktop_18ee0000000000b1"
	FOREIGN :: "ktop_18ee0000000000c1"
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id=OTHER,part=1,owner_user_id="owner",project_id="proj_b",template_id="role_b",
		 title="Zircon multiplexer handshake",description="Send the token first."},
		{kind="topic-section",id=FOREIGN,part=1,owner_user_id="intruder",project_id="proj_b",
		 title="Zircon multiplexer handshake",description="Someone else's answer."},
	})) { return }
	audience := Recall_Audience{project_id="proj_a",template_id="role_a",conversation_id="chat_a"}
	for c in ([]struct {params: string, found: bool}{
		{`{"query":"Zircon multiplexer handshake"}`, false},
		{`{"query":"Zircon multiplexer handshake","scopes":"topic"}`, true},
		{`{"query":"Zircon multiplexer handshake","project_ids":"proj_b"}`, true},
		{`{"query":"Zircon multiplexer handshake","scopes":"topic","project_ids":"proj_a"}`, false},
	}) {
		reply, _, code, message := bridge_recall_run(c.params, "owner", &state, audience=audience)
		testing.expect(t, code == "", message)
		testing.expectf(t, strings.contains(reply, OTHER) == c.found, "%s: %s", c.params, reply)
		testing.expect(t, !strings.contains(reply, FOREIGN))
	}
}
