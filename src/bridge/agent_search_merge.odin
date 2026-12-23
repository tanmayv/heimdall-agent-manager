package main

import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import domain "odin_test:hub/domain"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"

AGENT_SEARCH_DEFAULT_LOCAL_LIMIT :: 20
AGENT_SEARCH_CURSOR_PREFIX :: "bridge-search-v2."

Agent_Search_Local_Plan :: struct {
	query: string,
	filter: Task_Chain_Search_Filter,
	limit: int,
}

agent_search_csv :: proc(params: json.Object, key: string) -> string {
	ta := context.temp_allocator
	out := make([dynamic]string, ta)
	#partial switch value in params[key] {
	case json.String:
		for part in strings.split(string(value), ",", ta) {
			if item := strings.trim_space(part); item != "" do append(&out, item)
		}
	case json.Array:
		for part in value {
			if s, ok := part.(json.String); ok {
				for item in strings.split(string(s), ",", ta) {
					if term := strings.trim_space(item); term != "" do append(&out, term)
				}
			}
		}
	case:
	}
	return strings.join(out[:], ",", ta)
}

bridge_agent_search_local_plan :: proc(params: json.Object, owner: string) -> Agent_Search_Local_Plan {
	plan := Agent_Search_Local_Plan{
		limit = AGENT_SEARCH_DEFAULT_LOCAL_LIMIT,
		query = strings.trim_space(string(params["query"].(json.String) or_else "")),
	}
	if limit, ok := params["limit"].(json.Integer); ok && limit > 0 {
		plan.limit = int(min(limit, TASK_CHAIN_SEARCH_RPC_MAX_LIMIT))
	}
	if owner == "" || plan.query == "" do return plan
	scopes := agent_search_csv(params, "scopes")
	kinds := make([dynamic]string, context.temp_allocator)
	all := scopes == ""
	for raw_scope in strings.split(scopes, ",", context.temp_allocator) {
		scope := agent_search_canonical_scope(raw_scope)
		if scope == "all" do all = true
		if scope == "message" { append(&kinds, "message"); continue }
		if scope == "topic-section" { append(&kinds, "topic-section"); continue }
		switch scope {
		case "task-chain": append(&kinds, "task-chain")
		case "task": append(&kinds, "task", "handoff", "decision", "dead_end", "hiccup")
		case "comment": append(&kinds, "comment")
		case "memory": append(&kinds, "memory")
		}
	}
	if all do append(&kinds, "task-chain", "task", "handoff", "decision", "dead_end", "comment", "memory", "hiccup", "message", "topic-section")
	if agent_search_csv(params, "conversation_ids") != "" {
		// A positive conversation filter selects chat only, never tasks or
		// topics that happen to share the conversation's project.
		if !slice.contains(kinds[:], "message") do return plan
		resize(&kinds, 0)
		append(&kinds, "message")
	}
	if len(kinds) == 0 do return plan
	plan.filter = {
		owner = owner, kinds = strings.join(kinds[:], ",", context.temp_allocator),
		projects = agent_search_csv(params, "project_ids"), chains = agent_search_csv(params, "chain_ids"),
		tasks = agent_search_csv(params, "task_ids"), not_projects = agent_search_csv(params, "not_in_project_ids"),
		not_chains = agent_search_csv(params, "not_in_chain_ids"), not_tasks = agent_search_csv(params, "not_in_task_ids"),
		exclude = strings.trim_space(string(params["exclude"].(json.String) or_else "")),
	}
	return plan
}

Agent_Search_Snapshot :: struct {
	generation, chain_revision, recall_revision: i64,
	chain_ready, recall_ready: bool,
}

Agent_Search_Cursor :: struct {
	snapshot: Agent_Search_Snapshot,
	fingerprint: string,
	offset: int,
	rank_time: i64,
	vector_revision: i64,
	model_fingerprint: string,
}

agent_search_snapshot :: proc(state: ^Task_Chain_Search_State) -> Agent_Search_Snapshot {
	return {state.vault_generation, state.index.indexed_revision, state.index.recall_revision,
		state.ready, state.index.recall_ready}
}

