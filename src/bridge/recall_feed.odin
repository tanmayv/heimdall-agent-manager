package main

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

bridge_recall_feed_decode :: proc(body: string) -> (contracts.Recall_Feed_Page, bool) {
	ta := context.temp_allocator
	data, found := jsonx.extract_raw_object(body, "data", true, ta)
	if !found do return {}, false
	if _, revision_found := jsonx.extract_i64_found(data, "next_revision", true); !revision_found do return {}, false
	page: contracts.Recall_Feed_Page
	if json.unmarshal_string(data, &page, allocator = ta) != nil do return {}, false
	return page, true
}

bridge_recall_feed_fetch :: proc(after: i64) -> (string, bool) {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	if credential == "" || strings.trim_space(bridge_config.daemon_url) == "" do return "", false
	headers := [?]httpc.Header{httpc.bearer(credential)}
	buf: [32]byte
	resp, err := bridge_http_request_retry({
		method = .GET, url = bridge_hub_url(), path = {"api", "v1", "bridge", "recall", "documents"},
		query = {{"after_revision", strconv.write_int(buf[:], after, 10)}, {"extended", "1"}}, headers = headers[:],
	})
	defer httpc.response_destroy(&resp)
	if err != .None || resp.status != 200 do return "", false
	return strings.clone(httpc.text(resp)), true
}

// The feed is ciphertext-only. An invalid field never reaches SQLite, and a
// bad replacement drops all old searchable text for that key. A new vault
// keyring resets the index and replays from zero.
recall_feed_replace :: proc(index: ^Task_Chain_Search_Index, wire: contracts.Recall_Feed_Document, kr: ^vault.Vault_Keyring) -> bool {
	if !task_chain_search_index_delete(index, wire.id, wire.revision, wire.kind, wire.attempt_no) do return false
	if wire.kind == "topic" do return recall_topic_replace(index, wire, kr)
	if wire.kind == "task" && (wire.operation == "delete" || wire.history_complete) {
		if !recall_history_delete(index, wire) do return false
	}
	if wire.operation == "delete" do return true
	doc := wire
	doc.acceptance = slice.clone(wire.acceptance, context.temp_allocator)
	doc.decisions = slice.clone(wire.decisions, context.temp_allocator)
	doc.dead_ends = slice.clone(wire.dead_ends, context.temp_allocator)
	owned: [dynamic]string
	defer {
		for plain in owned {
			if len(plain) != 0 do crypto.zero_explicit(raw_data(plain), len(plain))
			delete(plain)
		}
		delete(owned)
	}
	open :: proc(field: ^string, kr: ^vault.Vault_Keyring, owned: ^[dynamic]string) -> bool {
		if field^ == "" do return true
		plain, ok := bridge_decrypt_vault_token(field^, kr)
		if !ok do return false
		append(owned, plain)
		field^ = plain
		return !strings.contains(plain, "vault:")
	}
	for field in ([?]^string{&doc.title, &doc.goal, &doc.summary, &doc.description, &doc.body}) {
		if !open(field, kr, &owned) do return true // retain only the delete
	}
	for fields in ([?][]string{doc.acceptance, doc.decisions, doc.dead_ends}) {
		for &field in fields {
			if !open(&field, kr, &owned) do return true
		}
	}
	projects, enc_err := json.marshal(doc.project_ids)
	defer delete(projects)
	if enc_err != nil do return false
	agents, agents_err := json.marshal(doc.agent_ids)
	defer delete(agents)
	if agents_err != nil do return false

	d := Task_Chain_Search_Document{
		kind = doc.kind, id = doc.id, attempt_no = doc.attempt_no,
		owner_user_id = doc.owner_user_id, chain_id = doc.chain_id, task_id = doc.task_id,
		project_id = doc.project_id, project_ids_json = string(projects), agent_id = doc.agent_id, agent_ids_json = string(agents),
		created_at = doc.created_at, updated_at = doc.updated_at, status = doc.state, chain_status = doc.chain_state,
		source_revision = doc.revision, title = doc.title,
	}
	switch doc.kind {
	case "task":
		if doc.compacted {
			// Keep the task as a metadata-only parent for child state filters.
			// Derive hiccups before stripping its title from the searchable row.
			parent := d
			parent.title = ""
			if !task_chain_search_index_upsert(index, parent) do return false
			if !recall_task_text_store(index, d, doc.goal) do return false
			return !doc.history_complete || recall_history_index(index, d, doc.history, doc.history_attempt_limit, kr)
		}
		parts := make([dynamic]string, 0, len(doc.acceptance) + 2)
		defer delete(parts)
		append(&parts, doc.description, doc.goal)
		for item in doc.acceptance do append(&parts, item)
		d.description = strings.join(parts[:], "\n")
		defer recall_feed_destroy_plain(d.description)
		if !task_chain_search_index_upsert(index, d) do return false
		return !doc.history_complete || recall_history_index(index, d, doc.history, doc.history_attempt_limit, kr)
	case "memory":
		d.description = strings.join({doc.description, doc.body}, "\n")
		defer recall_feed_destroy_plain(d.description)
		return task_chain_search_index_upsert(index, d)
	case "comment", "message":
		d.conversation_id = doc.conversation_id
		d.description = doc.body
		return task_chain_search_index_upsert(index, d)
	case "handoff":
		d.description = doc.summary
		if !doc.compacted && !task_chain_search_index_upsert(index, d) do return false
		for item, i in doc.decisions {
			d.kind, d.part, d.description = "decision", i + 1, item
			if !task_chain_search_index_upsert(index, d) do return false
		}
		for item, i in doc.dead_ends {
			d.kind, d.part, d.description = "dead_end", i + 1, item
			if !task_chain_search_index_upsert(index, d) do return false
		}
		return true
	}
	return false
}

