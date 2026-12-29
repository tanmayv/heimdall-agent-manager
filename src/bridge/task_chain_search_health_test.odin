package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import vault "odin_test:lib/vault"

// REQ-SR-1..3 / REQ-SR-6 (bridge): one bad document no longer blocks the chain
// index, every failing stage is named, and the refresh backs off after a failure
// and retries at once after an unlock, a generation change or a Hub reconnect.
//
// Tests that sync into the process-global index hold
// task_chain_search_global_test_mutex; they record health in a local
// Task_Chain_Search_Health so the live heartbeat of other tests never sees it.

@(private = "file")
HEALTH_TEST_KEY :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
// A key the keyring does not hold: what it seals cannot be opened.
@(private = "file")
HEALTH_TEST_FOREIGN_KEY :: "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"

// The fake document source (one test at a time: callers hold the global mutex).
@(private = "file")
health_fake_body: string
@(private = "file")
health_fake_status: int
@(private = "file")
health_fake_ok: bool
@(private = "file")
health_fake_after: i64

@(private = "file")
health_fake_fetch :: proc(after_revision: i64) -> (body: string, status: int, ok: bool) {
	health_fake_after = after_revision
	if !health_fake_ok do return "", health_fake_status, false
	return strings.clone(health_fake_body), health_fake_status, true
}

@(private = "file")
health_fake_source :: proc(body: string, status := 200, ok := true) -> Task_Chain_Document_Source {
	health_fake_body, health_fake_status, health_fake_ok = body, status, ok
	return Task_Chain_Document_Source{fetch = health_fake_fetch}
}

// One feed document; title/description are already sealed (or plain).
@(private = "file")
health_doc :: proc(revision: int, chain_id, title, description: string, operation := "upsert") -> string {
	return strings.concatenate({
		`{"revision":`, fmt.tprint(revision),
		`,"operation":"`, operation, `","chain_id":"`, chain_id,
		`","project_id":"proj_h","status":"active","updated_at":"2026-12-19T00:00:00Z","title":"`, title,
		`","description":"`, description, `"}`,
	}, context.temp_allocator)
}