agent_search_request_fingerprint :: proc(plan: Agent_Search_Local_Plan, object: json.Object, agent_instance_id: string) -> string {
	// Never put plaintext query text in a cursor. Hash the effective filters
	// with the search text and instance, so a page cannot resume another query.
	ta := context.temp_allocator
	f := plan.filter
	encoded, err := json.marshal([?]string{
		agent_instance_id, plan.query, f.owner, f.projects, f.chains, f.tasks, f.not_projects, f.not_chains, f.not_tasks,
		f.viewer_project, f.viewer_template, f.conversation, f.exclude, agent_search_csv(object, "scopes"), agent_search_csv(object, "not_in_conversation_ids"),
		agent_search_csv(object, "conversation_ids"),
		string(object["near_project_id"].(json.String) or_else ""),
		string(object["near_chain_id"].(json.String) or_else ""),
		string(object["near_task_id"].(json.String) or_else ""),
		fmt.tprintf("%d", plan.limit),
	}, allocator = ta)
	if err != nil do return ""
	defer if len(encoded) != 0 do crypto.zero_explicit(raw_data(encoded), len(encoded))
	ctx: hash.Context
	hash.init(&ctx, .SHA256)
	hash.update(&ctx, encoded)
	digest: [32]byte
	hash.final(&ctx, digest[:])
	return vault.hex_encode_lower(digest[:], ta)
}

agent_search_cursor_encode :: proc(cursor: Agent_Search_Cursor) -> (string, bool) {
	ta := context.temp_allocator
	data, err := json.marshal(cursor, allocator = ta)
	if err != nil do return "", false
	b64, enc_err := base64.encode(data, allocator = ta)
	if enc_err != nil do return "", false
	return strings.concatenate({AGENT_SEARCH_CURSOR_PREFIX, b64}, ta), true
}

agent_search_cursor_decode :: proc(raw: string) -> (Agent_Search_Cursor, bool) {
	cursor: Agent_Search_Cursor
	if len(raw) > 8192 || !strings.has_prefix(raw, AGENT_SEARCH_CURSOR_PREFIX) do return {}, false
	b, err := base64.decode(raw[len(AGENT_SEARCH_CURSOR_PREFIX):], allocator = context.temp_allocator)
	if err != nil || json.unmarshal(b, &cursor, allocator = context.temp_allocator) != nil ||
	   cursor.offset < 1 || cursor.offset > 3 * RECALL_ARM_DEPTH || cursor.rank_time < 1 {
		return {}, false
	}
	return cursor, true
}

agent_search_local_hit_value :: proc(hit: Task_Chain_Search_Hit, ta := context.temp_allocator) -> json.Value {
	obj := make(json.Object, allocator = ta)
	obj["id"] = json.String(hit.id)
	label := hit.title if hit.title != "" else hit.kind
	obj["label"] = json.String(label)
	obj["sublabel"] = json.String(fmt.aprintf("%s · %s", hit.kind, hit.status, allocator = ta))
	obj["score"] = json.Float(hit.score)
	parent: json.Value = json.Null{}
	route: string
	switch hit.kind {
	case "task-chain":
		route = fmt.aprintf("/chains/%s", hit.chain_id, allocator = ta)
	case "memory":
		route = fmt.aprintf("/settings/memory?memory_id=%s", hit.id, allocator = ta)
	case:
		route = fmt.aprintf("/chains/%s/tasks/%s", hit.chain_id, hit.task_id, allocator = ta)
		p := make(json.Object, allocator = ta)
		if hit.kind == "task" {
			p["type"], p["id"] = json.String("task-chain"), json.String(hit.chain_id)
		} else {
			p["type"], p["id"] = json.String("task"), json.String(hit.task_id)
		}
		parent = p
	}
	obj["route"] = json.String(route)
	obj["parent"] = parent
	obj["preview"] = json.String(hit.description_snippet if strings.trim_space(hit.description_snippet) != "" else label)
	obj["matched_field"] = json.String("body" if hit.title == "" else "label")
	obj["source"] = json.String("bridge")
	if hit.kind == "hiccup" {
		evidence := make(json.Object, allocator = ta)
		evidence["task_id"] = json.String(hit.task_id)
		if hit.attempt_no > 0 do evidence["attempt_no"] = json.Integer(hit.attempt_no)
		if hit.event_id > 0 do evidence["event_id"] = json.Integer(hit.event_id)
		if hit.related_event_id > 0 do evidence["related_event_id"] = json.Integer(hit.related_event_id)
		if hit.scope_decision_id > 0 do evidence["scope_decision_id"] = json.Integer(hit.scope_decision_id)
		obj["evidence"] = evidence
	}
	return obj
}

