package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import topicvault "odin_test:lib/topicvault"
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
	bridge_task_chain_search_set_vault_locked(false)
	defer bridge_task_chain_search_set_vault_locked(false)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	title, sealed := vault.seal_string("revocable", &kr)
	if !testing.expect(t, sealed) do return
	defer delete(title)
	generation, _ := bridge_task_chain_search_admission()
	doc := contracts.Recall_Feed_Document{revision = 1, operation = "upsert", owner_user_id = "test", kind = "memory", id = "mem", title = title}
	page := contracts.Recall_Feed_Page{next_revision = 1, documents = []contracts.Recall_Feed_Document{doc}}
	if !testing.expect(t, bridge_recall_feed_apply_page(page, "test", &kr, generation)) do return
	bridge_task_chain_search_set_vault_locked(true)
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


// Exercise the actual producer and consumer with a valid sealed sibling. The
// malformed field is neither a legacy omission nor a partial upsert.
@(test)
recall_feed_stored_malformed_title_evicts_sealed_body :: proc(t: ^testing.T) {
	conn, db_ok, _ := sqlite.open(":memory:")
	if !testing.expect(t, db_ok) do return
	defer sqlite.close(&conn)
	migrated, migration_error := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, migration_error.message) do return
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl, &conn)
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	title, title_ok := vault.seal_string("zinc", &kr)
	defer delete(title)
	body, body_ok := vault.seal_string("tantalum", &kr)
	defer delete(body)
	if !testing.expect(t, title_ok && body_ok) do return
	if !testing.expect(t, sqlite.exec(&conn, fmt.tprintf(
		"INSERT INTO memories(memory_id,owner_user_id,status,title,body,created_at,updated_at) VALUES('memory','owner','active','%s','%s','1','1');",
		title, body))) {
		return
	}

	apply_wire :: proc(t: ^testing.T, index: ^Task_Chain_Search_Index, page: contracts.Recall_Feed_Page, kr: ^vault.Vault_Keyring) -> bool {
		raw, err := json.marshal(struct {data: contracts.Recall_Feed_Page}{page}, allocator = context.temp_allocator)
		if !testing.expect(t, err == nil) do return false
		decoded, ok := bridge_recall_feed_decode(string(raw))
		return testing.expect(t, ok && recall_feed_apply_page(index, decoded, "owner", kr))
	}
	first, first_err := iface.taskchain_recall_feed_page(&repo, "owner", 0, 10)
	if !testing.expect(t, first_err.code == .None && len(first.documents) == 1) do return
	if !apply_wire(t, &index, first, &kr) do return
	hits, queried := task_chain_search_index_query_filtered(&index, "tantalum", {}, 2)
	defer task_chain_search_hits_destroy(hits)
	testing.expect(t, queried && len(hits) == 1)

	bad :: "vault:v2:0123456789abcdef:e1:AA=="
	if !testing.expect(t, sqlite.exec(&conn, fmt.tprintf("UPDATE memories SET title='%s' WHERE memory_id='memory';", bad))) do return
	delta, delta_err := iface.taskchain_recall_feed_page(&repo, "owner", first.next_revision, 10)
	if !testing.expect(t, delta_err.code == .None && len(delta.documents) == 1) do return
	doc := delta.documents[0]
	testing.expect(t, doc.operation == "delete" && doc.title == "" && doc.body == "")
	wire, _ := json.marshal(delta, allocator = context.temp_allocator)
	testing.expect(t, !strings.contains(string(wire), bad) && !strings.contains(string(wire), body))
	if !apply_wire(t, &index, delta, &kr) do return
	remaining, searched := task_chain_search_index_query_filtered(&index, "zinc tantalum", {}, 2)
	defer task_chain_search_hits_destroy(remaining)
	testing.expect(t, searched && len(remaining) == 0)
}

