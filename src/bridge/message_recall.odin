package main

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"


RECALL_MESSAGE_BUDGET :: time.Second
RECALL_MESSAGE_ITEMS :: 3
RECALL_MESSAGE_CANDIDATES :: 32
RECALL_MESSAGE_MIN_SCORE :: RECALL_DELIVERY_MIN_SCORE
// A message must be substantive before any lookup runs: at least this many
// useful terms (recall_delivery_terms: 4+ letters, not filler or project-wide
// nouns) and this many characters after quoted context is stripped. Replies
// such as "ok", "continue with the deploy." or "lets test recall" skip the
// embedding and both SQL arms entirely. A copied citation is always looked up.
RECALL_MESSAGE_MIN_TERMS :: 3
RECALL_MESSAGE_MIN_CHARS :: 24
// Topic sections and this conversation's chat are always considered.
RECALL_MESSAGE_KINDS :: "topic-section,message"
// The owner's task work from any chain of the viewer's project (REQ-HINT-2):
// tasks, handoffs with their decisions and dead ends, and task comments.
// Only added when the viewer has a project, and then restricted to it.
RECALL_MESSAGE_WORK_KINDS :: "task,handoff,decision,dead_end,comment"

// Task work is project-scoped. Without a known project it is left out
// entirely rather than searched across every project the owner has.
recall_message_filter :: proc(owner, omit_id, before_at: string, audience: Recall_Audience) -> Task_Chain_Search_Filter {
	filter := Task_Chain_Search_Filter{
		owner=owner, kinds=RECALL_MESSAGE_KINDS,
		viewer_project=audience.project_id, viewer_template=audience.template_id,
		conversation=audience.conversation_id, omit_id=omit_id, before_at=before_at, raw_excerpt=true,
	}
	if audience.project_id != "" {
		filter.kinds = RECALL_MESSAGE_KINDS + "," + RECALL_MESSAGE_WORK_KINDS
		filter.work_projects = audience.project_id
	}
	return filter
}

// O(len(query)) on the first 512 bytes; no lock, model or SQLite.
recall_message_substantive :: proc(query: string) -> bool {
	if kind, _ := recall_delivery_citation_key(query); kind != "" do return true
	if len(strings.trim_space(query)) < RECALL_MESSAGE_MIN_CHARS do return false
	useful := 0
	for _, ok in recall_delivery_terms(query) do if ok do useful += 1
	return useful >= RECALL_MESSAGE_MIN_TERMS
}

Recall_Message_IDs :: map[string]struct{}

recall_message_seen_destroy :: proc(seen: map[string]^Recall_Message_IDs) {
	a := runtime.default_allocator()
	for conversation, ids in seen {
		for id in ids^ do delete(id, a)
		delete(ids^)
		free(ids, a)
		delete(conversation, a)
	}
	delete(seen)
}

// Caller holds the seen-set mutex. Only persistent identifiers are retained, not
// queries, excerpts or scores. Vault transitions detach and destroy the map.
// instance, when known, is the agent the hint was delivered to, so an in-process
// fresh session (an extension session start with source clear) can find it.
recall_message_remember :: proc(state: ^Task_Chain_Search_State, conversation: string, hits: []Task_Chain_Search_Hit, instance := "") {
	a := runtime.default_allocator()
	if state.message_recall_seen == nil {
		state.message_recall_seen = make(map[string]^Recall_Message_IDs, a)
	}
	ids := state.message_recall_seen[conversation]
	if ids == nil {
		ids = new(Recall_Message_IDs, a)
		ids^ = make(Recall_Message_IDs, a)
		state.message_recall_seen[strings.clone(conversation, a)] = ids
	}
	for hit in hits do if hit.id not_in ids^ do ids^[strings.clone(hit.id, a)] = {}
	if instance == "" do return
	r := &state.message_recall_resets
	if r.conversation == nil do r.conversation = make(map[string]string, a)
	if previous, found := r.conversation[instance]; found {
		if previous == conversation do return
		delete(previous, a)
		r.conversation[instance] = strings.clone(conversation, a)
	} else {
		r.conversation[strings.clone(instance, a)] = strings.clone(conversation, a)
	}
}

// Fresh-session resets of the sent-hint record (REQ-HRST). An agent that starts
// with an empty context no longer has the hints shown to its conversation, so
// the record is dropped and a relevant item can be cited again. A resumed or
// compacted session keeps its context and its record.
//
// epoch counts resets. A notice reserved before a reset of its conversation
// carries the older epoch; its late delivery confirmation must not put the
// previous session's IDs back (recall_message_reset_since).
Recall_Message_Resets :: struct {
	epoch: u64,
	at: map[string]u64, // conversation → epoch of its latest reset
	conversation: map[string]string, // instance → conversation whose hints it was shown
}