agent_search_group_append :: proc(groups: ^json.Array, kind: json.String, hit: json.Value) {
	for group in groups^ {
		obj := group.(json.Object)
		if (obj["type"].(json.String) or_else "") != kind do continue
		hits := obj["hits"].(json.Array)
		append(&hits, hit)
		obj["hits"] = hits
		return
	}
	obj := make(json.Object, allocator = context.temp_allocator)
	obj["type"] = kind
	hits := make(json.Array, context.temp_allocator)
	append(&hits, hit)
	obj["hits"] = hits
	append(groups, obj)
}

// Only an explicit selection made entirely of Hub-only scopes may send a
// plaintext query to the legacy search service. A wildcard or any local scope
// keeps the entire query local, even when a second scope is Hub-only.
agent_search_canonical_scope :: proc(token: string) -> string {
	switch token {
	case "chat-message": return "message"
	case "topic": return "topic-section"
	case: return domain.normalize_search_type(token)
	}
}

agent_search_scope_route :: proc(raw: string) -> (hub_only, ignored_hub, valid: bool) {
	if raw == "" do return false, false, true
	local, hub := false, false
	for raw_token in strings.split(raw, ",", context.temp_allocator) {
		token := agent_search_canonical_scope(raw_token)
		if token == "all" || token == "topic-section" {
			local = true
			continue
		}
		if !domain.search_type_is_valid(token) do return false, false, false
		switch token {
		case "task-chain", "task", "comment", "memory", "message": local = true
		case: hub = true
		}
	}
	return hub && !local, hub && local, true
}

Bridge_Agent_Search_Relay :: #type proc(path: []string, method, params: string, rec: Bridge_Local_Agent_Token_Record, timeout_ms: int) -> Bridge_Local_Relay_Result

bridge_agent_search_rpc :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch = bridge_hub_http_send, timing: ^Recall_Timing = nil) -> string {
	reply := bridge_agent_search_rpc_via(request_id, params, rec, bridge_enrolled_owner_user_id(bridge_config.daemon_id),
		&bridge_task_chain_search_state, bridge_local_relay_agent_envelope, audience_for = fetch, timing = timing)
	usage_start := recall_timing_start(timing)
	ids := agent_search_returned_memory_ids(reply)
	if len(ids) != 0 {
		credential := bridge_credential_snapshot()
		defer delete(credential)
		_ = bridge_report_memory_usage(.Retrieved, ids, "", credential)
	}
	if timing != nil do timing.usage = time.tick_since(usage_start)
	return reply
}

// Count actual page hits, never candidates or an error response.
agent_search_returned_memory_ids :: proc(reply: string) -> []string {
	Receipt :: struct {
		ok: bool,
		data: struct {data: struct {groups: []struct {type: string, hits: []struct {id: string}}}},
	}
	receipt: Receipt
	ta := context.temp_allocator
	if json.unmarshal_string(reply, &receipt, allocator = ta) != nil || !receipt.ok do return nil
	ids := make([dynamic]string, ta)
	for group in receipt.data.data.groups {
		if group.type != "memory" do continue
		for hit in group.hits do append(&ids, hit.id)
	}
	return ids[:]
}

