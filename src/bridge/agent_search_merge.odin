package main

import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import domain "odin_test:hub/domain"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"

AGENT_SEARCH_DEFAULT_LOCAL_LIMIT :: 20
AGENT_SEARCH_CURSOR_PREFIX :: "bridge-search-v1."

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
	if owner == "" || plan.query == "" || agent_search_csv(params, "conversation_ids") != "" do return plan
	scopes := agent_search_csv(params, "scopes")
	kinds := make([dynamic]string, context.temp_allocator)
	all := scopes == ""
	for scope in strings.split(scopes, ",", context.temp_allocator) {
		if scope == "all" do all = true
		switch domain.normalize_search_type(scope) {
		case "task-chain": append(&kinds, "task-chain")
		case "task": append(&kinds, "task", "handoff", "decision", "dead_end", "hiccup")
		case "comment": append(&kinds, "comment")
		case "memory": append(&kinds, "memory")
		}
	}
	if all do append(&kinds, "task-chain", "task", "handoff", "decision", "dead_end", "comment", "memory", "hiccup")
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
	local_offset, hub_offset: int,
	local_done: bool,
	hub_cursor: string,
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
		f.exclude, agent_search_csv(object, "scopes"), agent_search_csv(object, "not_in_conversation_ids"),
		fmt.tprintf("%d", plan.limit),
	}, allocator = ta)
	if err != nil do return ""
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
	   cursor.local_offset < 0 || cursor.hub_offset < 0 || cursor.hub_offset > TASK_CHAIN_SEARCH_RPC_MAX_LIMIT {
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

// Local BM25 hits precede the Hub list. The two stores' scores are not
// comparable. Resume in the exact local offset and Hub page/slot, and suppress
// duplicate Hub IDs by testing membership in the same filtered local result.
agent_search_merge_page :: proc(root: json.Object, local_hits: []Task_Chain_Search_Hit, cursor: ^Agent_Search_Cursor,
	index: ^Task_Chain_Search_Index, plan: Agent_Search_Local_Plan) -> bool {
	data, ok := root["data"].(json.Object)
	if !ok do return false
	hub_groups, groups_ok := data["groups"].(json.Array)
	page, page_ok := root["page"].(json.Object)
	if !groups_ok || !page_ok do return false
	groups := make(json.Array, context.temp_allocator)
	local_count := min(len(local_hits), plan.limit)
	for hit in local_hits[:local_count] do agent_search_group_append(&groups, json.String(hit.kind), agent_search_local_hit_value(hit))
	cursor.local_offset += local_count
	cursor.local_done = len(local_hits) <= local_count
	emitted := local_count
	position := 0
	pending := !cursor.local_done
	if !pending {
		hub_page: for group in hub_groups {
			entry, group_ok := group.(json.Object)
			if !group_ok do return false
			kind, kind_ok := entry["type"].(json.String)
			hits, hits_ok := entry["hits"].(json.Array)
			if !kind_ok || !hits_ok do return false
			for hit in hits {
				position += 1
				if position <= cursor.hub_offset do continue
				value, hit_ok := hit.(json.Object)
				id, id_ok := value["id"].(json.String)
				if !hit_ok || !id_ok do return false
				if agent_search_hit_is_local(index, plan, string(kind), string(id)) do continue
				if emitted == plan.limit {
					pending = true
					break hub_page
				}
				agent_search_group_append(&groups, kind, hit)
				emitted += 1
			}
		}
		if pending {
			cursor.hub_offset = position - 1
		} else {
			next, _ := page["next_cursor"].(json.String)
			more, _ := page["has_more"].(json.Boolean)
			pending = bool(more) && next != ""
			if pending {
				cursor.hub_cursor = string(next)
				cursor.hub_offset = 0
			}
		}
	}
	page["limit"] = json.Integer(plan.limit)
	page["has_more"] = json.Boolean(pending)
	page["next_cursor"] = json.Null{}
	if pending {
		token, encoded := agent_search_cursor_encode(cursor^)
		if !encoded do return false
		page["next_cursor"] = json.String(token)
	}
	data["groups"] = groups
	return true
}

agent_search_hit_is_local :: proc(index: ^Task_Chain_Search_Index, plan: Agent_Search_Local_Plan, kind, id: string) -> bool {
	filter := plan.filter
	if id == "" do return false
	in_scope := false
	for candidate in strings.split(filter.kinds, ",", context.temp_allocator) {
		if kind == candidate { in_scope = true; break }
	}
	if !in_scope do return false
	filter.kinds, filter.id, filter.offset = kind, id, 0
	hits, ok := task_chain_search_index_query_filtered(index, plan.query, filter, 1)
	defer task_chain_search_hits_destroy(hits)
	return ok && len(hits) > 0
}

Bridge_Agent_Search_Relay :: #type proc(path: []string, method, params: string, rec: Bridge_Local_Agent_Token_Record, timeout_ms: int) -> Bridge_Local_Relay_Result

bridge_agent_search_rpc :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	reply := bridge_agent_search_rpc_via(request_id, params, rec, bridge_enrolled_owner_user_id(bridge_config.daemon_id),
		&bridge_task_chain_search_state, bridge_local_relay_agent_envelope)
	ids := agent_search_returned_memory_ids(reply)
	if len(ids) != 0 {
		credential := bridge_credential_snapshot()
		defer delete(credential)
		_ = bridge_report_memory_usage(.Retrieved, ids, "", credential)
	}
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
	state: ^Task_Chain_Search_State, relay_search: Bridge_Agent_Search_Relay) -> string {
	params := params if strings.trim_space(params) != "" else "{}"
	if strings.trim_space(rec.instance_token) == "" do return bridge_local_response_error(request_id, "unavailable", "Bridge-held instance token is unavailable")
	ta := context.temp_allocator
	value, err := json.parse(transmute([]byte)params, json.DEFAULT_SPECIFICATION, true, ta)
	object, object_ok := value.(json.Object)
	if err != .None || !object_ok do return bridge_local_response_error(request_id, "validation_failed", "Search params must be a JSON object")
	plan := bridge_agent_search_local_plan(object, owner)
	if strings.contains(plan.query, vault.VAULT_V2_PREFIX) do return bridge_local_response_error(request_id, "validation_failed", "Search query contains a vault envelope")

	raw_cursor := string(object["cursor"].(json.String) or_else "")
	bridge_cursor := strings.has_prefix(raw_cursor, AGENT_SEARCH_CURSOR_PREFIX)
	cursor: Agent_Search_Cursor
	fingerprint := agent_search_request_fingerprint(plan, object, rec.agent_instance_id) if plan.filter.kinds != "" else ""
	if bridge_cursor {
		valid: bool
		cursor, valid = agent_search_cursor_decode(raw_cursor)
		if !valid || fingerprint == "" || fingerprint != cursor.fingerprint {
			return bridge_local_response_error(request_id, "validation_failed", "Invalid bridge search cursor")
		}
		object["cursor"] = json.String(cursor.hub_cursor)
	}
	wire := params
	if bridge_cursor {
		encoded, enc_err := json.marshal(value, allocator = ta)
		if enc_err != nil do return bridge_local_response_error(request_id, "validation_failed", "Invalid search parameters")
		wire = string(encoded)
	}
	relay := relay_search(route_path("api", "v1", "agent-actions", "search"), "agent.search", wire, rec, httpc.LONG_TRANSFER_TIMEOUT_MS)
	defer delete(relay.body)
	if !relay.ok do return bridge_local_relay_failure(request_id, "Hub relay failed", relay)
	if relay.status < 200 || relay.status >= 300 do return bridge_local_response_error(request_id, "hub_error", relay.body)
	if plan.filter.kinds == "" || (raw_cursor != "" && !bridge_cursor) do return bridge_local_response_data(request_id, relay.body)

	// Hold the read lock through serialization, so vault lock cannot complete
	// during materialization of a decrypted response. No network I/O under lock.
	sync.rw_mutex_shared_lock(&state.mutex)
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	snapshot := agent_search_snapshot(state)
	if bridge_cursor && snapshot != cursor.snapshot do return bridge_local_response_error(request_id, "stale_search_cursor", "Search index changed. Restart without a cursor.")
	if !snapshot.chain_ready && !snapshot.recall_ready do return bridge_local_response_data(request_id, relay.body)
	cursor.snapshot = snapshot
	cursor.fingerprint = fingerprint
	plan.filter.chains_only = !snapshot.recall_ready
	plan.filter.offset = cursor.local_offset

	local_hits: []Task_Chain_Search_Hit
	if !cursor.local_done {
		queried: bool
		local_hits, queried = task_chain_search_index_query_filtered(&state.index, plan.query, plan.filter, plan.limit + 1)
		if !queried do return bridge_local_response_error(request_id, "search_unavailable", "Bridge search index could not be queried")
	}
	defer task_chain_search_hits_destroy(local_hits)
	if len(local_hits) == 0 && !bridge_cursor do return bridge_local_response_data(request_id, relay.body)
	hub, parse_err := json.parse(transmute([]byte)relay.body, json.DEFAULT_SPECIFICATION, true, ta)
	root, root_ok := hub.(json.Object)
	if parse_err != .None || !root_ok || !agent_search_merge_page(root, local_hits, &cursor, &state.index, plan) {
		return bridge_local_response_error(request_id, "hub_error", "Unexpected search response from Hub")
	}
	merged, merr := json.marshal(hub, allocator = ta)
	if merr != nil do return bridge_local_response_error(request_id, "search_unavailable", "Could not encode search response")
	return bridge_local_response_data(request_id, string(merged))
}
