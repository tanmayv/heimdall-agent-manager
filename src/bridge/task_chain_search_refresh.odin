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

// status is the Hub's HTTP status when one arrived, 0 when none did (transport)
// and -1 when the fetch was not attempted (no Hub URL or credential yet).
Task_Chain_Document_Source_Fetch :: #type proc(after_revision: i64) -> (body: string, status: int, ok: bool)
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

bridge_hub_task_chain_document_fetch :: proc(after_revision: i64) -> (body: string, status: int, ok: bool) {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	if strings.trim_space(bridge_config.daemon_url) == "" || strings.trim_space(credential) == "" do return "", -1, false
	headers := [?]httpc.Header{httpc.bearer(credential)}
	revision_buf: [32]byte
	revision := strconv.write_int(revision_buf[:], after_revision, 10)
	resp, err := bridge_http_request_retry({
		method = .GET, url = bridge_hub_url(), path = {"api", "v1", "bridge", "task-chain-search", "documents"},
		query = {{"after_revision", revision}, {"limit", "500"}}, headers = headers[:],
	})
	defer httpc.response_destroy(&resp)
	if err != .None do return "", 0, false
	if resp.status != 200 do return "", int(resp.status), false
	// The caller owns (and frees) the returned body.
	return strings.clone(httpc.text(resp)), int(resp.status), true
}

// The sole storage seam. A future Bridge-primary store can replace this source
// without introducing a repository/replication abstraction into today's design.
bridge_task_chain_document_source :: proc() -> Task_Chain_Document_Source {
	return Task_Chain_Document_Source{fetch = bridge_hub_task_chain_document_fetch}
}