recall_feed_destroy_plain :: proc(value: string) {
	if value != "" do crypto.zero_explicit(raw_data(value), len(value))
	delete(value)
}

// Validate the whole page before mutating. The cursor is an in-memory commit
// record, not a maximum across the unrelated chain feed.
recall_feed_apply_page :: proc(index: ^Task_Chain_Search_Index, page: contracts.Recall_Feed_Page, owner: string, kr: ^vault.Vault_Keyring) -> bool {
	if owner == "" || kr == nil || page.next_revision < 0 do return false
	last: i64
	for doc in page.documents {
		if doc.revision <= last || doc.revision > page.next_revision || doc.id == "" ||
		   doc.owner_user_id != owner || (doc.operation != "delete" && doc.operation != "upsert") {
			return false
		}
		switch doc.kind {
		case "handoff": if doc.attempt_no < 1 do return false
		case "task", "comment", "memory", "topic", "message": if doc.attempt_no != 0 do return false
		case: return false
		}
		if (doc.history_complete || len(doc.history) > 0) && (doc.kind != "task" || doc.operation != "upsert") do return false
		last = doc.revision
	}
	if len(page.documents) == 0 {
		if page.has_more || page.next_revision != index.recall_revision do return false
		index.recall_ready = true
		index.recall_pass_complete = true
		return true
	}
	if last != page.next_revision do return false
	if last <= index.recall_revision { // already committed
		if !page.has_more do index.recall_pass_complete = true
		return true
	}
	if !task_chain_search_exec(index, "BEGIN IMMEDIATE;") do return false
	committed := false
	defer if !committed do _ = task_chain_search_exec(index, "ROLLBACK;")
	for doc in page.documents {
		if doc.revision <= index.recall_revision do continue
		if !recall_feed_replace(index, doc, kr) do return false
	}
	committed = task_chain_search_exec(index, "COMMIT;")
	if !committed do return false
	index.recall_revision = page.next_revision
	if index.vector_fingerprint != "" do recall_index_set_vector_pending(index, true)
	index.recall_ready = true
	if !page.has_more do index.recall_pass_complete = true
	return true
}

bridge_recall_feed_apply_page :: proc(page: contracts.Recall_Feed_Page, owner: string, kr: ^vault.Vault_Keyring, generation: i64) -> bool {
	state := &bridge_task_chain_search_state
	sync.rw_mutex_lock(&state.mutex)
	defer sync.rw_mutex_unlock(&state.mutex)
	if state.vault_locked || state.vault_generation != generation do return false
	if state.index.db == nil {
		index, ok := task_chain_search_index_open()
		if !ok do return false
		state.index = index
	}
	return recall_feed_apply_page(&state.index, page, owner, kr)
}

// True once a feed pass has committed through its last page (an empty feed
// counts), not just its first page. The refresh worker's first-pass retry
// waits on it, so a failure on a later page of the first pass still retries
// in 2 s.
bridge_recall_feed_ready :: proc() -> bool {
	state := &bridge_task_chain_search_state
	sync.rw_mutex_shared_lock(&state.mutex)
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	return state.index.db != nil && state.index.recall_pass_complete
}

bridge_recall_feed_revision :: proc() -> i64 {
	state := &bridge_task_chain_search_state
	sync.rw_mutex_shared_lock(&state.mutex)
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	return state.index.recall_revision
}

bridge_recall_feed_refresh :: proc(kr: ^vault.Vault_Keyring, generation: i64) {
	owner := bridge_enrolled_owner_user_id(bridge_config.daemon_id)
	if owner == "" do return
	after := bridge_recall_feed_revision()
	was_ready := bridge_recall_feed_ready()
	for {
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil do return
		defer virtual.arena_destroy(&scratch)
		context.temp_allocator = virtual.arena_allocator(&scratch)
		body, fetched := bridge_recall_feed_fetch(after)
		if !fetched do return
		defer delete(body)
		page, decoded := bridge_recall_feed_decode(body)
		if !decoded || !bridge_recall_feed_apply_page(page, owner, kr, generation) do return
		if !page.has_more {
			// Once per index (boot, or after a vault lock): the time recall turns ready.
			if !was_ready && bridge_recall_feed_ready() do fmt.printfln("bridge recall: first full feed pass committed (revision %d)", page.next_revision)
			bridge_recall_completion_refresh(owner, kr, generation)
			bridge_topic_automation_tick(kr,generation)
			bridge_knowledge_check_refresh(owner, generation)
			return
		}
		after = page.next_revision
	}
}

// Keeps a compacted task's title and goal beside its metadata-only row.
recall_task_text_store :: proc(index: ^Task_Chain_Search_Index, d: Task_Chain_Search_Document, goal: string) -> bool {
	joined := strings.join({d.title, goal}, "\n")
	defer recall_feed_destroy_plain(joined)
	text := strings.trim_space(joined)
	if text == "" do return true
	stmt: Task_Chain_Search_Stmt
	sql :: `INSERT OR REPLACE INTO recall_task_text(rowid, text)
		SELECT rowid, ? FROM task_chain_search_docs WHERE kind = 'task' AND id = ? AND attempt_no = 0 AND part = 0`
	if sqlite3_prepare_v2(index.db, sql, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt, 1, text) || !task_chain_search_bind_text(stmt, 2, d.id) do return false
	return sqlite3_step(stmt) == TASK_CHAIN_SEARCH_SQLITE_DONE
}