// Caller holds the seen-set mutex.
recall_message_resets_detach :: proc(r: ^Recall_Message_Resets) -> (out: Recall_Message_Resets) {
	out = r^
	r.at, r.conversation = nil, nil
	return
}

recall_message_resets_destroy :: proc(r: ^Recall_Message_Resets) {
	a := runtime.default_allocator()
	for conversation in r.at do delete(conversation, a)
	delete(r.at)
	for instance, conversation in r.conversation { delete(instance, a); delete(conversation, a) }
	delete(r.conversation)
	r.at, r.conversation = nil, nil
}

// Caller holds the seen-set mutex. True when the conversation was reset after
// a notice reserved at epoch.
recall_message_reset_since :: proc(state: ^Task_Chain_Search_State, conversation: string, epoch: u64) -> bool {
	at, found := state.message_recall_resets.at[conversation]
	return found && at > epoch
}

// A provider that clears its context inside the running process (Claude /clear)
// reports a session start with source clear. startup is a launch (already
// reset on the launch path); resume and compact keep the context.
recall_message_session_cleared :: proc(ev: contracts.Ext_Event) -> bool {
	return ev.kind == .Session && ev.session_phase == "start" && ev.session_source == "clear"
}

// Drops one conversation's sent-hint record. With no conversation, the one the
// instance was last shown hints in is used. Takes only the seen-set mutex: no
// index lock, model, SQLite or transport, so it is safe on the launch path.
recall_message_forget :: proc(state: ^Task_Chain_Search_State, conversation: string, instance := "") {
	a := runtime.default_allocator()
	sync.mutex_lock(&state.message_recall_seen_mu)
	defer sync.mutex_unlock(&state.message_recall_seen_mu)
	r := &state.message_recall_resets
	target := conversation
	if target == "" do target = r.conversation[instance]
	if target == "" do return
	r.epoch += 1
	if r.at == nil do r.at = make(map[string]u64, a)
	if _, found := r.at[target]; found {
		r.at[target] = r.epoch
	} else {
		r.at[strings.clone(target, a)] = r.epoch
	}
	if key, ids := delete_key(&state.message_recall_seen, target); ids != nil {
		for id in ids^ do delete(id, a)
		delete(ids^)
		free(ids, a)
		delete(key, a)
	}
}

recall_audience_from_json :: proc(object: json.Object) -> Recall_Audience {
	return {acp_event_string(object, "project_id"), acp_event_string(object, "template_id"),
		acp_event_string(object, "conversation_id"), acp_event_string(object, "chain_id")}
}

// The request transmits identity only, never the query or a candidate. Loss
// of scoped metadata fails closed to global topics and excludes chat text.
bridge_recall_audience :: proc(rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch, timing: ^Recall_Timing = nil, attempts := BRIDGE_RETRY_MAX_ATTEMPTS) -> Recall_Audience {
	started := recall_timing_start(timing)
	defer if timing != nil do timing.audience = time.tick_since(started)
	if rec.instance_token == "" || !sync.atomic_load(&bridge_hub_runtime_up) do return {}
	reply := bridge_local_relay_agent_envelope_via(
		route_path("api", "v1", "agent-actions", "context"), "agent.context.get", `{"recall_audience_only":true}`, rec, 1000, fetch, attempts)
	defer delete(reply.body)
	if !reply.ok || reply.status != 200 do return {}
	root := acp_event_object(reply.body)
	scope, ok := root["data"].(json.Object)
	if !ok || acp_event_string(scope, "agent_instance_id") != rec.agent_instance_id do return {}
	return recall_audience_from_json(scope)
}

recall_chat_audience :: proc(data: json.Object, instance: string) -> (Recall_Audience, bool) {
	room, _ := data["conversation"].(json.Object)
	if instance == "" || acp_event_string(room, "agent_instance_id") != instance do return {}, false
	scope, ok := data["recall_scope"].(json.Object)
	audience := recall_audience_from_json(scope)
	return audience, ok && audience.conversation_id != "" && audience.conversation_id == acp_event_string(room, "conversation_id")
}

recall_chat_message :: proc(row: json.Object) -> bool {
	return acp_event_string(row, "direction") == "user_to_agent" &&
		acp_event_string(row, "message_status") == "complete" && acp_event_string(row, "message_id") != "" &&
		acp_event_string(row, "message_type") != "previous_context"
}

