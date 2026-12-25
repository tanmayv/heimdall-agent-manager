package main

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

// bridge_mcp_recall answers a verified recall.search job from this bridge's index.
// Like the palette it searches as the owner, but only the kinds the signed consent
// lets the client read. Memory and topic usage are not recorded: no agent launched
// here read them.
// The result is temp-allocated; the caller wipes it.
bridge_mcp_recall :: proc(job: vault.Control_Job, owner: string, state: ^Task_Chain_Search_State) -> (string, bool) {
	ta := context.temp_allocator
	request, ok := vault.control_recall_request(job)
	if !ok do return "", false
	scopes := make([dynamic]string, 0, len(request.kinds), ta)
	for kind in request.kinds {
		scope := kind
		if kind == "chain" do scope = "task-chain"
		if kind == "topic" do scope = "topic-section"
		append(&scopes, scope)
	}
	params, params_err := json.marshal(struct {
		query, scopes, project_ids, chain_ids: string,
		limit: int,
	}{request.query, strings.join(scopes[:], ",", ta), request.project_id, request.chain_id, request.limit}, allocator = ta)
	if params_err != nil do return "", false
	defer crypto.zero_explicit(raw_data(params), len(params))
	wire, _, code, _ := bridge_recall_run(string(params), owner, state, owner_view = true)
	defer if len(wire) > 0 do crypto.zero_explicit(raw_data(wire), len(wire))
	if code != "" do return "", false
	bundle: contracts.Agent_Recall_Bundle
	if json.unmarshal_string(wire, &bundle, .JSON, ta) != nil do return "", false
	defer for item in bundle.items {
		crypto.zero_explicit(raw_data(item.title), len(item.title))
		crypto.zero_explicit(raw_data(item.excerpt), len(item.excerpt))
	}
	items := make([dynamic]vault.Control_Recall_Item, 0, len(bundle.items), ta)
	for item in bundle.items {
		if !vault.control_recall_kind_requested(request, vault.control_recall_item_kind(item.source.kind)) do return "", false
		kind, id := item.source.kind, item.source.id
		switch kind {
		case "task-chain": kind = "chain"
		case "topic-section":
			// The topic is what topics.read opens; the title names the section.
			kind = "topic"
			if topic := recall_topic_citation_id(id); topic != "" do id = topic
		}
		append(&items, vault.Control_Recall_Item{
			kind = kind, id = id, title = item.title, excerpt = item.excerpt,
			project_id = item.source.project_id, chain_id = item.source.chain_id,
			task_id = item.source.task_id, conversation_id = item.source.conversation_id, updated_at = item.source.updated_at,
		})
	}
	encoded, err := json.marshal(vault.Control_Recall_Result{items = items[:], warnings = bundle.warnings}, allocator = ta)
	return string(encoded), err == nil
}
