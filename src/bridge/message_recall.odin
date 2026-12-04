package main

import "core:c"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import vault "odin_test:lib/vault"

RECALL_MESSAGE_BUDGET :: 15 * time.Millisecond
RECALL_MESSAGE_ITEMS :: 5

recall_audience_from_json :: proc(object: json.Object) -> Recall_Audience {
	return {acp_event_string(object, "project_id"), acp_event_string(object, "template_id"),
		acp_event_string(object, "conversation_id"), acp_event_string(object, "chain_id")}
}

// The request transmits identity only, never the query or a candidate. Loss
// of scoped metadata fails closed to global topics and excludes chat text.
bridge_recall_audience :: proc(rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch) -> Recall_Audience {
	if rec.instance_token == "" || !sync.atomic_load(&bridge_hub_runtime_up) do return {}
	reply := bridge_local_relay_agent_envelope_via(
		route_path("api", "v1", "agent-actions", "context"), "agent.context.get", `{"recall_audience_only":true}`, rec, 1000, fetch)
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
		acp_event_string(row, "message_status") == "complete" && acp_event_string(row, "message_id") != ""
}

bridge_message_recall :: proc(state: ^Task_Chain_Search_State, enabled: bool, owner, query, omit_id, before_at: string,
	audience: Recall_Audience, deadline: time.Tick) -> string {
	if !enabled || owner == "" || audience.conversation_id == "" || !recall_query_input_valid(query) do return ""
	expired :: proc "c" (arg: rawptr) -> c.int {
		return 1 if time.tick_diff((^time.Tick)(arg)^, time.tick_now()) >= 0 else 0
	}
	stop := deadline
	generation := i64(-1)
	topics := make([dynamic]string,context.temp_allocator)
	defer if generation >= 0 && expired(&stop) == 0 && state == &bridge_task_chain_search_state {
		bridge_topic_query_capture(.Message_Time,query,"",audience.conversation_id,audience.project_id,generation)
		for citation in topics do bridge_topic_health_capture(.Topic_Retrieved,citation,generation)
	}
	if expired(&stop) != 0 || !sync.rw_mutex_try_lock(&state.mutex) do return ""
	defer sync.rw_mutex_unlock(&state.mutex)
	index := &state.index
	if state.vault_locked || state.stale || index.db == nil || !index.recall_ready do return ""
	sqlite3_progress_handler(index.db, 100, expired, &stop)
	defer sqlite3_progress_handler(index.db, 0, nil, nil)
	hits, ok := recall_hybrid_query(index, query, {
		owner=owner, kinds="topic-section,message",
		viewer_project=audience.project_id, viewer_template=audience.template_id,
		conversation=audience.conversation_id, omit_id=omit_id, before_at=before_at, raw_excerpt=true,
	}, RECALL_MESSAGE_ITEMS, {}, time.now(), {project=audience.project_id, chain=audience.chain_id})
	defer task_chain_search_hits_destroy(hits)
	if !ok || expired(&stop) != 0 do return ""
	generation = state.vault_generation
	if len(hits) == 0 do return ""
	b := strings.builder_make(context.temp_allocator)
	for hit in hits {
		title := bridge_taskv2_utf8_head(recall_context_line(hit.title), 120)
		excerpt := bridge_taskv2_utf8_head(recall_context_line(hit.description_snippet), 220)
		if !prompt_recall_plain(title) || !prompt_recall_plain(excerpt) || (title == "" && excerpt == "") do continue
		if len(b.buf) == 0 do strings.write_string(&b, "Context you may need\n")
		fmt.sbprintf(&b, "- [%s %s] %s%s%s\n", hit.kind, hit.id, title, " — " if title != "" && excerpt != "" else "", excerpt)
		if hit.kind == "topic-section" {
			recall_topic_record_use(index,hit.id)
			append(&topics,strings.clone(hit.id,context.temp_allocator))
		}
	}
	if expired(&stop) != 0 do return ""
	return strings.to_string(b)
}

// PTY/wrapper reads retain the original sealed body and add a local field to
// unread inputs only. Never modify history, cross-agent reads or Hub data.
bridge_chat_attach_recall :: proc(wire, instance, owner: string) -> string {
	if !bridge_config.recall_message_context_enabled || owner == "" || len(wire) > 1024*1024 ||
	   !strings.contains(wire, "\"recall_scope\"") { return wire }
	deadline := time.tick_add(time.tick_now(), RECALL_MESSAGE_BUDGET)
	// The feed has already warmed the keyring. Do not fall back to the OS
	// key store or wait on its locks on a best-effort delivery path.
	kr, present, unlocked := bridge_captured_env_keyring(optional=true)
	if !present do kr, unlocked = keystore_read_in_memory_vault_keyring(bridge_config.daemon_id, optional=true)
	defer vault.keyring_wipe(&kr)
	if !unlocked do return wire
	return bridge_chat_attach_recall_via(wire, instance, owner, &kr, &bridge_task_chain_search_state, deadline)
}

bridge_chat_attach_recall_via :: proc(wire, instance, owner: string, kr: ^vault.Vault_Keyring,
	state: ^Task_Chain_Search_State, deadline: time.Tick) -> string {
	root := acp_event_object(wire)
	data, ok := root["data"].(json.Object)
	if !ok || acp_event_string(data, "mode") != "inbox_unread" do return wire
	audience, own := recall_chat_audience(data, instance)
	rows, has_rows := data["messages"].(json.Array)
	if !own || !has_rows || len(rows) == 0 do return wire
	attached := false
	for value in rows {
		if time.tick_diff(deadline, time.tick_now()) >= 0 do break
		row, object := value.(json.Object)
		if !object || !recall_chat_message(row) do continue
		sealed := acp_event_string(row, "body")
		if len(sealed) > 8192 do continue
		query, result := vault.open(sealed, kr, context.temp_allocator)
		if result != .Ok do continue
		block := bridge_message_recall(state, true, owner,
			query, acp_event_string(row, "message_id"), acp_event_string(row, "created_at"), audience, deadline)
		if len(query) > 0 do crypto.zero_explicit(raw_data(query), len(query))
		if block == "" do continue
		row["context_you_may_need"] = json.String(block)
		attached = true
	}
	if !attached do return wire
	encoded, err := json.marshal(root, allocator=context.temp_allocator)
	return string(encoded) if err == nil else wire
}
