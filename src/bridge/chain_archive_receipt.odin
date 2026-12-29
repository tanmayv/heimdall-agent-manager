package main

import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

bridge_chain_digest_receipt_id :: proc(object, ciphertext, plaintext: string) -> i64 {
	// Legacy descriptions carry no completion id. Never send receipts for
	// empty digests or for text rejected by local indexing.
	id, found := bridge_provider_json_extract_int(object,"digest_completion_id")
	if !found || id <= 0 || !strings.has_prefix(ciphertext,"vault:") ||
	   strings.trim_space(plaintext) == "" || strings.contains(plaintext,"vault:") {
		return 0
	}
	return i64(id)
}

// With `skips`, documents the index refuses are left out and appended to it
// (see bridge_task_chain_search_rebuild) instead of failing the page.
bridge_chain_search_publish_page :: proc(docs: []Task_Chain_Search_Document, changes: []Task_Chain_Search_Change,
                                         before, after, generation: i64, send := bridge_chain_digest_send_receipts,
                                         skips: ^[dynamic]Task_Chain_Search_Skip = nil) -> bool {
	first_skip := len(skips^) if skips != nil else 0
	applied := bridge_task_chain_search_rebuild(docs, after, generation, skips) if before == 0 else
		bridge_task_chain_search_apply_ordered_changes(changes, after, generation, skips)
	if !applied do return false
	refused := skips[first_skip:] if skips != nil else nil
	// The receipt is emitted only after the local index transaction commits,
	// and never for a document the index refused.
	if bridge_chain_digest_acknowledge(docs, changes, send, refused) do return true
	bridge_chain_digest_retry(before, after, generation)
	return false
}

@(private = "file")
bridge_chain_digest_refused :: proc(refused: []Task_Chain_Search_Skip, chain_id: string) -> bool {
	for skip in refused do if skip.stage == .Apply && skip.chain_id == chain_id do return true
	return false
}

bridge_chain_digest_acknowledge :: proc(docs: []Task_Chain_Search_Document, changes: []Task_Chain_Search_Change,
                                        send := bridge_chain_digest_send_receipts, refused: []Task_Chain_Search_Skip = nil) -> bool {
	ids := make([dynamic]i64)
	defer delete(ids)
	for doc in docs {
		if doc.digest_completion_id > 0 && !bridge_chain_digest_refused(refused, doc.chain_id) do append(&ids,doc.digest_completion_id)
	}
	for change in changes {
		if change.operation != "upsert" || change.document.digest_completion_id <= 0 do continue
		if !bridge_chain_digest_refused(refused, change.chain_id) do append(&ids,change.document.digest_completion_id)
	}
	for start := 0; start < len(ids); start += contracts.Recall_Completion_Index_Batch {
		end := min(start+contracts.Recall_Completion_Index_Batch,len(ids))
		if !send(ids[start:end]) do return false
	}
	return true
}

bridge_chain_digest_send_receipts :: proc(ids: []i64) -> bool {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	if credential == "" do return false
	headers := [?]httpc.Header{httpc.bearer(credential)}
	wire := httpc.json_body(contracts.Recall_Completion_Index_Receipt{completion_ids=ids})
	resp, err := bridge_http_request_retry({
		method=.POST,url=bridge_hub_url(),path={"api","v1","bridge","recall","completions","indexed"},headers=headers[:],body=wire,
	})
	defer httpc.response_destroy(&resp)
	return err == .None && resp.status == 200
}

bridge_chain_digest_retry :: proc(before, after, generation: i64) {
	state := &bridge_task_chain_search_state
	sync.rw_mutex_lock(&state.mutex)
	defer sync.rw_mutex_unlock(&state.mutex)
	// Replaying the page is idempotent. A subsequent vault generation instead
	// starts its own snapshot from zero and cannot inherit this rewind.
	if state.vault_locked || state.vault_generation != generation || state.index.indexed_revision != after do return
	state.index.indexed_revision = before
	state.stale = true
}
