package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"

TASK_CHAIN_SEARCH_REFRESH_SECONDS :: 30
// A cloud bridge is woken for a launch, a recall or an MCP call, and the
// launch waits at most B (20 s) for the index (P-cloud4 RC1/RC2). Until its
// first full refresh succeeds, it retries every 2 s for the first 30 s, then
// falls back to the regular period, instead of waiting a whole period after a
// failed first fetch. A hub that comes back is picked up within 2 s.
TASK_CHAIN_SEARCH_FIRST_RETRY_SECONDS :: 2
TASK_CHAIN_SEARCH_FIRST_RETRIES :: TASK_CHAIN_SEARCH_REFRESH_SECONDS / TASK_CHAIN_SEARCH_FIRST_RETRY_SECONDS

Task_Chain_Document_Source_Fetch :: #type proc(after_revision: i64) -> (body: string, ok: bool)
Task_Chain_Document_Source :: struct {
	fetch: Task_Chain_Document_Source_Fetch,
}

@(private = "file")
bridge_task_chain_search_refresh_mutex: sync.Mutex
@(private = "file")
bridge_task_chain_search_refresh_running: bool
@(private = "file")
bridge_task_chain_search_refresh_started: bool

bridge_task_chain_search_document_destroy :: proc(document: ^Task_Chain_Search_Document) {
	if document == nil do return
	delete(document.chain_id)
	delete(document.project_id)
	delete(document.status)
	delete(document.updated_at)
	delete(document.title)
	delete(document.description)
	document^ = Task_Chain_Search_Document{}
}

bridge_task_chain_search_documents_destroy :: proc(documents: []Task_Chain_Search_Document) {
	for &document in documents do bridge_task_chain_search_document_destroy(&document)
	delete(documents)
}

bridge_task_chain_search_strings_destroy :: proc(values: []string) {
	for value in values do delete(value)
	delete(values)
}

bridge_task_chain_search_changes_destroy :: proc(changes: []Task_Chain_Search_Change) {
	for &change in changes {
		if change.operation == "upsert" do bridge_task_chain_search_document_destroy(&change.document)
		delete(change.operation)
		delete(change.chain_id)
	}
	delete(changes)
}

bridge_task_chain_search_parse_failure :: proc(
	documents: ^[dynamic]Task_Chain_Search_Document,
	deleted_chain_ids: ^[dynamic]string,
) -> ([]Task_Chain_Search_Document, []string, i64, bool, bool) {
	if documents != nil do bridge_task_chain_search_documents_destroy(documents^[:])
	if deleted_chain_ids != nil do bridge_task_chain_search_strings_destroy(deleted_chain_ids^[:])
	return nil, nil, 0, false, false
}

bridge_task_chain_search_change_parse_failure :: proc(changes: ^[dynamic]Task_Chain_Search_Change) -> ([]Task_Chain_Search_Change, i64, bool, bool) {
	if changes != nil do bridge_task_chain_search_changes_destroy(changes^[:])
	return nil, 0, false, false
}

bridge_hub_task_chain_document_fetch :: proc(after_revision: i64) -> (body: string, ok: bool) {
	credential_snapshot_69 := bridge_credential_snapshot()
	defer delete(credential_snapshot_69)
	if strings.trim_space(bridge_config.daemon_url) == "" || strings.trim_space(credential_snapshot_69) == "" do return "", false
	credential_snapshot_75 := bridge_credential_snapshot()
	defer delete(credential_snapshot_75)
	headers := [?]httpc.Header{httpc.bearer(credential_snapshot_75)}
	revision_buf: [32]byte
	revision := strconv.write_int(revision_buf[:], after_revision, 10)
	resp, err := bridge_http_request_retry({
		method = .GET, url = bridge_hub_url(), path = {"api", "v1", "bridge", "task-chain-search", "documents"},
		query = {{"after_revision", revision}, {"limit", "500"}}, headers = headers[:],
	})
	defer httpc.response_destroy(&resp)
	if err != .None || resp.status != 200 do return "", false
	// The caller owns (and frees) the returned body.
	return strings.clone(httpc.text(resp)), true
}

// The sole storage seam. A future Bridge-primary store can replace this source
// without introducing a repository/replication abstraction into today's design.
bridge_task_chain_document_source :: proc() -> Task_Chain_Document_Source {
	return Task_Chain_Document_Source{fetch = bridge_hub_task_chain_document_fetch}
}


