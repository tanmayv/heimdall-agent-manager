package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import vault "odin_test:lib/vault"

@(test)
recall_hiccups_from_migrated_owner_history_and_explicit_handoffs :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, migration_error := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, migration_error.message) do return
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl, &conn)
	index, index_ok := task_chain_search_index_open()
	if !testing.expect(t, index_ok) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	seal :: proc(t: ^testing.T, text: string, kr: ^vault.Vault_Keyring) -> string {
		armored, ok := vault.seal(transmute([]byte)text, kr, context.temp_allocator)
		_ = testing.expect(t, ok)
		return armored
	}
	explicit := seal(t, "zirconium", &kr)
	review := seal(t, "zirconium needs a guard", &kr)
	finding := seal(t, "quartz finding", &kr)
	blocker := seal(t, "tungsten blocker", &kr)
	answer := seal(t, "ferrite answer", &kr)
	cancel := seal(t, "vanadium approach", &kr)
	scope := seal(t, "niobium approach", &kr)
	foreign_token := seal(t, "platinum foreign", &kr)
	for stmt in ([?]string {
		`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES('chain','owner','Chain','1','1'),('other','other_owner','Other','1','1');`,
		`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,state,brief_json,created_at,updated_at)
			VALUES('task','chain','owner','Legacy title','cancelled','{"budget":{"max_attempts":2}}','1','1');`,
		fmt.tprintf(`INSERT INTO task_attempt_facets(task_id,attempt_no,chain_id,owner_user_id,kind,body_json,writer,written_at)
			VALUES('task',1,'chain','owner','handoff','{{"decisions":["%s"],"dead_ends":["%s"]}}','agent','1');`, explicit, explicit),
		fmt.tprintf(`INSERT INTO task_events(event_id,task_id,chain_id,owner_user_id,ts_ms,kind,payload_json) VALUES
			(1,'task','chain','owner',1000,'lease_granted','{{"attempt_no":1,"kind":"work"}}'),
			(2,'task','chain','owner',2000,'blocked','{{"waiting_on":{{"reason":"%s","unknown":"never relay this"}}}}'),
			(3,'task','chain','owner',3000,'answered','{{"note":"%s"}}'),
			(4,'task','chain','owner',4000,'lease_granted','{{"attempt_no":2,"kind":"work"}}'),
			(5,'task','chain','owner',5000,'review_posted','{{"attempt_no":2,"verdict":"request_changes","summary":"%s","findings":[{{"text":"%s"}},{{"text":"legacy confidential finding"}}]}}'),
			(6,'task','chain','owner',6000,'changes_requested','{{"attempt_no":2}}'),
			(7,'task','chain','owner',7000,'changes_requested','{{"attempt_no":2}}'),
			(8,'task','chain','owner',8000,'changes_requested','{{"attempt_no":2}}'),
			(9,'task','chain','owner',9000,'approved','{{"attempt_no":3}}'),
			(10,'task','chain','owner',10000,'merge_conflict','{{"detail":"legacy confidential detail"}}'),
			(11,'task','chain','owner',11000,'cancelled','{{"reason":"%s"}}'),
			(12,'task','other','other_owner',12000,'cancelled','{{"reason":"%s"}}');`,
			blocker, answer, review, finding, cancel, foreign_token),
		fmt.tprintf(`INSERT INTO work_scope_decisions(decision_id,chain_id,owner_user_id,item_kind,item_id,action,reason,actor_kind,actor_id,created_at)
			VALUES(43,'chain','owner','task','task','exclude','%s','user','owner','2026-01-01T00:00:00Z');`, scope),
	}) {
		if !testing.expect(t, sqlite.exec(&conn, stmt)) do return
	}
	page, err := iface.taskchain_recall_feed_page(&repo, "owner", 0, 100)
	if !testing.expect(t, err.code == .None && len(page.documents) > 2) do return
	raw, marshal_error := json.marshal(struct {data: contracts.Recall_Feed_Page}{page}, allocator = context.temp_allocator)
	if !testing.expect(t, marshal_error == nil) do return
	for forbidden in ([?]string{"legacy confidential", "never relay this", "quartz finding", foreign_token}) {
		testing.expect(t, !strings.contains(string(raw), forbidden))
	}
	decoded, decode_ok := bridge_recall_feed_decode(string(raw))
	if !testing.expect(t, decode_ok) do return
	if !testing.expect(t, !recall_feed_apply_page(&index, decoded, "other_owner", &kr)) do return
	if !testing.expect(t, recall_feed_apply_page(&index, decoded, "owner", &kr)) do return

	filter := Task_Chain_Search_Filter{owner = "owner", kinds = "dead_end,hiccup"}
	ranked, rank_ok := task_chain_search_index_query_filtered(&index, "zirconium", filter, 10)
	defer task_chain_search_hits_destroy(ranked)
	if testing.expect(t, rank_ok && len(ranked) == 2) {
		testing.expect_value(t, ranked[0].kind, "dead_end")
		testing.expect_value(t, ranked[1].kind, "hiccup")
		testing.expect_value(t, ranked[1].event_id, i64(5))
		testing.expect_value(t, ranked[1].related_event_id, i64(9))
		testing.expect_value(t, ranked[1].attempt_no, 2)
	}
	filter.kinds = "decision,hiccup"
	decisions, decisions_ok := task_chain_search_index_query_filtered(&index, "zirconium", filter, 10)
	defer task_chain_search_hits_destroy(decisions)
	if testing.expect(t, decisions_ok && len(decisions) == 2) do testing.expect_value(t, decisions[0].kind, "decision")
	for item in ([?]struct {query: string, event_id, related_id, scope_id: i64}{
		{"quartz", 5, 9, 0}, {"tungsten", 2, 3, 0}, {"ferrite", 2, 3, 0},
		{"vanadium", 11, 0, 0}, {"niobium", 0, 0, 43},
		{"repeated", 4, 0, 0}, {"exhausted", 6, 0, 0}, {"oscillation", 8, 0, 0}, {"merge", 10, 0, 0},
	}) {
		results, ok := task_chain_search_index_query_filtered(&index, item.query, {owner = "owner", kinds = "hiccup"}, 3)
		defer task_chain_search_hits_destroy(results)
		if testing.expect(t, ok && len(results) == 1, item.query) {
			testing.expect_value(t, results[0].task_id, "task")
			testing.expect_value(t, results[0].event_id, item.event_id)
			testing.expect_value(t, results[0].related_event_id, item.related_id)
			testing.expect_value(t, results[0].scope_decision_id, item.scope_id)
		}
	}
	wrong_owner, queried := task_chain_search_index_query_filtered(&index, "tungsten", {owner = "other_owner", kinds = "hiccup"}, 3)
	defer task_chain_search_hits_destroy(wrong_owner)
	testing.expect(t, queried && len(wrong_owner) == 0)
}

