package main

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"

// Owner recall for the UI command palette: op "recall" on the sealed task-chain
// search relay (the same Hub-blind envelope as recall_citations). The Hub never
// sees the query, excerpts or item IDs.
PALETTE_RECALL_MAX_LIMIT :: 20
PALETTE_RECALL_KEYS :: [?]string{"query", "scopes", "project_ids", "chain_ids", "task_ids", "limit", "token_budget"}

// task_chain_search_recall_response ranks one palette recall for the enrolled
// owner and returns the plaintext response to seal, or an error cause.
task_chain_search_recall_response :: proc(plain, owner_user_id, request_id, bridge_id: string,
	state_arg: ^Task_Chain_Search_State = nil, enrolled_owner := "") -> (response: string, code: string) {
	enrolled := enrolled_owner if enrolled_owner != "" else bridge_enrolled_owner_user_id(bridge_config.daemon_id)
	if owner_user_id == "" || enrolled != owner_user_id do return "", "invalid_envelope"
	params, params_code := palette_recall_params(plain)
	if params_code != "" do return "", params_code
	state := state_arg if state_arg != nil else &bridge_task_chain_search_state
	wire, _, cause, _ := bridge_recall_run(params, owner_user_id, state, owner_view = true, cancel_request_id = request_id)
	defer if len(wire) > 0 do crypto.zero_explicit(raw_data(wire), len(wire))
	switch cause {
	case "": // ok
	case "validation_failed": return "", "query_too_short"
	case "cancelled": return "", "cancelled"
	case: return "", "search_not_ready"
	}
	b := strings.builder_make()
	strings.write_string(&b, `{"op":"recall","request_id":"`); bridge_runtime_write_json_string(&b, request_id)
	strings.write_string(&b, `","bridge_id":"`); bridge_runtime_write_json_string(&b, bridge_id)
	strings.write_string(&b, `","bundle":`); strings.write_string(&b, wire)
	strings.write_string(&b, `}`)
	return strings.to_string(b), ""
}

// palette_recall_params keeps only the recall fields a palette may send and
// re-encodes them. Anything else (agent-only fields such as near_* boosts or
// include_archived) is refused rather than ignored.
palette_recall_params :: proc(plain: string) -> (string, string) {
	ta := context.temp_allocator
	value, err := json.parse(transmute([]byte)plain, json.DEFAULT_SPECIFICATION, true, ta)
	object, ok := value.(json.Object)
	if err != .None || !ok do return "", "invalid_envelope"
	out := make(json.Object, allocator = ta)
	for key, field in object {
		switch key {
		case "op", "request_id": continue
		}
		allowed := false
		for k in PALETTE_RECALL_KEYS do if k == key { allowed = true; break }
		if !allowed do return "", "invalid_envelope"
		out[key] = field
	}
	query := strings.trim_space(string(out["query"].(json.String) or_else ""))
	if len(query) < 2 || len(query) > contracts.AGENT_RECALL_MAX_QUERY_BYTES do return "", "query_too_short"
	limit, has_limit := out["limit"].(json.Integer)
	if !has_limit || limit < 1 || limit > PALETTE_RECALL_MAX_LIMIT do return "", "limit_exceeded"
	encoded, encode_err := json.marshal(out, allocator = ta)
	if encode_err != nil do return "", "invalid_envelope"
	return string(encoded), ""
}