bridge_task_chain_search_parse_changes :: proc(body: string, kr: ^vault.Vault_Keyring) -> (changes: []Task_Chain_Search_Change, next_revision: i64, has_more: bool, ok: bool) {
	out := make([dynamic]Task_Chain_Search_Change)
	data_obj, data_ok := bridge_provider_json_extract_object(body, "data")
	if !data_ok do return bridge_task_chain_search_change_parse_failure(&out)
	defer delete(data_obj)
	documents_json, docs_ok := bridge_provider_json_extract_array(data_obj, "documents")
	if !docs_ok do return bridge_task_chain_search_change_parse_failure(&out)
	defer delete(documents_json)
	objects := bridge_provider_json_top_level_objects(documents_json)
	defer { for object in objects do delete(object); delete(objects) }
	next_int, next_ok := bridge_provider_json_extract_int(data_obj, "next_revision")
	if !next_ok do return bridge_task_chain_search_change_parse_failure(&out)
	has_more = strings.contains(data_obj, `"has_more":true`)
	for object in objects {
		operation := bridge_provider_json_extract_string(object, "operation", "")
		chain_id := bridge_provider_json_extract_string(object, "chain_id", "")
		revision, revision_ok := bridge_provider_json_extract_int(object, "revision")
		if chain_id == "" || !revision_ok || (operation != "upsert" && operation != "delete") {
			delete(operation); delete(chain_id)
			return bridge_task_chain_search_change_parse_failure(&out)
		}
		change := Task_Chain_Search_Change{operation = operation, chain_id = chain_id, revision = i64(revision)}
		if operation == "upsert" {
			title_ciphertext := bridge_provider_json_extract_string(object, "title", "")
			description_ciphertext := bridge_provider_json_extract_string(object, "description", "")
			title, title_ok := bridge_vault_decrypt_field(title_ciphertext, kr)
			description, description_ok := bridge_vault_decrypt_field(description_ciphertext, kr)
			// The ciphertexts live until the end of the iteration:
			// bridge_chain_digest_receipt_id reads description_ciphertext below.
			defer { delete(title_ciphertext); delete(description_ciphertext) }
			if !title_ok || !description_ok {
				delete(title); delete(description); delete(operation); delete(chain_id)
				return bridge_task_chain_search_change_parse_failure(&out)
			}
			change.document = Task_Chain_Search_Document{
				chain_id = strings.clone(chain_id), project_id = bridge_provider_json_extract_string(object, "project_id", ""),
				status = bridge_provider_json_extract_string(object, "status", ""), source_revision = i64(revision),
				updated_at = bridge_provider_json_extract_string(object, "updated_at", ""), title = title, description = description,
				digest_completion_id = bridge_chain_digest_receipt_id(object, description_ciphertext, description),
			}
		}
		append(&out, change)
	}
	return out[:], i64(next_int), has_more, true
}

bridge_task_chain_search_parse_feed :: proc(body: string, kr: ^vault.Vault_Keyring) -> (
	documents: []Task_Chain_Search_Document,
	deleted_chain_ids: []string,
	next_revision: i64,
	has_more: bool,
	ok: bool,
) {
	documents_out := make([dynamic]Task_Chain_Search_Document)
	deleted_out := make([dynamic]string)

	data_obj, data_ok := bridge_provider_json_extract_object(body, "data")
	if !data_ok do return bridge_task_chain_search_parse_failure(&documents_out, &deleted_out)
	defer delete(data_obj)
	documents_json, docs_ok := bridge_provider_json_extract_array(data_obj, "documents")
	if !docs_ok do return bridge_task_chain_search_parse_failure(&documents_out, &deleted_out)
	defer delete(documents_json)
	objects := bridge_provider_json_top_level_objects(documents_json)
	defer {
		for object in objects do delete(object)
		delete(objects)
	}

	next_int, next_ok := bridge_provider_json_extract_int(data_obj, "next_revision")
	if !next_ok do return bridge_task_chain_search_parse_failure(&documents_out, &deleted_out)
	has_more = strings.contains(data_obj, `"has_more":true`)
	for object in objects {
		operation := bridge_provider_json_extract_string(object, "operation", "")
		defer delete(operation)
		chain_id := bridge_provider_json_extract_string(object, "chain_id", "")
		defer delete(chain_id)
		revision, revision_ok := bridge_provider_json_extract_int(object, "revision")
		if chain_id == "" || !revision_ok do return bridge_task_chain_search_parse_failure(&documents_out, &deleted_out)
		if operation == "delete" {
			append(&deleted_out, strings.clone(chain_id))
			continue
		}
		if operation != "upsert" do return bridge_task_chain_search_parse_failure(&documents_out, &deleted_out)
		title_ciphertext := bridge_provider_json_extract_string(object, "title", "")
		defer delete(title_ciphertext)
		description_ciphertext := bridge_provider_json_extract_string(object, "description", "")
		defer delete(description_ciphertext)
		title, title_ok := bridge_vault_decrypt_field(title_ciphertext, kr)
		if !title_ok do return bridge_task_chain_search_parse_failure(&documents_out, &deleted_out)
		description, description_ok := bridge_vault_decrypt_field(description_ciphertext, kr)
		if !description_ok {
			delete(title)
			return bridge_task_chain_search_parse_failure(&documents_out, &deleted_out)
		}
		append(&documents_out, Task_Chain_Search_Document{
			chain_id = strings.clone(chain_id),
			project_id = bridge_provider_json_extract_string(object, "project_id", ""),
			status = bridge_provider_json_extract_string(object, "status", ""),
			source_revision = i64(revision),
			updated_at = bridge_provider_json_extract_string(object, "updated_at", ""),
			title = title,
			description = description,
			digest_completion_id = bridge_chain_digest_receipt_id(object, description_ciphertext, description),
		})
	}
	return documents_out[:], deleted_out[:], i64(next_int), has_more, true
}