@(test)
recall_hiccup_answer_enriches_same_hit_and_task_tombstone_removes_it :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	answer, sealed := vault.seal_string("port redirected", &kr)
	if !testing.expect(t, sealed) do return
	defer delete(answer)
	history := [?]contracts.Recall_Feed_History_Source{
		{kind = "blocked", event_id = 8, attempt_no = 2, block_kind = "external"},
		{kind = "answered", event_id = 9, text = answer},
	}
	documents := []contracts.Recall_Feed_Document{{revision = 1, kind = "task", operation = "upsert",
		id = "task", task_id = "task", owner_user_id = "owner", history_complete = true, history = history[:1]}}
	if !testing.expect(t, recall_feed_apply_page(&index, {next_revision = 1, documents = documents}, "owner", &kr)) do return
	filter := Task_Chain_Search_Filter{owner = "owner", kinds = "hiccup"}
	initial, found := task_chain_search_index_query_filtered(&index, "external", filter, 10)
	defer task_chain_search_hits_destroy(initial)
	if !testing.expect(t, found && len(initial) == 1 && initial[0].related_event_id == 0) do return
	documents[0].revision, documents[0].history = 2, history[:]
	if !testing.expect(t, recall_feed_apply_page(&index, {next_revision = 2, documents = documents}, "owner", &kr)) do return
	answered, answer_found := task_chain_search_index_query_filtered(&index, "external redirected", filter, 10)
	defer task_chain_search_hits_destroy(answered)
	if testing.expect(t, answer_found && len(answered) == 1) {
		testing.expect_value(t, answered[0].id, initial[0].id)
		testing.expect_value(t, answered[0].related_event_id, i64(9))
	}
	documents[0] = {revision = 3, kind = "task", operation = "delete", id = "task", owner_user_id = "owner"}
	if !testing.expect(t, recall_feed_apply_page(&index, {next_revision = 3, documents = documents}, "owner", &kr)) do return
	remaining, queried := task_chain_search_index_query_filtered(&index, "external redirected", filter, 10)
	defer task_chain_search_hits_destroy(remaining)
	testing.expect(t, queried && len(remaining) == 0)
}