@(test)
recall_feed_indexed_children_follow_current_parent_state :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	sealed, ok := vault.seal_string("vanadium", &kr)
	if !testing.expect(t, ok) do return
	defer delete(sealed)
	docs := []contracts.Recall_Feed_Document{
		{revision = 1, operation = "upsert", kind = "task", id = "task", task_id = "task", owner_user_id = "owner", state = "in_progress", title = sealed},
		{revision = 2, operation = "upsert", kind = "comment", id = "comment", task_id = "task", owner_user_id = "owner", state = "in_progress", body = sealed},
		{revision = 3, operation = "upsert", kind = "handoff", id = "task", task_id = "task", attempt_no = 1, owner_user_id = "owner",
			state = "in_progress", summary = sealed, decisions = []string{sealed}, dead_ends = []string{sealed}},
	}
	if !testing.expect(t, recall_feed_apply_page(&index, {next_revision = 3, documents = docs}, "owner", &kr)) do return
	filter := Task_Chain_Search_Filter{kinds = "comment,handoff,decision,dead_end", owner = "owner", status = "in_progress"}
	old, old_ok := task_chain_search_index_query_filtered(&index, "vanadium", filter, 10)
	defer task_chain_search_hits_destroy(old)
	testing.expect(t, old_ok && len(old) == 4)
	docs[0].revision, docs[0].state = 4, "done"
	if !testing.expect(t, recall_feed_apply_page(&index, {next_revision = 4, documents = docs[:1]}, "owner", &kr)) do return
	stale, stale_ok := task_chain_search_index_query_filtered(&index, "vanadium", filter, 10)
	defer task_chain_search_hits_destroy(stale)
	testing.expect(t, stale_ok && len(stale) == 0)
	filter.status = "done"
	current, current_ok := task_chain_search_index_query_filtered(&index, "vanadium", filter, 10)
	defer task_chain_search_hits_destroy(current)
	testing.expect(t, current_ok && len(current) == 4)
	for hit in current do testing.expect_value(t, hit.status, "done")
}

@(test)
recall_feed_topic_archive_removes_search_and_bootstrap_then_restores :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, migrate_err := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, migrate_err.message) do return
	content_impl: sqlite.Content_Repo_SQLite
	topics := sqlite.new_content_repository(&content_impl, &conn)
	feed_impl: sqlite.Taskchain_Repo_SQLite
	feed := sqlite.new_taskchain_repository(&feed_impl, &conn)
	index, ready := task_chain_search_index_open()
	if !testing.expect(t, ready) do return
	defer task_chain_search_index_close(&index)
	kr := kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	header, _ := topicvault.seal_header({title="Canary rotation",pinned=true}, &kr)
	key, _ := vault.seal_string("canary-rotation", &kr, context.temp_allocator)
	section, _ := topicvault.seal(contracts.Topic_Section{title="Rollout",claims={{text="Tantalum canary"}}}, &kr)
	id :: "ktop_canary"
	row := contracts.Topic_Sealed{topic_id=id, header=header, sealed_key=key, sections={section}}
	tag :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	if !testing.expect(t, topics.create_topic(topics.ctx,"owner",row,tag).code == .None) do return

	cursor: i64
	for phase in 0..<3 {
		page, err := iface.taskchain_recall_feed_page(&feed, "owner", cursor, 10, true)
		if !testing.expect(t, err.code == .None && len(page.documents) == 1, err.message) do return
		doc := page.documents[0]
		archived := phase == 1
		testing.expect(t, doc.id == id && doc.operation == ("delete" if archived else "upsert"))
		if archived {
			testing.expect(t, doc.topic.header == "" && doc.topic.sealed_key == "" && len(doc.topic.sections) == 0)
			// An already archived row must not hydrate even from a historical upsert.
			replay, replay_err := iface.taskchain_recall_feed_page(&feed, "owner", 0, 10, true)
			testing.expect(t, replay_err.code == .None && len(replay.documents) == 2 &&
				replay.documents[0].operation == "delete" && replay.documents[0].topic.header == "")
		}
		raw, enc := json.marshal(struct{data: contracts.Recall_Feed_Page}{page}, allocator=context.temp_allocator)
		if !testing.expect(t, enc == nil) do return
		wire, ok := bridge_recall_feed_decode(string(raw))
		if !testing.expect(t, ok && recall_feed_apply_page(&index, wire, "owner", &kr)) do return
		hits, queried := task_chain_search_index_query_filtered(&index, "tantalum", {owner="owner",kinds="topic-section"}, 5)
		testing.expect(t, queried && len(hits) == (0 if archived else 1))
		task_chain_search_hits_destroy(hits)
		suffix := recall_bootstrap_topic_suffix(&index, "owner", "tantalum", {})
		testing.expect(t, strings.contains(suffix, "Canary rotation") == !archived)
		recall_feed_destroy_plain(suffix)
		cursor = page.next_revision
		if phase < 2 {
			change := topics.set_topic_archived(topics.ctx, "owner", id, i64(phase+1), !archived, "")
			if !testing.expect(t, change.code == .None, change.message) do return
		}
	}
}
