package main

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"

recall_query_input_valid :: proc(query: string) -> bool {
	return len(query) > 0 && len(query) <= contracts.AGENT_RECALL_MAX_QUERY_BYTES && !strings.contains(query, "vault:")
}

recall_query_closeness :: proc(object: json.Object) -> Recall_Closeness {
	return {
		string(object["near_project_id"].(json.String) or_else ""),
		string(object["near_chain_id"].(json.String) or_else ""),
		string(object["near_task_id"].(json.String) or_else ""),
	}
}

// An initial/model-change rebuild must finish before semantic queries.
// Incremental batches can leave holes, but each surviving vector still binds
// to the current document revision and model.
recall_vectors_usable :: proc(index: ^Task_Chain_Search_Index) -> bool {
	return index.vector_fingerprint != "" && (!index.vector_pending || index.vector_ready)
}

// Only submit query text to a local worker when a completed index exists.
// A query may wait for the one bounded inference batch already in flight.
// The snapshot must be revalidated before publishing any result.
bridge_recall_query_vector :: proc(state: ^Task_Chain_Search_State, query: string, buffer: []f32) -> Recall_Query_Vector {
	if state != &bridge_task_chain_search_state do return {}
	sync.rw_mutex_shared_lock(&state.mutex)
	fp := state.index.vector_fingerprint
	can_embed := !state.vault_locked && recall_vectors_usable(&state.index)
	sync.rw_mutex_shared_unlock(&state.mutex)
	if !can_embed do return {}
	for model in contracts.BRIDGE_EMBEDDING_MODELS {
		if model.sha256 != fp || len(buffer) < model.dims do continue
		// BGE's published retrieval prompt applies only to queries.
		text := strings.concatenate({"Represent this sentence for searching relevant passages: ", query}, context.temp_allocator)
		defer crypto.zero_explicit(raw_data(text), len(text))
		values := buffer[:model.dims]
		actual, ok := bridge_embed_plaintext(text, values)
		if ok && actual == fp do return {values, actual}
		break
	}
	return {}
}

bridge_recall_bundle :: proc(hits: []Task_Chain_Search_Hit, budget: int, fingerprint: string, warnings: []string) -> contracts.Agent_Recall_Bundle {
	ta := context.temp_allocator
	items := make([dynamic]contracts.Agent_Recall_Item, 0, len(hits), ta)
	notes := make([dynamic]string, 0, len(warnings)+1, ta)
	append(&notes, ..warnings)
	used := 0
	for hit in hits {
		item := contracts.Agent_Recall_Item{
			source = {hit.kind, hit.id, hit.project_id, hit.chain_id, hit.task_id, hit.updated_at, hit.conversation_id if hit.kind == "message" else ""},
			title = hit.title, excerpt = hit.description_snippet, score = hit.score,
		}
		// Charge compact serialized UTF-8 bytes as conservative token units.
		// Include citations and separators. Never split UTF-8 or strip identity
		// to squeeze an over-budget item into the bundle.
		wire, err := json.marshal(item, allocator = ta)
		cost := len(wire) + (1 if len(items) > 0 else 0)
		if len(wire) > 0 do crypto.zero_explicit(raw_data(wire), len(wire))
		if err != nil || cost > budget - used {
			append(&notes, "token_budget_reached")
			break
		}
		append(&items, item)
		used += cost
	}
	return {
		items = items[:], warnings = notes[:], token_budget = budget, estimated_tokens = used,
		mode = "hybrid" if fingerprint != "" else "lexical", model_fingerprint = fingerprint,
	}
}