@(test)
recall_hiccup_churn_respects_migrated_attempts_and_recovery_phase :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, migration_error := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, migration_error.message) do return
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl, &conn)
	index, index_ok := task_chain_search_index_open()
	if !testing.expect(t, index_ok) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)

	for stmt in ([?]string{
		`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,brief_json,created_at,updated_at)
			VALUES('migrated','chain','owner','old','{"budget":{"max_attempts":2}}','1','1'),
			      ('work_recovery','chain','owner','worker','{}','1','1'),
			      ('review_recovery','chain','owner','reviewer','{}','1','1');`,
		`INSERT INTO task_events(event_id,task_id,chain_id,owner_user_id,ts_ms,kind,payload_json) VALUES
			(1,'migrated','chain','owner',1000,'migrated','{"state":"in_progress","attempt_no":1,"published":true}'),
			(2,'migrated','chain','owner',2000,'lease_expired','{"attempt_no":1,"kind":"work","reason":"ttl"}'),
			(3,'migrated','chain','owner',3000,'lease_granted','{"attempt_no":2,"kind":"work"}'),
			(4,'migrated','chain','owner',4000,'blocked','{"attempt_no":2,"waiting_on":{"kind":"external","reason":"legacy"}}'),
			(10,'work_recovery','chain','owner',10000,'changes_requested','{"attempt_no":1}'),
			(11,'work_recovery','chain','owner',11000,'changes_requested','{"attempt_no":2}'),
			(12,'work_recovery','chain','owner',12000,'recovery_opened','{"in_review":false,"previous_block":{"reason":"legacy cannot leave"}}'),
			(13,'work_recovery','chain','owner',13000,'recovery_resolved','{}'),
			(14,'work_recovery','chain','owner',14000,'lease_granted','{"attempt_no":3,"kind":"work"}'),
			(15,'work_recovery','chain','owner',15000,'changes_requested','{"attempt_no":3}'),
			(20,'review_recovery','chain','owner',20000,'changes_requested','{"attempt_no":1}'),
			(21,'review_recovery','chain','owner',21000,'changes_requested','{"attempt_no":2}'),
			(22,'review_recovery','chain','owner',22000,'recovery_opened','{"in_review":true}'),
			(23,'review_recovery','chain','owner',23000,'recovery_resolved','{}'),
			(24,'review_recovery','chain','owner',24000,'changes_requested','{"attempt_no":3}');`,
	}) {
		if !testing.expect(t, sqlite.exec(&conn, stmt)) do return
	}
	page, err := iface.taskchain_recall_feed_page(&repo, "owner", 0, 100)
	if !testing.expect(t, err.code == .None) do return
	raw, marshal_error := json.marshal(struct {data: contracts.Recall_Feed_Page}{page}, allocator = context.temp_allocator)
	if !testing.expect(t, marshal_error == nil && !strings.contains(string(raw), "legacy")) do return
	decoded, ok := bridge_recall_feed_decode(string(raw))
	if !testing.expect(t, ok && recall_feed_apply_page(&index, decoded, "owner", &kr)) do return
	for expected in ([?]struct {term, task: string, event_id: i64}{
		{"exhausted", "migrated", 4},
		{"oscillation", "review_recovery", 24},
	}) {
		hits, found := task_chain_search_index_query_filtered(&index, expected.term, {owner = "owner", kinds = "hiccup"}, 10)
		defer task_chain_search_hits_destroy(hits)
		if testing.expect(t, found && len(hits) == 1, expected.term) {
			testing.expect_value(t, hits[0].task_id, expected.task)
			testing.expect_value(t, hits[0].event_id, expected.event_id)
		}
	}
}

