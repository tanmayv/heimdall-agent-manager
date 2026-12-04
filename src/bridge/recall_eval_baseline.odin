package main

import "core:strings"
import recall_eval "odin_test:lib/recall_eval"
import "odin_test:lib/vault"

// recall_eval_chain_baseline evaluates a caller-owned, already parsed fixture
// against a fresh in-memory index. It does not use the running Bridge's vault,
// network, index state, or search relay.
recall_eval_chain_baseline :: proc(fixture: recall_eval.Fixture) -> (recall_eval.Report, bool) {
	return recall_eval_lexical(fixture, chains_only = true)
}

recall_eval_lexical :: proc(fixture: recall_eval.Fixture, chains_only := false) -> (recall_eval.Report, bool) {
	// Reject even malformed envelope tokens before indexing or querying. A
	// partially decrypted fixture is an error, not a different benchmark.
	for d in fixture.docs {
		if strings.contains(d.title, vault.VAULT_V2_PREFIX) ||
		   strings.contains(d.body, vault.VAULT_V2_PREFIX) {
			return {}, false
		}
	}
	for q in fixture.questions {
		if strings.contains(q.query, vault.VAULT_V2_PREFIX) do return {}, false
	}

	index, opened := task_chain_search_index_open()
	if !opened do return {}, false
	defer task_chain_search_index_close(&index)

	documents := 0
	for d, i in fixture.docs {
		if chains_only && d.kind != "chain" do continue
		if !task_chain_search_index_upsert(&index, Task_Chain_Search_Document{
			kind = d.kind if d.kind != "chain" else "task-chain",
			id = d.id, chain_id = d.chain_id, project_id = d.project_id, status = "active",
			source_revision = i64(i + 1), updated_at = d.updated_at,
			title = d.title, description = d.body,
		}) {
			return {}, false
		}
		documents += 1
	}
	if documents == 0 do return {}, false

	retrieve :: proc(query: string, k: int, user: rawptr) -> ([]string, bool) {
		hits, ok := task_chain_search_index_query_filtered((^Task_Chain_Search_Index)(user), query, {}, k)
		defer task_chain_search_hits_destroy(hits)
		if !ok do return nil, false
		ids := make([]string, len(hits), context.temp_allocator)
		for h, i in hits do ids[i] = strings.clone(h.id, context.temp_allocator)
		return ids, true
	}
	return recall_eval.run(fixture, retrieve, &index)
}
