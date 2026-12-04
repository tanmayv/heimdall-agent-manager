package main

import "core:encoding/json"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

// An update with no usable envelope must suppress the old terms, not index
// ciphertext or keep serving stale plaintext. A tombstone must be replay-safe.
@(test)
recall_feed_replaces_and_drops_unopenable_content :: proc(t: ^testing.T) {
	index, ok := task_chain_search_index_open()
	if !testing.expect(t, ok) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	old, sealed := vault.seal_string("obsolete tungsten", &kr)
	if !testing.expect(t, sealed) do return
	defer delete(old)
	doc := contracts.Recall_Feed_Document{revision = 1, operation = "upsert", owner_user_id = "test", kind = "memory", id = "mem", title = old}
	if !testing.expect(t, recall_feed_apply_page(&index, {next_revision = 1, documents = []contracts.Recall_Feed_Document{doc}}, "test", &kr)) do return
	hits, found := task_chain_search_index_query_filtered(&index, "tungsten", {}, 10)
	defer task_chain_search_hits_destroy(hits)
	testing.expect(t, found && len(hits) == 1)

	doc.revision = 2
	doc.title = "vault:v2:0011223344556677:e1:undecipherable"
	doc.body = old // One openable field may not rescue a partially sealed replacement.
	if !testing.expect(t, recall_feed_apply_page(&index, {next_revision = 2, documents = []contracts.Recall_Feed_Document{doc}}, "test", &kr)) do return
	for query in ([?]string{"tungsten", "undecipherable"}) {
		misses, queried := task_chain_search_index_query_filtered(&index, query, {}, 10)
		defer task_chain_search_hits_destroy(misses)
		testing.expect(t, queried && len(misses) == 0)
	}
	doc.revision, doc.operation = 3, "delete"
	testing.expect(t, recall_feed_apply_page(&index, {next_revision = 3, documents = []contracts.Recall_Feed_Document{doc}}, "test", &kr))
	testing.expect(t, recall_feed_apply_page(&index, {next_revision = 3, documents = []contracts.Recall_Feed_Document{doc}}, "test", &kr))
	testing.expect_value(t, index.recall_revision, i64(3))
}

// Late pages captured before lock cannot recreate a cleared index.
@(test)
recall_feed_vault_lock_revokes_pending_pages :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	bridge_task_chain_search_lock()
	defer bridge_task_chain_search_lock()
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	title, sealed := vault.seal_string("revocable", &kr)
	if !testing.expect(t, sealed) do return
	defer delete(title)
	generation := bridge_task_chain_search_generation()
	doc := contracts.Recall_Feed_Document{revision = 1, operation = "upsert", owner_user_id = "test", kind = "memory", id = "mem", title = title}
	page := contracts.Recall_Feed_Page{next_revision = 1, documents = []contracts.Recall_Feed_Document{doc}}
	if !testing.expect(t, bridge_recall_feed_apply_page(page, "test", &kr, generation)) do return
	bridge_task_chain_search_lock()
	testing.expect_value(t, bridge_recall_feed_revision(), i64(0))
	testing.expect(t, !bridge_recall_feed_apply_page(page, "test", &kr, generation))
}


@(test)
recall_feed_replaces_handoff_parts_from_wire_without_touching_other_attempts :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	text, sealed := vault.seal_string("zirconium", &kr)
	if !testing.expect(t, sealed) do return
	defer delete(text)
	documents := []contracts.Recall_Feed_Document{
		{revision = 1, operation = "upsert", kind = "handoff", id = "task", attempt_no = 1, owner_user_id = "owner", decisions = []string{text}},
		{revision = 2, operation = "upsert", kind = "handoff", id = "task", attempt_no = 2, owner_user_id = "owner", dead_ends = []string{text}},
	}
	wire := struct {data: contracts.Recall_Feed_Page}{{next_revision = 2, has_more = true, documents = documents}}
	raw, marshal_error := json.marshal(wire, allocator = context.temp_allocator)
	if !testing.expect(t, marshal_error == nil) do return
	page, decoded := bridge_recall_feed_decode(string(raw))
	if !testing.expect(t, decoded) do return
	if !testing.expect(t, recall_feed_apply_page(&index, page, "owner", &kr)) do return
	hits, queried := task_chain_search_index_query_filtered(&index, "zirconium", {}, 10)
	defer task_chain_search_hits_destroy(hits)
	testing.expect(t, queried && len(hits) == 2)
	documents[0].revision = 3
	documents[0].decisions = nil
	replacement := contracts.Recall_Feed_Page{next_revision = 3, documents = documents[:1]}
	if !testing.expect(t, recall_feed_apply_page(&index, replacement, "owner", &kr)) do return
	if !testing.expect(t, recall_feed_apply_page(&index, page, "owner", &kr)) do return
	remaining, searched := task_chain_search_index_query_filtered(&index, "zirconium", {}, 10)
	defer task_chain_search_hits_destroy(remaining)
	if testing.expect(t, searched && len(remaining) == 1) do testing.expect_value(t, remaining[0].id, "task:2:dead_end:1")
	testing.expect_value(t, index.recall_revision, i64(3))
}