// Read keys only for an admitted refresh. Explicit lock closes admission
// before the purge, even if another development key source could answer.
bridge_task_chain_search_read_admitted_keyring :: proc() -> (vault.Vault_Keyring, i64, bool) {
	sync.mutex_lock(&bridge_embedding_vault_gate.mu)
	defer sync.mutex_unlock(&bridge_embedding_vault_gate.mu)
	generation, admitted := bridge_task_chain_search_admission()
	if !admitted do return {}, generation, false
	kr, ok := bridge_read_vault_keyring()
	return kr, generation, ok
}

bridge_task_chain_search_refresh_once :: proc() {
	if sync.atomic_load(&bridge_hub_traffic_stopped) do return
	sync.mutex_lock(&bridge_task_chain_search_refresh_mutex)
	if bridge_task_chain_search_refresh_running {
		sync.mutex_unlock(&bridge_task_chain_search_refresh_mutex)
		return
	}
	bridge_task_chain_search_refresh_running = true
	sync.mutex_unlock(&bridge_task_chain_search_refresh_mutex)
	defer {
		sync.mutex_lock(&bridge_task_chain_search_refresh_mutex)
		bridge_task_chain_search_refresh_running = false
		sync.mutex_unlock(&bridge_task_chain_search_refresh_mutex)
	}

	bridge_topic_automation_tick()
	bridge_embedding_query_reap(time.now(), &bridge_embedding_query_worker, &bridge_embedding_vault_gate)
	kr, vault_generation, key_ok := bridge_task_chain_search_read_admitted_keyring()
	defer vault.keyring_wipe(&kr)
	if !key_ok do return
	defer bridge_recall_feed_refresh(&kr, vault_generation)

	ready, _, indexed_revision := bridge_task_chain_search_status()
	after_revision := indexed_revision if ready else 0
	source := bridge_task_chain_document_source()
	for {
		body, fetched := source.fetch(after_revision)
		if !fetched {
			if ready do bridge_task_chain_search_mark_stale()
			return
		}
		documents: []Task_Chain_Search_Document
		deleted: []string
		changes: []Task_Chain_Search_Change
		next_revision: i64
		has_more, parsed := false, false
		if after_revision == 0 {
			documents, deleted, next_revision, has_more, parsed = bridge_task_chain_search_parse_feed(body, &kr)
		} else {
			changes, next_revision, has_more, parsed = bridge_task_chain_search_parse_changes(body, &kr)
		}
		delete(body)
		if !parsed {
			if ready do bridge_task_chain_search_mark_stale()
			return
		}
		applied := bridge_chain_search_publish_page(documents, changes, after_revision, next_revision, vault_generation)
		ready = true if applied else ready
		bridge_task_chain_search_documents_destroy(documents)
		bridge_task_chain_search_strings_destroy(deleted)
		bridge_task_chain_search_changes_destroy(changes)
		if !applied do return
		after_revision = next_revision
		if !has_more do return
	}
}

bridge_task_chain_search_refresh_async :: proc() {
	thread.run(bridge_task_chain_search_refresh_once)
}

// The wait before the next refresh pass. retries counts the passes so far
// that ended without a ready recall index; it resets once the index is ready.
// Local bridges keep the regular period.
bridge_task_chain_search_refresh_delay :: proc(remote, ready: bool, retries: int) -> time.Duration {
	if remote && !ready && retries < TASK_CHAIN_SEARCH_FIRST_RETRIES do return TASK_CHAIN_SEARCH_FIRST_RETRY_SECONDS * time.Second
	return TASK_CHAIN_SEARCH_REFRESH_SECONDS * time.Second
}

// One worker step: a refresh pass, then the wait before the next one. The
// pass and the readiness check are parameters so tests drive the real
// readiness predicate through a failing-then-succeeding feed.
bridge_task_chain_search_refresh_step :: proc(retries: int, remote: bool, once: proc(), ready: proc() -> bool) -> (delay: time.Duration, next_retries: int) {
	once()
	is_ready := ready()
	return bridge_task_chain_search_refresh_delay(remote, is_ready, retries), 0 if is_ready else retries + 1
}

bridge_task_chain_search_refresh_worker :: proc() {
	retries := 0
	for {
		if sync.atomic_load(&bridge_hub_traffic_stopped) do return
		delay: time.Duration
		delay, retries = bridge_task_chain_search_refresh_step(retries, bridge_remote_mode_active(), bridge_task_chain_search_refresh_once, bridge_recall_feed_ready)
		time.sleep(delay)
	}
}

bridge_task_chain_search_start :: proc() {
	sync.mutex_lock(&bridge_task_chain_search_refresh_mutex)
	if bridge_task_chain_search_refresh_started {
		sync.mutex_unlock(&bridge_task_chain_search_refresh_mutex)
		return
	}
	bridge_task_chain_search_refresh_started = true
	sync.mutex_unlock(&bridge_task_chain_search_refresh_mutex)
	thread.run(bridge_task_chain_search_refresh_worker)
	thread.run(bridge_recall_embedding_worker)
}