@(private = "file")
health_page :: proc(next_revision: string, docs: ..string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"data":{"next_revision":`)
	strings.write_string(&b, next_revision)
	strings.write_string(&b, `,"has_more":false,"documents":[`)
	for doc, i in docs {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, doc)
	}
	strings.write_string(&b, `]}}`)
	return strings.to_string(b)
}

@(private = "file")
health_seal :: proc(plaintext: string, key := HEALTH_TEST_KEY) -> string {
	return test_vault_seal(plaintext, key, 1, context.temp_allocator)
}

@(test)
task_chain_search_feed_skips_bad_documents_instead_of_rejecting_the_page :: proc(t: ^testing.T) {
	kr := test_keyring_two_epochs(HEALTH_TEST_KEY, TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	body := health_page("9",
		health_doc(3, "chain_good", health_seal("Readable title"), health_seal("Readable description")),
		health_doc(4, "chain_sealed_elsewhere", health_seal("Hidden title", HEALTH_TEST_FOREIGN_KEY), health_seal("Hidden")),
		`{"operation":"upsert","chain_id":"chain_no_revision","title":"","description":""}`,
		health_doc(8, "chain_gone", "", "", "delete"),
	)
	skips: [dynamic]Task_Chain_Search_Skip
	defer task_chain_search_skips_destroy(&skips)
	documents, deleted, revision, _, parsed := bridge_task_chain_search_parse_feed(body, &kr, &skips)
	defer bridge_task_chain_search_documents_destroy(documents)
	defer bridge_task_chain_search_strings_destroy(deleted)
	testing.expect(t, parsed, "one bad document must not reject the whole initial page")
	testing.expect_value(t, revision, i64(9))
	testing.expect_value(t, len(documents), 1)
	if len(documents) == 1 do testing.expect_value(t, documents[0].chain_id, "chain_good")
	testing.expect_value(t, len(deleted), 1)
	testing.expect_value(t, len(skips), 2)
	if len(skips) == 2 {
		testing.expect_value(t, skips[0].stage, Task_Chain_Search_Stage.Decrypt)
		testing.expect_value(t, skips[0].chain_id, "chain_sealed_elsewhere")
		testing.expect_value(t, skips[1].stage, Task_Chain_Search_Stage.Parse)
		testing.expect_value(t, skips[1].chain_id, "chain_no_revision")
	}

	// A malformed page (no next_revision) still fails as a whole.
	_, _, _, _, page_ok := bridge_task_chain_search_parse_feed(`{"data":{"documents":[]}}`, &kr)
	testing.expect(t, !page_ok, "a page without next_revision is a parse failure")
}

@(test)
task_chain_search_changes_skip_bad_documents_instead_of_rejecting_the_page :: proc(t: ^testing.T) {
	kr := test_keyring_two_epochs(HEALTH_TEST_KEY, TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	body := health_page("10",
		health_doc(8, "chain_sealed_elsewhere", health_seal("x", HEALTH_TEST_FOREIGN_KEY), health_seal("y")),
		health_doc(9, "chain_good", health_seal("Readable"), health_seal("Description")),
		health_doc(10, "chain_bad_op", "", "", "rename"),
	)
	skips: [dynamic]Task_Chain_Search_Skip
	defer task_chain_search_skips_destroy(&skips)
	changes, next, _, parsed := bridge_task_chain_search_parse_changes(body, &kr, &skips)
	defer bridge_task_chain_search_changes_destroy(changes)
	testing.expect(t, parsed, "one bad change must not reject the page")
	testing.expect_value(t, next, i64(10))
	testing.expect_value(t, len(changes), 1)
	if len(changes) == 1 do testing.expect_value(t, changes[0].chain_id, "chain_good")
	testing.expect_value(t, len(skips), 2)
	if len(skips) == 2 {
		testing.expect_value(t, skips[0].stage, Task_Chain_Search_Stage.Decrypt)
		testing.expect_value(t, skips[1].stage, Task_Chain_Search_Stage.Parse)
	}
}

// Acceptance 1: one undecryptable document leaves the chain index ready, with
// skipped = 1 and a degraded flag; an update that can be read later heals it.
@(test)
task_chain_search_sync_one_undecryptable_document_leaves_index_ready_and_degraded :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	bridge_task_chain_search_set_vault_locked(false)
	defer bridge_task_chain_search_set_vault_locked(false)
	generation, _ := bridge_task_chain_search_admission()
	kr := test_keyring_two_epochs(HEALTH_TEST_KEY, TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	health: Task_Chain_Search_Health
	defer task_chain_search_health_destroy(&health)

	initial := health_page("9",
		health_doc(3, "chain_readable", health_seal("Degraded but searchable"), health_seal("still indexed")),
		health_doc(4, "chain_broken", health_seal("Never opens", HEALTH_TEST_FOREIGN_KEY), health_seal("x")),
	)
	outcome := bridge_task_chain_search_sync(health_fake_source(initial), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	testing.expect_value(t, health_fake_after, i64(0))
	ready, stale, revision := bridge_task_chain_search_status()
	testing.expect(t, ready, "a partial index is ready")
	testing.expect(t, !stale, "a partial index is not stale")
	testing.expect_value(t, revision, i64(9))
	last_error, skipped := task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 1)
	testing.expect_value(t, last_error, "decrypt")
	hits, searched, _, _ := bridge_task_chain_search_query("degraded", "", "", 10)
	defer task_chain_search_hits_destroy(hits)
	testing.expect(t, searched, "the partial index answers queries")
	testing.expect_value(t, len(hits), 1)

	// The next tick is incremental and a clean page keeps the skip (and its cause).
	outcome = bridge_task_chain_search_sync(health_fake_source(health_page("9")), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	testing.expect_value(t, health_fake_after, i64(9))
	last_error, skipped = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 1)
	testing.expect_value(t, last_error, "decrypt")

	// A later fetch failure is reported while it lasts, but once a refresh
	// succeeds again the degraded index names its own cause, not the old failure.
	outcome = bridge_task_chain_search_sync(health_fake_source("", 0, false), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Failed)
	last_error, skipped = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "fetch_transport")
	testing.expect_value(t, skipped, 1)
	outcome = bridge_task_chain_search_sync(health_fake_source(health_page("9")), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	last_error, skipped = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "decrypt")
	testing.expect_value(t, skipped, 1)
	// The same after a refused (generation) page.
	stale_generation := generation - 1
	outcome = bridge_task_chain_search_sync(health_fake_source(health_page("9")), &kr, stale_generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Generation)
	last_error, _ = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "generation")
	outcome = bridge_task_chain_search_sync(health_fake_source(health_page("9")), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	last_error, _ = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "decrypt")

	// A readable update of the skipped chain heals the index.
	healed := health_page("10", health_doc(10, "chain_broken", health_seal("Readable now"), health_seal("y")))
	outcome = bridge_task_chain_search_sync(health_fake_source(healed), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	last_error, skipped = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 0)
	testing.expect_value(t, last_error, "")
}

// N1 (2026-12-28): a chain whose decrypted text still holds a vault envelope
// (a quoted ciphertext) passes parse, but the index refuses to store it. That
// one document used to roll back the whole full rebuild, so the chain index was
// never ready and every 30 s refresh re-fetched the full page and logged only
// "stage=apply". Now it is skipped at apply, named and counted, and the rest is
// indexed. The next pass is incremental, and a readable update heals it.
@(test)
task_chain_search_sync_one_document_the_index_refuses_no_longer_blocks_the_rebuild :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	bridge_task_chain_search_set_vault_locked(false)
	defer bridge_task_chain_search_set_vault_locked(false)
	generation, _ := bridge_task_chain_search_admission()
	kr := test_keyring_two_epochs(HEALTH_TEST_KEY, TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	health: Task_Chain_Search_Health
	defer task_chain_search_health_destroy(&health)

	initial := health_page("9",
		health_doc(3, "chain_readable", health_seal("Osmium readable chain"), health_seal("indexed")),
		health_doc(4, "chain_quotes_ciphertext", health_seal("Pasted output"), health_seal(`the body was vault:v2:abc:e1:Zm9v`)),
	)
	outcome := bridge_task_chain_search_sync(health_fake_source(initial), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	testing.expect_value(t, health_fake_after, i64(0))
	ready, stale, revision := bridge_task_chain_search_status()
	testing.expect(t, ready, "the refused document must not keep the index unready")
	testing.expect(t, !stale)
	testing.expect_value(t, revision, i64(9))
	last_error, skipped := task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 1)
	testing.expect_value(t, last_error, "apply")
	hits, searched, _, _ := bridge_task_chain_search_query("osmium", "", "", 10)
	defer task_chain_search_hits_destroy(hits)
	testing.expect(t, searched)
	testing.expect_value(t, len(hits), 1)
	pasted, _, _, _ := bridge_task_chain_search_query("pasted", "", "", 10)
	defer task_chain_search_hits_destroy(pasted)
	testing.expect_value(t, len(pasted), 0)

	// The next refresh is incremental: no full page, and nothing new to fail.
	outcome = bridge_task_chain_search_sync(health_fake_source(health_page("9")), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	testing.expect_value(t, health_fake_after, i64(9))
	last_error, skipped = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 1)
	testing.expect_value(t, last_error, "apply")

	// An incremental update that is still refused is skipped the same way and
	// does not hold back the readable change next to it.
	refused_again := health_page("11",
		health_doc(10, "chain_quotes_ciphertext", health_seal("Still pasted"), health_seal("vault:v2:still")),
		health_doc(11, "chain_new", health_seal("Iridium new chain"), health_seal("readable")),
	)
	outcome = bridge_task_chain_search_sync(health_fake_source(refused_again), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	_, _, revision = bridge_task_chain_search_status()
	testing.expect_value(t, revision, i64(11))
	fresh, _, _, _ := bridge_task_chain_search_query("iridium", "", "", 10)
	defer task_chain_search_hits_destroy(fresh)
	testing.expect_value(t, len(fresh), 1)
	last_error, skipped = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 1)
	testing.expect_value(t, last_error, "apply")

	// A readable update of the refused chain heals the index.
	healed := health_page("12", health_doc(12, "chain_quotes_ciphertext", health_seal("Pasted output"), health_seal("redacted")))
	outcome = bridge_task_chain_search_sync(health_fake_source(healed), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	last_error, skipped = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 0)
	testing.expect_value(t, last_error, "")
}

// Callers that pass no skip list keep the strict behaviour: one refused
// document fails the rebuild and nothing is swapped in.
@(test)
task_chain_search_rebuild_without_a_skip_list_still_rejects_a_refused_document :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	bridge_task_chain_search_set_vault_locked(false)
	defer bridge_task_chain_search_set_vault_locked(false)
	generation, _ := bridge_task_chain_search_admission()
	docs := [?]Task_Chain_Search_Document{
		{chain_id = "chain_strict_ok", title = "Strict ok", description = "plain", source_revision = 1},
		{chain_id = "chain_strict_bad", title = "Strict bad", description = "vault:v2:unopened", source_revision = 1},
	}
	testing.expect(t, !bridge_task_chain_search_rebuild(docs[:], 1, generation))
	ready, _, _ := bridge_task_chain_search_status()
	testing.expect(t, !ready)

	skips: [dynamic]Task_Chain_Search_Skip
	defer task_chain_search_skips_destroy(&skips)
	testing.expect(t, bridge_task_chain_search_rebuild(docs[:], 1, generation, &skips))
	testing.expect_value(t, len(skips), 1)
	if len(skips) == 1 {
		testing.expect_value(t, skips[0].stage, Task_Chain_Search_Stage.Apply)
		testing.expect_value(t, skips[0].chain_id, "chain_strict_bad")
	}
	ready, _, _ = bridge_task_chain_search_status()
	testing.expect(t, ready)
}

// REQ-SR-6: a non-2xx fetch is named (with its status), and retried with backoff.
@(test)
task_chain_search_sync_fetch_failure_is_recorded_and_backs_off :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	bridge_task_chain_search_set_vault_locked(false)
	defer bridge_task_chain_search_set_vault_locked(false)
	generation, _ := bridge_task_chain_search_admission()
	kr := test_keyring_two_epochs(HEALTH_TEST_KEY, TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	health: Task_Chain_Search_Health
	defer task_chain_search_health_destroy(&health)

	failures := 0
	want := [?]time.Duration{5 * time.Second, 10 * time.Second, 20 * time.Second, 30 * time.Second, 30 * time.Second}
	for delay in want {
		outcome := bridge_task_chain_search_sync(health_fake_source("", 503, false), &kr, generation, &health)
		testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Failed)
		testing.expect_value(t, task_chain_search_next_delay(outcome, &failures), delay)
	}
	last_error, _ := task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "fetch_status_503")
	ready, _, _ := bridge_task_chain_search_status()
	testing.expect(t, !ready, "nothing was indexed")

	// No response at all, and no credential yet, have their own values.
	_ = bridge_task_chain_search_sync(health_fake_source("", 0, false), &kr, generation, &health)
	last_error, _ = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "fetch_transport")
	_ = bridge_task_chain_search_sync(health_fake_source("", -1, false), &kr, generation, &health)
	last_error, _ = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "fetch_config")

	// A malformed page is a parse failure.
	outcome := bridge_task_chain_search_sync(health_fake_source(`{"data":{}}`), &kr, generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Failed)
	last_error, _ = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "parse")

	// The first success restores the steady 30 s cadence and clears the error.
	ok := bridge_task_chain_search_sync(health_fake_source(health_page("1")), &kr, generation, &health)
	testing.expect_value(t, ok, Task_Chain_Search_Refresh_Outcome.Ok)
	testing.expect_value(t, task_chain_search_next_delay(ok, &failures), 30 * time.Second)
	testing.expect_value(t, failures, 0)
	last_error, _ = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "")
}

// REQ-SR-6: a page captured under an older vault generation is refused by the
// index, named "generation", and retried at once (later ones in a row back off).
@(test)
task_chain_search_sync_generation_mismatch_retries_at_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	bridge_task_chain_search_set_vault_locked(false)
	defer bridge_task_chain_search_set_vault_locked(false)
	stale_generation, _ := bridge_task_chain_search_admission()
	// A keyring change between reading the keys and applying the page.
	bridge_task_chain_search_set_vault_locked(false)
	kr := test_keyring_two_epochs(HEALTH_TEST_KEY, TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	health: Task_Chain_Search_Health
	defer task_chain_search_health_destroy(&health)

	page := health_page("3", health_doc(3, "chain_generation", health_seal("Title"), health_seal("Body")))
	outcome := bridge_task_chain_search_sync(health_fake_source(page), &kr, stale_generation, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Generation)
	last_error, _ := task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "generation")
	ready, _, _ := bridge_task_chain_search_status()
	testing.expect(t, !ready, "the stale page was not swapped in")

	failures := 0
	testing.expect_value(t, task_chain_search_next_delay(.Generation, &failures), time.Duration(0))
	testing.expect_value(t, task_chain_search_next_delay(.Generation, &failures), 5 * time.Second)

	// The retry under the current generation succeeds.
	current, _ := bridge_task_chain_search_admission()
	outcome = bridge_task_chain_search_sync(health_fake_source(page), &kr, current, &health)
	testing.expect_value(t, outcome, Task_Chain_Search_Refresh_Outcome.Ok)
	ready, _, _ = bridge_task_chain_search_status()
	testing.expect(t, ready, "the retry builds the index")
}

// Acceptance 2: one line per failing stage per interval; the decrypt line names
// the chain, and nothing logged can carry ciphertext or plaintext.
@(test)
task_chain_search_stage_logging_is_rate_limited_per_stage :: proc(t: ^testing.T) {
	health: Task_Chain_Search_Health
	defer task_chain_search_health_destroy(&health)
	t0 := time.unix(1_766_000_000, 0)
	testing.expect(t, task_chain_search_health_fail(&health, .Decrypt, skip = true, chain_id = "chain_a", now = t0), "first decrypt failure is logged")
	testing.expect(t, !task_chain_search_health_fail(&health, .Decrypt, skip = true, chain_id = "chain_b", now = time.time_add(t0, time.Minute)), "second within the interval is held back")
	testing.expect(t, task_chain_search_health_fail(&health, .Fetch, hub_status = 502, now = time.time_add(t0, time.Minute)), "another stage has its own limit")
	testing.expect(t, task_chain_search_health_fail(&health, .Decrypt, skip = true, chain_id = "chain_c", now = time.time_add(t0, 6 * time.Minute)), "logged again after the interval")

	detail := task_chain_search_log_detail(true, "chain_c", 1)
	testing.expect_value(t, detail, "chain_id=chain_c suppressed=1")
	// A page-level failure names no chain.
	testing.expect_value(t, task_chain_search_log_detail(false, "", 0), "")
	testing.expect_value(t, task_chain_search_log_detail(true, "", 0), "chain_id=none")

	// An id field that is not an id is never echoed.
	sealed := health_seal("plaintext secret")
	testing.expect_value(t, task_chain_search_log_id(sealed), "invalid")
	testing.expect_value(t, task_chain_search_log_id("Plain text title"), "invalid")
	testing.expect_value(t, task_chain_search_log_id(""), "none")
	testing.expect_value(t, task_chain_search_log_id("chain_18f2aa14d52a5f24"), "chain_18f2aa14d52a5f24")
	testing.expect(t, !strings.contains(task_chain_search_log_detail(true, sealed, 0), "vault:"), "no ciphertext in the line")

	// Values are the contract vocabulary.
	testing.expect_value(t, task_chain_search_error_value(.Fetch, 503), "fetch_status_503")
	testing.expect_value(t, task_chain_search_error_value(.Apply), "apply")
}

@(test)
task_chain_search_skipped_set_is_bounded_and_counts_anonymous_skips :: proc(t: ^testing.T) {
	health: Task_Chain_Search_Health
	defer task_chain_search_health_destroy(&health)
	skips := [?]Task_Chain_Search_Skip{{stage = .Decrypt, chain_id = "chain_x"}, {stage = .Parse, chain_id = ""}, {stage = .Decrypt, chain_id = "chain_x"}}
	task_chain_search_health_record_page(&health, true, nil, skips[:])
	_, skipped := task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 2) // chain_x once, plus one without an id
	applied := [?]string{"chain_x"}
	task_chain_search_health_record_page(&health, false, applied[:], nil)
	_, skipped = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 1)
	// Only the parse skip without an id remains: a clean finish names parse, even
	// over an earlier failure of another stage.
	task_chain_search_health_fail(&health, .Apply)
	task_chain_search_health_finish_clean(&health)
	last_error: string
	last_error, _ = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, last_error, "parse")
	// A full rebuild starts over, and a clean finish then clears the error.
	task_chain_search_health_record_page(&health, true, nil, nil)
	task_chain_search_health_finish_clean(&health)
	last_error, skipped = task_chain_search_health_snapshot(&health)
	testing.expect_value(t, skipped, 0)
	testing.expect_value(t, last_error, "")
}

@(private = "file")
health_wake_signal_later :: proc(w: ^Task_Chain_Search_Wake) {
	time.sleep(20 * time.Millisecond)
	task_chain_search_wake_signal(w)
}

// Acceptance 4: a wake (unlock, generation change, Hub reconnect) cuts a backoff
// short and resets it; with none, the wait runs its course.
@(test)
task_chain_search_worker_wait_is_cut_short_by_a_wake_and_resets_backoff :: proc(t: ^testing.T) {
	w: Task_Chain_Search_Wake
	failures := 3
	started := time.tick_now()
	thread.run_with_poly_data(&w, health_wake_signal_later)
	testing.expect(t, task_chain_search_worker_wait(&w, 20 * time.Second, &failures), "woken")
	testing.expect(t, time.tick_since(started) < 5 * time.Second, "a wake does not wait out the backoff")
	testing.expect_value(t, failures, 0)

	// No wake: the full (short) delay passes and the backoff is kept.
	failures = 2
	started = time.tick_now()
	testing.expect(t, !task_chain_search_worker_wait(&w, 30 * time.Millisecond, &failures), "not woken")
	testing.expect(t, time.tick_since(started) >= 25 * time.Millisecond, "waited the delay")
	testing.expect_value(t, failures, 2)

	// A wake that arrived during the refresh is not lost.
	task_chain_search_wake_signal(&w)
	started = time.tick_now()
	testing.expect(t, task_chain_search_worker_wait(&w, 20 * time.Second, &failures), "pending wake consumed")
	testing.expect(t, time.tick_since(started) < 5 * time.Second, "returned at once")
}

@(test)
task_chain_search_unlock_generation_change_and_hub_reconnect_wake_the_worker :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	defer bridge_task_chain_search_set_vault_locked(false)
	drain :: proc() { _ = task_chain_search_wake_wait(&bridge_task_chain_search_wake, 0) }

	bridge_task_chain_search_set_vault_locked(true)
	drain()
	bridge_task_chain_search_set_vault_locked(false) // unlock
	testing.expect(t, task_chain_search_wake_wait(&bridge_task_chain_search_wake, 0), "an unlock wakes the refresh")

	before, _ := bridge_task_chain_search_admission()
	bridge_task_chain_search_set_vault_locked(false) // keyring change while unlocked
	after, _ := bridge_task_chain_search_admission()
	testing.expect(t, after != before, "a keyring change is a new vault generation")
	testing.expect(t, task_chain_search_wake_wait(&bridge_task_chain_search_wake, 0), "a generation change wakes the refresh")

	bridge_task_chain_search_hub_reconnected()
	testing.expect(t, task_chain_search_wake_wait(&bridge_task_chain_search_wake, 0), "a Hub reconnect wakes the refresh")
}