@(test)
recall_hiccup_migrated_pause_links_the_original_event_and_sealed_answer :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, migration_error := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, migration_error.message) do return
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl, &conn)
	index, index_ok := task_chain_search_index_open()
	if !testing.expect(t, index_ok) do return
	defer task_chain_search_index_close(&index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	answer, sealed := vault.seal_string("release window confirmed", &kr)
	if !testing.expect(t, sealed) do return
	defer delete(answer)

	for stmt in ([?]string{
		`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
			VALUES('paused','chain','owner','Paused','1','1'),
			      ('ordinary','chain','owner','Ordinary','1','1'),
			      ('other','chain','owner','Other','1','1');`,
		fmt.tprintf(`INSERT INTO task_events(event_id,task_id,chain_id,owner_user_id,ts_ms,kind,payload_json) VALUES
			(1,'paused','chain','owner',1000,'migrated','{{"state":"backlog","attempt_no":0,"published":1,"blocked_on":{{"kind":"human","reason":"paused_before_v2","since":"1","private":"legacy confidential"}}}}'),
			(2,'paused','chain','owner',2000,'answered','{{"note":"%s"}}'),
			(3,'ordinary','chain','owner',3000,'migrated','{{"state":"ready","attempt_no":0,"published":1,"blocked_on":null}}'),
			(4,'other','chain','owner',4000,'migrated','{{"state":"backlog","attempt_no":0,"published":1,"blocked_on":{{"kind":"human","reason":"legacy confidential"}}}}');`, answer),
	}) {
		if !testing.expect(t, sqlite.exec(&conn, stmt)) do return
	}
	page, err := iface.taskchain_recall_feed_page(&repo, "owner", 0, 100)
	if !testing.expect(t, err.code == .None) do return
	raw, marshal_error := json.marshal(struct {data: contracts.Recall_Feed_Page}{page}, allocator = context.temp_allocator)
	if !testing.expect(t, marshal_error == nil && !strings.contains(string(raw), "legacy confidential") &&
	   !strings.contains(string(raw), "release window confirmed") && strings.contains(string(raw), answer)) {
		return
	}
	decoded, ok := bridge_recall_feed_decode(string(raw))
	if !testing.expect(t, ok && recall_feed_apply_page(&index, decoded, "owner", &kr)) do return

	filter := Task_Chain_Search_Filter{owner = "owner", kinds = "hiccup"}
	hits, found := task_chain_search_index_query_filtered(&index, "confirmed", filter, 10)
	defer task_chain_search_hits_destroy(hits)
	if testing.expect(t, found && len(hits) == 1) {
		testing.expect_value(t, hits[0].task_id, "paused")
		testing.expect_value(t, hits[0].id, "paused:event:1:blocker")
		testing.expect_value(t, hits[0].event_id, i64(1))
		testing.expect_value(t, hits[0].related_event_id, i64(2))
		testing.expect_value(t, hits[0].attempt_no, 0)
	}
	// Neither a null nor an arbitrary legacy blocked_on value is a known
	// migrated pause. Check the indexed result set, not just wire omission.
	for task_id in ([?]string{"ordinary", "other"}) {
		filter.tasks = task_id
		absent, queried := task_chain_search_index_query_filtered(&index, "block pause migration confidential", filter, 10)
		defer task_chain_search_hits_destroy(absent)
		testing.expect(t, queried && len(absent) == 0, task_id)
	}
}