bridge_agent_recall_rpc_via :: proc(request_id, params, owner: string, state: ^Task_Chain_Search_State,
	vector_for: proc(^Task_Chain_Search_State, string, []f32) -> Recall_Query_Vector = bridge_recall_query_vector, audience: Recall_Audience = {},
	capture: ^string = nil, topic_ids: ^[dynamic]string = nil, timing: ^Recall_Timing = nil) -> (string, []string) {
	wire, ids, code, message := bridge_recall_run(params, owner, state, vector_for, audience, capture, topic_ids, timing)
	if code != "" do return bridge_local_response_error(request_id, code, message), nil
	defer if len(wire) > 0 do crypto.zero_explicit(raw_data(wire), len(wire))
	return bridge_local_response_data(request_id, wire), ids
}

// bridge_recall_run ranks one recall request and returns the encoded
// Agent_Recall_Bundle (temp-allocated; the caller zeroes it) and the memory IDs it
// returned. owner_view is the owner's own palette (op "recall" on the sealed
// search relay): messages and topic sections are not narrowed to one
// conversation, project or template, because the owner can open every one of
// them. Owner scoping (filter.owner) still applies, and usage is not recorded.
bridge_recall_run :: proc(params, owner: string, state: ^Task_Chain_Search_State,
	vector_for: proc(^Task_Chain_Search_State, string, []f32) -> Recall_Query_Vector = bridge_recall_query_vector, audience: Recall_Audience = {},
	capture: ^string = nil, topic_ids: ^[dynamic]string = nil, timing: ^Recall_Timing = nil, owner_view := false, cancel_request_id := "") -> (wire: string, ids: []string, code, message: string) {
	ta := context.temp_allocator
	value, err := json.parse(transmute([]byte)params, json.DEFAULT_SPECIFICATION, true, ta)
	object, ok := value.(json.Object)
	if err != .None || !ok do return "", nil, "validation_failed", "Recall params must be a JSON object"
	for key, field in object {
		switch key {
		case "token_budget", "limit":
			n, integer := field.(json.Integer)
			cap := contracts.AGENT_RECALL_MAX_BUDGET if key == "token_budget" else contracts.AGENT_RECALL_MAX_LIMIT
			if !integer || n < 1 || n > json.Integer(cap) do return "", nil, "validation_failed", "Recall budget or limit is out of range"
		case "include_archived":
			if _, is_bool := field.(json.Boolean); !is_bool do return "", nil, "validation_failed", "include_archived must be a boolean"
		case "query", "scopes", "project_ids", "chain_ids", "task_ids", "near_project_id", "near_chain_id", "near_task_id":
			if _, is_string := field.(json.String); !is_string do return "", nil, "validation_failed", "Recall query and scopes must be strings"
		case:
			return "", nil, "validation_failed", "Unknown recall parameter"
		}
	}
	plan := bridge_agent_search_local_plan(object, owner)
	hub_only, ignored_hub, known := agent_search_scope_route(agent_search_csv(object, "scopes"))
	if !recall_query_input_valid(plan.query) || plan.filter.kinds == "" || hub_only || !known do return "", nil, "validation_failed", "Recall needs a plaintext query and a supported local scope"
	budget := int(object["token_budget"].(json.Integer) or_else contracts.AGENT_RECALL_DEFAULT_BUDGET)

	buffer: [1024]f32
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	initial_generation, unlocked := bridge_recall_index_admission(state)
	vector: Recall_Query_Vector
	embed_start := recall_timing_start(timing)
	if unlocked do vector = vector_for(state, plan.query, buffer[:])
	if timing != nil do timing.embedding = time.tick_since(embed_start)
	// A palette recall the owner aborted while its embedding ran: skip the index.
	if cancel_request_id != "" && task_chain_search_cancel_requested(owner, cancel_request_id) do return "", nil, "cancelled", "Recall was cancelled"
	lock_start := recall_timing_start(timing)
	sync.rw_mutex_lock(&state.mutex)
	if timing != nil do timing.index_lock = time.tick_since(lock_start)
	defer sync.rw_mutex_unlock(&state.mutex)
	notes := make([dynamic]string, 0, 4, ta)
	if ignored_hub do append(&notes, "hub_only_scopes_not_searched")
	hits: []Task_Chain_Search_Hit
	defer task_chain_search_hits_destroy(hits)
	fp := ""
	if state.vault_locked {
		append(&notes, "vault_locked")
	} else if initial_generation != state.vault_generation || state.index.db == nil {
		append(&notes, "index_unavailable")
	} else {
		if !state.index.recall_ready do append(&notes, "index_warming")
		if state.stale do append(&notes, "index_stale")
		if vector.fingerprint != state.index.vector_fingerprint || !recall_vectors_usable(&state.index) do vector = {}
		if vector.fingerprint == "" do append(&notes, "semantic_unavailable")
		else do recall_telemetry_note_semantic()
		fp = vector.fingerprint
		plan.filter.chains_only = !state.index.recall_ready
		plan.filter.viewer_project = audience.project_id
		plan.filter.viewer_template = audience.template_id
		plan.filter.conversation = audience.conversation_id
		plan.filter.owner_view = owner_view
		plan.filter.all_topics = recall_wants_all_topics(plan.filter)
		plan.filter.include_archived = bool(object["include_archived"].(json.Boolean) or_else false)
		found: bool
		hits, found = recall_hybrid_query(&state.index, plan.query, plan.filter, plan.limit, vector, time.now(), recall_query_closeness(object),
			timing = timing, collapse_comments = true, sentence = true)
		if !found do return "", nil, "recall_unavailable", "Bridge recall index could not be queried"
	}
	if capture != nil && !state.vault_locked && state.index.recall_ready && initial_generation == state.vault_generation {
		capture^ = plan.query
	}
	render_start := recall_timing_start(timing)
	bundle := bridge_recall_bundle(hits, budget, fp, notes[:])
	encoded, encode_err := json.marshal(bundle, allocator = ta)
	if encode_err != nil do return "", nil, "recall_unavailable", "Could not encode recall bundle"
	memory_ids := make([dynamic]string, 0, len(bundle.items), ta)
	for item in bundle.items {
		if item.source.kind == "memory" do append(&memory_ids, strings.clone(item.source.id, ta))
		if item.source.kind == "topic-section" && !owner_view {
			recall_topic_record_use(&state.index,item.source.id)
			if topic_ids != nil do append(topic_ids,strings.clone(item.source.id,ta))
		}
	}
	if timing != nil do timing.render = time.tick_since(render_start)
	response_start := recall_timing_start(timing)
	defer if timing != nil do timing.response = time.tick_since(response_start)
	return string(encoded), memory_ids[:], "", ""
}