recall_message_query :: proc(state: ^Task_Chain_Search_State, owner, input, omit_id, before_at: string,
	audience: Recall_Audience, generation: i64, deadline: time.Tick, trace: ^Recall_Delivery_Trace,
	embed: proc(^Task_Chain_Search_State, string, []f32, time.Tick) -> Recall_Query_Vector = bridge_hint_query_vector) -> []Task_Chain_Search_Hit {
	query := recall_delivery_message_text(input)
	if owner == "" || audience.conversation_id == "" || !recall_query_input_valid(query) || !prompt_recall_plain(query) {
		trace.status = .Invalid_Query
		return nil
	}
	if !recall_message_substantive(query) { trace.status = .Too_Short; return nil }
	if recall_delivery_deadline_passed(deadline) { trace.status = .Deadline; return nil }
	buffer: [1024]f32
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	// Leave most of the overall deadline available for FTS and vector SQL.
	now := time.tick_now()
	vector := embed(state, query, buffer[:], time.tick_add(now, min(time.tick_diff(now, deadline), 350*time.Millisecond)))
	if recall_delivery_deadline_passed(deadline) { trace.status = .Deadline; return nil }
	if !sync.rw_mutex_try_shared_lock(&state.mutex) { trace.status = .Busy; return nil }
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	index := &state.index
	if state.vault_locked || generation != state.vault_generation { trace.status = .Fenced; return nil }
	if state.stale || index.db == nil || !index.recall_ready { trace.status = .Cold; return nil }
	if !recall_vectors_usable(index) do vector = {}

	previous := recall_delivery_deadline
	recall_delivery_deadline = deadline
	defer recall_delivery_deadline = previous
	// One fused query: the index confines messages to this conversation and
	// topics to the viewer's project/template, and filter.work_projects
	// confines task work to the viewer's project, so no second pass is needed.
	hits, ok := recall_hybrid_query(index, query, recall_message_filter(owner, omit_id, before_at, audience),
		RECALL_MESSAGE_CANDIDATES, vector, time.now(), {project=audience.project_id, chain=audience.chain_id},
		RECALL_MESSAGE_MIN_SCORE, delivery=trace)
	if !ok || recall_delivery_deadline_passed(deadline) {
		task_chain_search_hits_destroy(hits)
		trace.status = .Deadline if recall_delivery_deadline_passed(deadline) else .Query_Error
		return nil
	}
	return hits
}

// Whether a hit was withheld because this conversation already saw it or a
// queued notice cites it, which tells "already sent" apart from "no hint".
recall_message_any_shown :: proc(state: ^Task_Chain_Search_State, conversation: string, hits: []Task_Chain_Search_Hit, pending: []string = nil) -> bool {
	for hit in hits do for id in pending do if hit.id == id do return true
	sync.mutex_lock(&state.message_recall_seen_mu)
	defer sync.mutex_unlock(&state.message_recall_seen_mu)
	seen := state.message_recall_seen[conversation]
	if seen == nil do return false
	for hit in hits do if hit.id in seen^ do return true
	return false
}

recall_message_render :: proc(state: ^Task_Chain_Search_State, conversation: string, hits: []Task_Chain_Search_Hit,
	shown: ^[RECALL_MESSAGE_ITEMS]Task_Chain_Search_Hit, count: ^int, pending: []string = nil) -> string {
	// Narrow lock. No model, SQLite, transport, or scope lookup runs under it.
	skip: [RECALL_MESSAGE_CANDIDATES]bool
	sync.mutex_lock(&state.message_recall_seen_mu)
	seen := state.message_recall_seen[conversation]
	if seen != nil {
		for hit, i in hits[:min(len(hits),len(skip))] do skip[i] = hit.id in seen^
	}
	sync.mutex_unlock(&state.message_recall_seen_mu)
	b := strings.builder_make(context.temp_allocator)
	for hit, i in hits[:min(len(hits),len(skip))] {
		if count^ >= len(shown^) do break
		if skip[i] do continue
		reserved := false
		for id in pending do if hit.id == id do reserved = true
		if reserved do continue
		title := bridge_taskv2_utf8_head(recall_context_line(hit.title), 120)
		excerpt_text := hit.description_snippet
		if hit.kind == "message" do excerpt_text = recall_delivery_message_text(excerpt_text)
		excerpt := bridge_taskv2_utf8_head(recall_context_line(excerpt_text), 220)
		if !prompt_recall_plain(title) || !prompt_recall_plain(excerpt) || (title == "" && excerpt == "") do continue
		if count^ == 0 do strings.write_string(&b, "Context you may need\n")
		// The bracket cites the fetchable recall ID: task_<id>, or
		// task_<id>:<attempt>:handoff|decision|dead_end:<part>, which already
		// names its task. A comment ID does not, so its task is added.
		on_task := hit.kind == "comment" && recall_delivery_typed_id(hit.task_id, "task_")
		fmt.sbprintf(&b, "- [%s %s%s%s] %s%s%s\n", hit.kind, hit.id, " on " if on_task else "", hit.task_id if on_task else "",
			title, " — " if title != "" && excerpt != "" else "", excerpt)
		shown^[count^] = hit
		count^ += 1
	}
	return strings.to_string(b)
}