// A malformed page fails (ok = false). A malformed or undecryptable document is
// left out and appended to `skips` (REQ-SR-1): one bad record never blocks the rest.
// The cursor still moves past a skipped change, so a skipped upsert of a chain
// already indexed leaves its older title in place (counted as skipped) until the
// chain's next readable update or the next full rebuild.
bridge_task_chain_search_parse_changes :: proc(body: string, kr: ^vault.Vault_Keyring, skips: ^[dynamic]Task_Chain_Search_Skip = nil) -> (changes: []Task_Chain_Search_Change, next_revision: i64, has_more: bool, ok: bool) {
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
			task_chain_search_skip(skips, .Parse, chain_id)
			delete(operation); delete(chain_id)
			continue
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
				task_chain_search_skip(skips, .Decrypt, chain_id)
				delete(title); delete(description); delete(operation); delete(chain_id)
				continue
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

// The initial page (after_revision = 0) carries every chain at once, so here
// above all one bad document must not reject the page: it is left out and
// appended to `skips` (REQ-SR-1), and the rest still builds a ready index.
bridge_task_chain_search_parse_feed :: proc(body: string, kr: ^vault.Vault_Keyring, skips: ^[dynamic]Task_Chain_Search_Skip = nil) -> (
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
		if chain_id == "" || !revision_ok || (operation != "upsert" && operation != "delete") {
			task_chain_search_skip(skips, .Parse, chain_id)
			continue
		}
		if operation == "delete" {
			append(&deleted_out, strings.clone(chain_id))
			continue
		}
		title_ciphertext := bridge_provider_json_extract_string(object, "title", "")
		defer delete(title_ciphertext)
		description_ciphertext := bridge_provider_json_extract_string(object, "description", "")
		defer delete(description_ciphertext)
		title, title_ok := bridge_vault_decrypt_field(title_ciphertext, kr)
		description, description_ok := bridge_vault_decrypt_field(description_ciphertext, kr)
		if !title_ok || !description_ok {
			task_chain_search_skip(skips, .Decrypt, chain_id)
			delete(title); delete(description)
			continue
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

bridge_task_chain_search_refresh_once :: proc() -> Task_Chain_Search_Refresh_Outcome {
	if sync.atomic_load(&bridge_hub_traffic_stopped) do return .Idle
	sync.mutex_lock(&bridge_task_chain_search_refresh_mutex)
	if bridge_task_chain_search_refresh_running {
		sync.mutex_unlock(&bridge_task_chain_search_refresh_mutex)
		return .Busy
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
	if !key_ok do return .Idle
	// Deferred so recall refreshes whatever happens to the chain index.
	defer bridge_recall_feed_refresh(&kr, vault_generation)
	return bridge_task_chain_search_sync(bridge_task_chain_document_source(), &kr, vault_generation)
}

// bridge_task_chain_search_sync pulls the chain feed into the index: from
// revision 0 (full rebuild) when the index is not ready, else from its revision.
// Every failing stage is recorded in `health` and logged (rate-limited); skipped
// documents leave the index ready but degraded (REQ-SR-1/2).
bridge_task_chain_search_sync :: proc(source: Task_Chain_Document_Source, kr: ^vault.Vault_Keyring, vault_generation: i64,
	health_override: ^Task_Chain_Search_Health = nil) -> Task_Chain_Search_Refresh_Outcome {
	health := health_override if health_override != nil else &bridge_task_chain_search_health
	ready, _, indexed_revision := bridge_task_chain_search_status()
	after_revision := indexed_revision if ready else 0
	for {
		body, status, fetched := source.fetch(after_revision)
		if !fetched {
			delete(body)
			if ready do bridge_task_chain_search_mark_stale()
			reason: Blog_Sym = .config if status < 0 else (.transport if status == 0 else .other)
			task_chain_search_health_fail(health, .Fetch, hub_status = status, reason = reason)
			return .Failed
		}
		documents: []Task_Chain_Search_Document
		deleted: []string
		changes: []Task_Chain_Search_Change
		skips: [dynamic]Task_Chain_Search_Skip
		defer task_chain_search_skips_destroy(&skips)
		next_revision: i64
		has_more, parsed := false, false
		full_rebuild := after_revision == 0
		if full_rebuild {
			documents, deleted, next_revision, has_more, parsed = bridge_task_chain_search_parse_feed(body, kr, &skips)
		} else {
			changes, next_revision, has_more, parsed = bridge_task_chain_search_parse_changes(body, kr, &skips)
		}
		delete(body)
		if !parsed {
			if ready do bridge_task_chain_search_mark_stale()
			task_chain_search_health_fail(health, .Parse)
			return .Failed
		}
		defer {
			bridge_task_chain_search_documents_destroy(documents)
			bridge_task_chain_search_strings_destroy(deleted)
			bridge_task_chain_search_changes_destroy(changes)
		}
		// A document the index refuses joins `skips` (stage apply, chain id
		// logged below) instead of failing the page (N1).
		if !bridge_chain_search_publish_page(documents, changes, after_revision, next_revision, vault_generation, skips = &skips) {
			// Rebuild and apply refuse a page captured under an older vault
			// generation; that is not an index fault, so it is retried at once.
			generation, unlocked := bridge_task_chain_search_admission()
			if !unlocked || generation != vault_generation {
				task_chain_search_health_fail(health, .Generation)
				return .Generation
			}
			task_chain_search_health_fail(health, .Apply)
			return .Failed
		}
		ready = true
		applied_ids := make([dynamic]string, 0, len(documents) + len(deleted) + len(changes), context.temp_allocator)
		for document in documents do append(&applied_ids, document.chain_id)
		for chain_id in deleted do append(&applied_ids, chain_id)
		for change in changes do append(&applied_ids, change.chain_id)
		task_chain_search_health_record_page(health, full_rebuild, applied_ids[:], skips[:])
		// One line per stage per interval: the first skipped chain is named, the
		// rest are counted on the next line.
		for left_out in skips do task_chain_search_health_fail(health, left_out.stage, skip = true, chain_id = left_out.chain_id)
		after_revision = next_revision
		if !has_more {
			task_chain_search_health_finish_clean(health)
			return .Ok
		}
	}
}

// The wait before the next refresh pass. base is the regular wait for the
// outcome (task_chain_search_next_delay: the cadence, or a backoff after a
// failure). P-cloud4 RC1/RC1b: a remote (cloud) bridge whose first full
// recall-feed pass has not committed waits at most TASK_CHAIN_SEARCH_FIRST_RETRY_SECONDS,
// up to TASK_CHAIN_SEARCH_FIRST_RETRIES times, so the first agent after a wake
// gets recall within ~2 s of the hub being reachable. retries counts the passes
// so far without a full pass; it resets once the feed is ready. Local bridges
// keep base.
bridge_task_chain_search_refresh_delay :: proc(base: time.Duration, remote, ready: bool, retries: int) -> time.Duration {
	if remote && !ready && retries < TASK_CHAIN_SEARCH_FIRST_RETRIES do return min(base, TASK_CHAIN_SEARCH_FIRST_RETRY_SECONDS * time.Second)
	return base
}

// One worker step: a refresh pass, then the wait before the next one. The
// pass and the readiness check are parameters so tests drive the real
// readiness predicate through a failing-then-succeeding feed.
bridge_task_chain_search_refresh_step :: proc(retries: int, failures: ^int, remote: bool, once: proc() -> Task_Chain_Search_Refresh_Outcome, ready: proc() -> bool) -> (delay: time.Duration, next_retries: int) {
	outcome := once()
	base := task_chain_search_next_delay(outcome, failures)
	is_ready := ready()
	return bridge_task_chain_search_refresh_delay(base, remote, is_ready, retries), 0 if is_ready else retries + 1
}

// The steady cadence after a success; failures back off from 5 s up to it, and
// an unlock, a vault-generation change or a Hub reconnect wakes the worker at
// once (REQ-SR-3). A remote bridge retries faster until its first full pass.
bridge_task_chain_search_refresh_worker :: proc() {
	failures, retries := 0, 0
	for {
		if sync.atomic_load(&bridge_hub_traffic_stopped) do return
		delay: time.Duration
		delay, retries = bridge_task_chain_search_refresh_step(retries, &failures, bridge_remote_mode_active(), bridge_task_chain_search_refresh_once, bridge_recall_feed_ready)
		free_all(context.temp_allocator)
		_ = task_chain_search_worker_wait(&bridge_task_chain_search_wake, delay, &failures)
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