bridge_agent_search_rpc_via :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record, owner: string,
	state: ^Task_Chain_Search_State, relay_search: Bridge_Agent_Search_Relay,
	vector_for: proc(^Task_Chain_Search_State, string, []f32) -> Recall_Query_Vector = bridge_recall_query_vector, audience_for: Bridge_Hub_Fetch = nil, timing: ^Recall_Timing = nil) -> string {
	params := params if strings.trim_space(params) != "" else "{}"
	ta := context.temp_allocator
	value, err := json.parse(transmute([]byte)params, json.DEFAULT_SPECIFICATION, true, ta)
	object, object_ok := value.(json.Object)
	if err != .None || !object_ok do return bridge_local_response_error(request_id, "validation_failed", "Search params must be a JSON object")
	plan := bridge_agent_search_local_plan(object, owner)
	if !recall_query_input_valid(plan.query) do return bridge_local_response_error(request_id, "validation_failed", "Search needs a plaintext query")
	hub_only, ignored_hub, known := agent_search_scope_route(agent_search_csv(object, "scopes"))
	if !known do return bridge_local_response_error(request_id, "validation_failed", "Unknown search scope")
	raw_cursor := string(object["cursor"].(json.String) or_else "")
	if hub_only {
		if strings.has_prefix(raw_cursor, "bridge-search-") do return bridge_local_response_error(request_id, "validation_failed", "Bridge search cursors cannot be used for Hub scopes")
		if strings.trim_space(rec.instance_token) == "" do return bridge_local_response_error(request_id, "unavailable", "Bridge-held instance token is unavailable")
		relay := relay_search(route_path("api", "v1", "agent-actions", "search"), "agent.search", params, rec, httpc.LONG_TRANSFER_TIMEOUT_MS)
		defer delete(relay.body)
		if !relay.ok do return bridge_local_relay_failure(request_id, "Hub relay failed", relay)
		if relay.status < 200 || relay.status >= 300 do return bridge_local_response_error(request_id, "hub_error", relay.body)
		return bridge_local_response_data(request_id, relay.body)
	}
	if owner == "" do return bridge_local_response_error(request_id, "search_unavailable", "Bridge owner is unavailable")
	if audience_for != nil && (strings.contains(plan.filter.kinds, "topic-section") || strings.contains(plan.filter.kinds, "message")) {
		audience := bridge_recall_audience(rec, audience_for, timing)
		plan.filter.viewer_project = audience.project_id
		plan.filter.viewer_template = audience.template_id
		plan.filter.all_topics = recall_wants_all_topics(plan.filter)
		plan.filter.conversation = audience.conversation_id
		includes := agent_search_csv(object, "conversation_ids")
		excludes := agent_search_csv(object, "not_in_conversation_ids")
		ta := context.temp_allocator
		if (includes != "" && !slice.contains(strings.split(includes, ",", ta), audience.conversation_id)) ||
		   (excludes != "" && slice.contains(strings.split(excludes, ",", ta), audience.conversation_id)) {
			plan.filter.conversation = ""
		}
	}

	fingerprint := agent_search_request_fingerprint(plan, object, rec.agent_instance_id)
	if fingerprint == "" do return bridge_local_response_error(request_id, "search_unavailable", "Could not bind search cursor")
	cursor := Agent_Search_Cursor{fingerprint = fingerprint, rank_time = time.to_unix_seconds(time.now())}
	if raw_cursor != "" {
		valid: bool
		cursor, valid = agent_search_cursor_decode(raw_cursor)
		if !valid || cursor.fingerprint != fingerprint {
			return bridge_local_response_error(request_id, "validation_failed", "Invalid bridge search cursor")
		}
	}
	initial_generation, unlocked := bridge_recall_index_admission(state)
	buffer: [1024]f32
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	vector: Recall_Query_Vector
	embed_start := recall_timing_start(timing)
	if unlocked && plan.filter.kinds != "" && (raw_cursor == "" || cursor.model_fingerprint != "") do vector = vector_for(state, plan.query, buffer[:])

	if timing != nil do timing.embedding = time.tick_since(embed_start)
	retrieved := make([dynamic]string,context.temp_allocator)
	defer if state == &bridge_task_chain_search_state {
		for citation in retrieved do bridge_topic_health_capture(.Topic_Retrieved,citation,initial_generation)
	}
	// No network under the index lock. The vault transition cannot complete
	// while materializing a decrypted response.
	lock_start := recall_timing_start(timing)
	sync.rw_mutex_lock(&state.mutex)
	if timing != nil do timing.index_lock = time.tick_since(lock_start)
	defer sync.rw_mutex_unlock(&state.mutex)
	snapshot := agent_search_snapshot(state)
	if raw_cursor != "" && (snapshot != cursor.snapshot ||
	   (cursor.model_fingerprint != "" && (cursor.model_fingerprint != vector.fingerprint ||
	   cursor.vector_revision != state.index.vector_revision || !recall_vectors_usable(&state.index)))) {
		return bridge_local_response_error(request_id, "stale_search_cursor", "Search index changed. Restart without a cursor.")
	}
	cursor.snapshot = snapshot
	notes := make(json.Array, ta)
	if ignored_hub do append(&notes, json.String("hub_only_scopes_not_searched"))
	if state.vault_locked do append(&notes, json.String("vault_locked"))
	else if initial_generation != state.vault_generation || state.index.db == nil do append(&notes, json.String("index_unavailable"))
	groups := make(json.Array, ta)
	more := false
	if !state.vault_locked && initial_generation == state.vault_generation && state.index.db != nil && plan.filter.kinds != "" {
		if !state.index.recall_ready do append(&notes, json.String("index_warming"))
		if state.stale do append(&notes, json.String("index_stale"))
		if vector.fingerprint != state.index.vector_fingerprint || !recall_vectors_usable(&state.index) do vector = {}
		if vector.fingerprint == "" do append(&notes, json.String("semantic_unavailable"))
		else do recall_telemetry_note_semantic()
		cursor.model_fingerprint = vector.fingerprint
		if vector.fingerprint != "" do cursor.vector_revision = state.index.vector_revision
		plan.filter.chains_only = !snapshot.recall_ready
		plan.filter.offset = cursor.offset
		hits, found := recall_hybrid_query(&state.index, plan.query, plan.filter, plan.limit+1,
			vector, time.unix(cursor.rank_time, 0), recall_query_closeness(object), timing = timing, page = plan.limit)
		defer task_chain_search_hits_destroy(hits)
		if !found do return bridge_local_response_error(request_id, "search_unavailable", "Bridge search index could not be queried")
		render_start := recall_timing_start(timing)
		count := min(len(hits), plan.limit)
		for hit, i in hits[:count] {
			if hit.kind == "topic-section" {
				recall_topic_record_use(&state.index,hit.id)
				append(&retrieved,strings.clone(hit.id,context.temp_allocator))
			}
			value := agent_search_local_hit_value(hit)
			hit_object := value.(json.Object)
			hit_object["rank"] = json.Integer(cursor.offset+i+1)
			agent_search_group_append(&groups, json.String(hit.kind), value)
		}
		cursor.offset += count
		more = len(hits) > count
		// The group values borrow hit strings through serialization below.
		if timing != nil do timing.render = time.tick_since(render_start)
		return agent_search_local_response(request_id, groups, notes, cursor, more, plan.limit, timing)
	}
	return agent_search_local_response(request_id, groups, notes, cursor, more, plan.limit, timing)
}

agent_search_local_response :: proc(request_id: string, groups, notes: json.Array, cursor: Agent_Search_Cursor, more: bool, limit: int, timing: ^Recall_Timing = nil) -> string {
	started := recall_timing_start(timing)
	defer if timing != nil do timing.response = time.tick_since(started)
	ta := context.temp_allocator
	page := make(json.Object, allocator = ta)
	page["limit"], page["has_more"], page["next_cursor"] = json.Integer(limit), json.Boolean(more), json.Null{}
	if more {
		token, ok := agent_search_cursor_encode(cursor)
		if !ok do return bridge_local_response_error(request_id, "search_unavailable", "Could not encode search cursor")
		page["next_cursor"] = json.String(token)
	}
	data := make(json.Object, allocator = ta)
	data["groups"], data["warnings"] = groups, notes
	root := make(json.Object, allocator = ta)
	root["data"], root["page"] = data, page
	wire, err := json.marshal(root, allocator = ta)
	if err != nil do return bridge_local_response_error(request_id, "search_unavailable", "Could not encode search response")
	defer if len(wire) > 0 do crypto.zero_explicit(raw_data(wire), len(wire))
	return bridge_local_response_data(request_id, string(wire))
}