bridge_recall_index_admission :: proc(state: ^Task_Chain_Search_State) -> (i64, bool) {
	sync.rw_mutex_shared_lock(&state.mutex)
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	return state.vault_generation, !state.vault_locked
}

bridge_agent_recall_rpc :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch, timing: ^Recall_Timing = nil) -> string {
	audience := bridge_recall_audience(rec, fetch, timing)
	query: string
	topics := make([dynamic]string,context.temp_allocator)
	generation, _ := bridge_task_chain_search_admission()
	reply, ids := bridge_agent_recall_rpc_via(request_id,params,bridge_enrolled_owner_user_id(bridge_config.daemon_id),
		&bridge_task_chain_search_state,audience=audience,capture=&query,topic_ids=&topics,timing=timing)
	// Rank filters are not provenance. K2 resolves these scope IDs separately.
	bridge_topic_query_capture(.Recall,query,"",audience.conversation_id,audience.project_id,generation)
	for citation in topics do bridge_topic_health_capture(.Topic_Retrieved,citation,generation)
	usage_start := recall_timing_start(timing)
	if len(ids) > 0 {
		credential := bridge_credential_snapshot()
		defer delete(credential)
		_ = bridge_report_memory_usage(.Retrieved, ids, "", credential)
	}
	if timing != nil do timing.usage = time.tick_since(usage_start)
	return reply
}
