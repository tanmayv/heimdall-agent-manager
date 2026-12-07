package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"

KC_TOPICS :: [?][2]string{
	{"ktop_migration", "SQLite migration ledger: register every migration in migration_order and keep ledger names unique"},
	{"ktop_jetstream", "JetStream redelivery: consumers acknowledge after commit and dedupe redelivered messages by stream sequence"},
	{"ktop_arena", "Arena allocator: use a growing virtual arena for scratch memory and destroy the arena after each pass"},
	{"ktop_telegram", "Telegram webhook: verify the webhook secret header before parsing Telegram updates"},
	{"ktop_cursor", "Button cursor styling: buttons use the pointer cursor on hover"},
}

// 35 done tasks: 14 migration, 10 JetStream, 7 arena, 2 Telegram, 2 with no
// matching topic; plus one unfinished Telegram task that must be ignored.
kc_fixture :: proc(t: ^testing.T, state: ^Task_Chain_Search_State, kr: ^vault.Vault_Keyring) -> (task_ids: []string, ok: bool) {
	docs := make([dynamic]Task_Chain_Search_Document, context.temp_allocator)
	ids := make([dynamic]string, context.temp_allocator)
	add :: proc(docs: ^[dynamic]Task_Chain_Search_Document, ids: ^[dynamic]string, n: int, title, body: string, status := "done") {
		id := fmt.tprintf("task_kc%03d", len(ids))
		append(ids, id)
		append(docs, Task_Chain_Search_Document{kind = "task", id = id, task_id = id, chain_id = "chain_kc", project_id = "proj_kc",
			owner_user_id = "owner", status = status, title = fmt.tprintf("%s %d", title, n), description = body, updated_at = "2026-12-01T00:00:00Z"})
	}
	for i in 0 ..< 14 do add(&docs, &ids, i, "Register migration ledger entry", "Add the migration to migration_order")
	for i in 0 ..< 10 do add(&docs, &ids, i, "Fix JetStream redelivery", "Dedupe redelivered messages by stream sequence")
	for i in 0 ..< 7 do add(&docs, &ids, i, "Scratch arena allocator", "Destroy the growing virtual arena")
	for i in 0 ..< 2 do add(&docs, &ids, i, "Telegram webhook secret", "Verify the Telegram webhook header")
	for i in 0 ..< 2 do add(&docs, &ids, i, "Quarterly invoice wording", "Reword the invoice footer")
	add(&docs, &ids, 9, "Telegram webhook secret", "Verify the Telegram webhook header", "in_progress")
	// Decisions and dead ends of a migration task count and feed its query.
	append(&docs, Task_Chain_Search_Document{kind = "decision", id = "task_kc000", task_id = "task_kc000", attempt_no = 1, part = 1,
		chain_id = "chain_kc", owner_user_id = "owner", description = "Keep ledger names unique"})
	append(&docs, Task_Chain_Search_Document{kind = "dead_end", id = "task_kc000", task_id = "task_kc000", attempt_no = 1, part = 1,
		chain_id = "chain_kc", owner_user_id = "owner", description = "Renumbering a migration broke the ledger"})
	// Another owner's task with the same id shape is never read.
	append(&docs, Task_Chain_Search_Document{kind = "task", id = "task_kc900", task_id = "task_kc900", chain_id = "chain_kc",
		owner_user_id = "other", status = "done", title = "Telegram webhook secret"})
	if !testing.expect(t, prompt_test_add(state, docs[:])) do return
	for topic, i in KC_TOPICS {
		doc := recall_topic_fixture(kr, topic[0], strings.to_lower(topic[0][5:], context.temp_allocator), topic[0][5:], topic[1])
		rev := i64(100 + i)
		page := contracts.Recall_Feed_Page{next_revision = rev, documents = []contracts.Recall_Feed_Document{{
			revision = rev, operation = "upsert", owner_user_id = "owner", kind = "topic", id = topic[0], topic = doc}}}
		if !testing.expect(t, recall_feed_apply_page(&state.index, page, "owner", kr)) do return
	}
	state.index.recall_ready = true
	return ids[:], true
}

kc_check :: proc(task_ids: []string, generation: i64 = 1) -> contracts.Knowledge_Check_Source {
	return {chain_id = "chain_kc", project_id = "proj_kc", generation = generation, queue_seq = 7, through = "2026-12-01T00:00:00Z", task_ids = task_ids}
}

kc_topic_ids :: proc(score: Knowledge_Check_Score) -> string {
	ids := make([dynamic]string, context.temp_allocator)
	for topic in score.topics do append(&ids, fmt.tprintf("%s=%d", topic.id, len(topic.task_ids)))
	return strings.join(ids[:], ",", context.temp_allocator)
}

@(test)
knowledge_check_picks_topics_most_tasks_share :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	ids, ok := kc_fixture(t, &state, &kr)
	if !ok do return
	env := Knowledge_Check_Env{owner = "owner", state = &state, now = prompt_test_now()}
	score, scored := knowledge_check_score(&env, kc_check(ids))
	if !testing.expect(t, scored) do return
	// 35 tasks keep up to 4 topics, most votes first; Telegram (2 votes) is
	// the fourth. The invoice tasks match nothing.
	testing.expect_value(t, kc_topic_ids(score), "ktop_migration=14,ktop_jetstream=10,ktop_arena=7,ktop_telegram=2")
	testing.expect_value(t, score.tasks, 35)
	testing.expect_value(t, score.items, 37) // 35 titles + 1 decision + 1 dead end
	testing.expect(t, score.topics[0].votes > 14, "the migration decision and dead end vote too")
	testing.expect_value(t, score.decisions, 1)
	testing.expect_value(t, score.dead_ends, 1)

	event := knowledge_check_event(kc_check(ids), score)
	testing.expect_value(t, event.type, contracts.Knowledge_Check_Event_Type)
	testing.expect_value(t, event.idempotency_key, "chain_kc:1")
	data := event.data.(json.Object)
	testing.expect_value(t, len(data["matches"].(json.Array)), 14 + 10 + 7 + 2)
	testing.expect_value(t, data["max_task_count"].(json.Integer), 14)
	// Ids and counts only: no task text reaches the Hub.
	body, _ := json.marshal(event, allocator = context.temp_allocator)
	testing.expect(t, !strings.contains(string(body), "ledger") && !strings.contains(string(body), "Telegram"), string(body))
}

// A reopened chain lists only the tasks changed since the last check. A topic
// needs 2 votes: one vote each for two topics keeps neither.
@(test)
knowledge_check_reopened_chain_scores_only_new_tasks :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	ids, ok := kc_fixture(t, &state, &kr)
	if !ok do return
	env := Knowledge_Check_Env{owner = "owner", state = &state, now = prompt_test_now()}
	both_jetstream := []string{ids[14], ids[15]}
	score, scored := knowledge_check_score(&env, kc_check(both_jetstream, 2))
	if !testing.expect(t, scored) do return
	testing.expect_value(t, kc_topic_ids(score), "ktop_jetstream=2")
	testing.expect_value(t, score.tasks, 2)
	mixed := []string{ids[14], ids[24]}
	score, scored = knowledge_check_score(&env, kc_check(mixed, 3))
	testing.expect(t, scored && len(score.topics) == 0)
	event := knowledge_check_event(kc_check(mixed, 3), score)
	testing.expect_value(t, event.type, contracts.Knowledge_Check_Clear_Event_Type)
	testing.expect(t, !("matches" in event.data.(json.Object)))
	testing.expect_value(t, event.data.(json.Object)["new_task_count"].(json.Integer), 2)
}

Kc_Hub :: struct {
	checks: []contracts.Knowledge_Check_Source,
	gets, posts, accepted, lose_responses: int,
	keys: map[string]bool,
	afters: [dynamic]string,
	lock_on_get: ^Task_Chain_Search_State,
}

@(thread_local) kc_hub: ^Kc_Hub

kc_fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	h := kc_hub
	if req.method == .GET {
		h.gets += 1
		append(&h.afters, req.query[0].value)
		body, _ := json.marshal(struct{data: struct{checks: []contracts.Knowledge_Check_Source}}{{h.checks}})
		return {status = 200, body = body}, .None
	}
	h.posts += 1
	input: contracts.Bridge_Events_Input
	encoded, _ := req.body.(httpc.Json_Body)
	if json.unmarshal(encoded.encoded, &input, allocator = context.temp_allocator) != nil do return {status = 400}, .None
	results := make([dynamic]contracts.Bridge_Event_Result, context.temp_allocator)
	for event, i in input.events {
		status := "duplicate" if h.keys[event.idempotency_key] else "accepted"
		if status == "accepted" {
			h.keys[strings.clone(event.idempotency_key)] = true
			h.accepted += 1
		}
		append(&results, contracts.Bridge_Event_Result{index = i, status = status})
	}
	if h.lose_responses > 0 {
		h.lose_responses -= 1
		return {}, .Recv // stored, but the Bridge never hears back
	}
	body, _ := json.marshal(struct{data: struct{results: []contracts.Bridge_Event_Result}}{{results[:]}})
	return {status = 200, body = body}, .None
}

// The Bridge stops after storing the result but before hearing back. After a
// restart (fresh cursor) it redoes the check; the Hub sees one result.
@(test)
knowledge_check_restart_mid_check_yields_one_result :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	ids, ok := kc_fixture(t, &state, &kr)
	if !ok do return
	hub := Kc_Hub{checks = []contracts.Knowledge_Check_Source{kc_check(ids)}, lose_responses = 1}
	defer {for k in hub.keys do delete(k); delete(hub.keys); delete(hub.afters)}
	kc_hub = &hub
	cursor: i64 = 0
	env := Knowledge_Check_Env{state = &state, fetch = kc_fetch, credential = "test", cursor = &cursor, now = prompt_test_now()}
	bridge_knowledge_check_refresh("owner", 0, env)
	testing.expect_value(t, hub.posts, 1)
	restarted: i64 = 0
	env.cursor = &restarted
	bridge_knowledge_check_refresh("owner", 0, env)
	bridge_knowledge_check_refresh("owner", 0, env)
	testing.expect_value(t, hub.posts, 3)
	testing.expect_value(t, hub.accepted, 1)
	testing.expect_value(t, len(hub.keys), 1)
	testing.expect(t, hub.keys["chain_kc:1"])
	// A short page wraps the cursor so chains left unchecked come round again.
	testing.expect_value(t, restarted, 0)
}

knowledge_check_lock_vector :: proc(state: ^Task_Chain_Search_State, query: string, buffer: []f32) -> Recall_Query_Vector {
	task_chain_search_set_vault_locked(state, true)
	return {}
}

// Locked before the pass: no Hub traffic. Locked mid-check: nothing posted.
@(test)
knowledge_check_locked_vault_writes_nothing :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	ids, ok := kc_fixture(t, &state, &kr)
	if !ok do return
	hub := Kc_Hub{checks = []contracts.Knowledge_Check_Source{kc_check(ids)}}
	defer {delete(hub.keys); delete(hub.afters)}
	kc_hub = &hub
	cursor: i64 = 5
	env := Knowledge_Check_Env{state = &state, fetch = kc_fetch, credential = "test", cursor = &cursor, now = prompt_test_now()}
	env.vector_for = knowledge_check_lock_vector
	bridge_knowledge_check_refresh("owner", 0, env)
	testing.expect_value(t, hub.gets, 1)
	testing.expect_value(t, hub.posts, 0)
	testing.expect_value(t, cursor, 5)
	sync.rw_mutex_shared_lock(&state.mutex)
	locked := state.vault_locked
	sync.rw_mutex_shared_unlock(&state.mutex)
	testing.expect(t, locked)
	bridge_knowledge_check_refresh("owner", 0, env)
	testing.expect_value(t, hub.gets, 1)
	testing.expect_value(t, hub.posts, 0)
}

@(test)
knowledge_check_vote_rule :: proc(t: ^testing.T) {
	names :: proc(topics: []Knowledge_Check_Topic) -> string {
		out := make([dynamic]string, context.temp_allocator)
		for topic in topics do append(&out, fmt.tprintf("%s=%d/%d", topic.id, topic.votes, len(topic.task_ids)))
		return strings.join(out[:], ",", context.temp_allocator)
	}
	// Two items of one task are 2 votes from 1 task; one item is not enough.
	testing.expect_value(t, names(knowledge_check_pick({"t1", "t1"}, {"a", "a"}, 1)), "a=2/1")
	testing.expect_value(t, names(knowledge_check_pick({"t1"}, {"a"}, 1)), "")
	testing.expect_value(t, names(knowledge_check_pick({"t1", "t2"}, {"a", "b"}, 2)), "")
	testing.expect_value(t, names(knowledge_check_pick({"t1"}, {""}, 1)), "")
	// Most votes first, ties by id, singletons drop; the cap follows the task count.
	items := []string{"t1", "t1", "t2", "t3", "t3", "t3", "t4", "t5", "t6", "t6"}
	tops := []string{"d", "d", "c", "c", "c", "b", "e", "", "b", "a"}
	testing.expect_value(t, names(knowledge_check_pick(items, tops, 25)), "c=3/2,b=2/2,d=2/1")
	testing.expect_value(t, names(knowledge_check_pick(items, tops, 9)), "c=3/2")
	// One topic per 10 done tasks, at least 1, at most Knowledge_Check_Max_Topics.
	testing.expect_value(t, knowledge_check_cap(0), 1)
	testing.expect_value(t, knowledge_check_cap(9), 1)
	testing.expect_value(t, knowledge_check_cap(11), 2)
	testing.expect_value(t, knowledge_check_cap(25), 3)
	testing.expect_value(t, knowledge_check_cap(150), 10)
	testing.expect_value(t, contracts.Knowledge_Check_Max_Topics, 10)
}

// The shape of the miss on chain_18eee21389a9ee4c: each task has long
// decisions, then dead ends about testing. One clipped query per task (the old
// check) was filled by the decisions and never reached the dead ends; per-item
// queries let the dead ends vote for the testing topic.
@(test)
knowledge_check_dead_ends_vote_after_long_decisions :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	filler := strings.repeat("Customer invoice footer wording stays formal and short for quarterly statements. ", 6, context.temp_allocator)
	dead_end := "Linker failures for libcurl and sqlite outside the pinned devshell; running the suite inside the devshell fixed them"
	docs := make([dynamic]Task_Chain_Search_Document, context.temp_allocator)
	ids := []string{"task_ms1", "task_ms2", "task_ms3"}
	for id, i in ids {
		append(&docs, Task_Chain_Search_Document{kind = "task", id = id, task_id = id, chain_id = "chain_ms", project_id = "proj_kc",
			owner_user_id = "owner", status = "done", title = fmt.tprintf("Invoice copy pass %d", i), description = "Polish invoice copy",
			updated_at = "2026-12-01T00:00:00Z"})
		for part in 1 ..= 3 {
			append(&docs, Task_Chain_Search_Document{kind = "decision", id = id, task_id = id, attempt_no = 1, part = part,
				chain_id = "chain_ms", owner_user_id = "owner", description = fmt.tprintf("%d. %s", part, filler)})
		}
		// Repeated on a second attempt: still one item.
		for attempt in 1 ..= 2 {
			append(&docs, Task_Chain_Search_Document{kind = "dead_end", id = id, task_id = id, attempt_no = attempt, part = 1,
				chain_id = "chain_ms", owner_user_id = "owner", description = dead_end})
		}
	}
	if !testing.expect(t, prompt_test_add(&state, docs[:])) do return
	topic := recall_topic_fixture(&kr, "ktop_testing", "linker-failures", "Linker failures",
		"Linker failures: libcurl and sqlite libraries come from the pinned devshell, so run the suite inside the devshell")
	page := contracts.Recall_Feed_Page{next_revision = 400, documents = []contracts.Recall_Feed_Document{{
		revision = 400, operation = "upsert", owner_user_id = "owner", kind = "topic", id = "ktop_testing", topic = topic}}}
	if !testing.expect(t, recall_feed_apply_page(&state.index, page, "owner", &kr)) do return
	// The old single query: title, then decisions, then dead ends, clipped.
	old := strings.concatenate({"Invoice copy pass 0\n1. ", filler, "\n2. ", filler, "\n3. ", filler, "\n", dead_end}, context.temp_allocator)
	testing.expect(t, !strings.contains(recall_completion_clip(old, KNOWLEDGE_CHECK_QUERY_BYTES), "devshell"), "the old query never reached the dead end")
	env := Knowledge_Check_Env{owner = "owner", state = &state, now = prompt_test_now()}
	check := kc_check(ids)
	check.chain_id = "chain_ms"
	score, scored := knowledge_check_score(&env, check)
	if !testing.expect(t, scored) do return
	testing.expect_value(t, kc_topic_ids(score), "ktop_testing=3")
	testing.expect_value(t, score.items, 3 * (1 + 3 + 1))
	testing.expect_value(t, score.dead_ends, 6)
}

// Batches stay under the Hub's body limit and event count, in order.
@(test)
knowledge_check_batches_fit_the_body_limit :: proc(t: ^testing.T) {
	topics := make([]Knowledge_Check_Topic, contracts.Knowledge_Check_Max_Topics, context.temp_allocator)
	for &topic, i in topics {
		topic.id = fmt.tprintf("ktop_%016x", i)
		topic.votes = 40
		topic.task_ids = make([dynamic]string, context.temp_allocator)
		for j in 0 ..< contracts.Knowledge_Check_Max_Topic_Tasks do append(&topic.task_ids, fmt.tprintf("task_%016x", j))
	}
	events := make([dynamic]contracts.Bridge_Event, context.temp_allocator)
	for i in 0 ..< contracts.Knowledge_Check_Batch * 3 {
		check := kc_check({"task_1"}, i64(i + 1))
		check.chain_id = fmt.tprintf("chain_%016x", i)
		append(&events, knowledge_check_event(check, {topics = topics, tasks = 150}))
	}
	single, _ := json.marshal(events[0], allocator = context.temp_allocator)
	testing.expect(t, len(single) > 8 * 1024, "a full event is large enough that 8 per POST would not fit")
	runs := knowledge_check_batches(events[:])
	next := 0
	for run in runs {
		testing.expect_value(t, run[0], next)
		testing.expect(t, run[1] > run[0] && run[1] - run[0] <= contracts.Bridge_Event_Batch_Max)
		body, _ := json.marshal(contracts.Bridge_Events_Input{events[run[0]:run[1]]}, allocator = context.temp_allocator)
		testing.expect(t, len(body) <= contracts.Bridge_Event_Max_Body, fmt.tprintf("batch %v is %d bytes", run, len(body)))
		next = run[1]
	}
	testing.expect_value(t, next, len(events))
	testing.expect(t, len(runs) > 1)
	small := []contracts.Bridge_Event{{type = "x"}, {type = "y"}}
	testing.expect_value(t, len(knowledge_check_batches(small)), 1)
	testing.expect_value(t, len(knowledge_check_batches(nil)), 0)
}

// Completed chains are compacted: the task row keeps no text. The check still
// reads each task's title and goal, which recall search cannot match.
@(test)
knowledge_check_reads_compacted_task_title_and_goal :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	if _, ok := kc_fixture(t, &state, &kr); !ok do return
	ids := []string{"task_cp1", "task_cp2", "task_cp3"}
	for id, i in ids {
		title, _ := vault.seal_string(fmt.tprintf("Redelivery fix %d", i), &kr, context.temp_allocator)
		goal, _ := vault.seal_string("Dedupe JetStream redelivered messages by stream sequence", &kr, context.temp_allocator)
		rev := i64(200 + i)
		page := contracts.Recall_Feed_Page{next_revision = rev, documents = []contracts.Recall_Feed_Document{{
			revision = rev, operation = "upsert", owner_user_id = "owner", kind = "task", id = id, task_id = id,
			chain_id = "chain_cp", project_id = "proj_kc", state = "done", chain_state = "completed", compacted = true,
			title = title, goal = goal, updated_at = "2026-12-01T00:00:00Z"}}}
		if !testing.expect(t, recall_feed_apply_page(&state.index, page, "owner", &kr)) do return
	}
	hits, found := task_chain_search_index_query_filtered(&state.index, "JetStream redelivery", {owner = "owner", kinds = "task", chains = "chain_cp"}, 10)
	defer task_chain_search_hits_destroy(hits)
	testing.expect(t, found && len(hits) == 0, "compacted task text stays out of search")
	env := Knowledge_Check_Env{owner = "owner", state = &state, now = prompt_test_now()}
	check := kc_check(ids)
	check.chain_id = "chain_cp"
	score, scored := knowledge_check_score(&env, check)
	testing.expect(t, scored)
	testing.expect_value(t, kc_topic_ids(score), "ktop_jetstream=3")
	// A replacement drops the kept text with its row.
	page := contracts.Recall_Feed_Page{next_revision = 300, documents = []contracts.Recall_Feed_Document{{
		revision = 300, operation = "delete", owner_user_id = "owner", kind = "task", id = "task_cp1"}}}
	testing.expect(t, recall_feed_apply_page(&state.index, page, "owner", &kr))
	stmt: Task_Chain_Search_Stmt
	testing.expect_value(t, sqlite3_prepare_v2(state.index.db, "SELECT count(*) FROM recall_task_text", -1, &stmt, nil), TASK_CHAIN_SEARCH_SQLITE_OK)
	defer sqlite3_finalize(stmt)
	testing.expect_value(t, sqlite3_step(stmt), TASK_CHAIN_SEARCH_SQLITE_ROW)
	testing.expect_value(t, sqlite3_column_int64(stmt, 0), 2)
}

// Something always ranks first among topic sections, so a task counts only on
// absolute evidence: on the lexical path, enough meaningful shared words.
@(test)
knowledge_check_unrelated_task_matches_no_topic :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	ids, ok := kc_fixture(t, &state, &kr)
	if !ok do return
	near := Task_Chain_Search_Document{kind = "task", id = "task_kc_near", task_id = "task_kc_near", chain_id = "chain_kc",
		project_id = "proj_kc", owner_user_id = "owner", status = "done", title = "Button hover colour",
		description = "Pick a warmer hover colour for the primary button", updated_at = "2026-12-01T00:00:00Z", source_revision = 900}
	if !testing.expect(t, task_chain_search_index_upsert(&state.index, near)) do return
	env := Knowledge_Check_Env{owner = "owner", state = &state, now = prompt_test_now()}
	for single, i in ([?][]string{{ids[33]}, {"task_kc_near"}}) {
		score, scored := knowledge_check_score(&env, kc_check(single, i64(4 + i)))
		testing.expect(t, scored && len(score.topics) == 0, kc_topic_ids(score))
		testing.expect_value(t, score.tasks, 1)
	}
	// A related single task is one vote: not enough alone. Two related tasks are.
	score, scored := knowledge_check_score(&env, kc_check({ids[31]}, 6))
	testing.expect(t, scored && len(score.topics) == 0, kc_topic_ids(score))
	score, scored = knowledge_check_score(&env, kc_check({ids[31], ids[32]}, 7))
	testing.expect(t, scored)
	testing.expect_value(t, kc_topic_ids(score), "ktop_telegram=2")
}

@(thread_local) kc_cosine_query: [2]f32

kc_fixed_vector :: proc(state: ^Task_Chain_Search_State, query: string, buffer: []f32) -> Recall_Query_Vector {
	buffer[0], buffer[1] = kc_cosine_query[0], kc_cosine_query[1]
	return {buffer[:2], "model"}
}

// With usable vectors the best section's raw cosine decides, whatever the
// lexical ranking says.
@(test)
knowledge_check_vector_match_needs_minimum_cosine :: proc(t: ^testing.T) {
	state := Task_Chain_Search_State{}
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	ids, ok := kc_fixture(t, &state, &kr)
	if !ok do return
	if !testing.expect(t, recall_index_set_model(&state.index, "model")) do return
	stmt: Task_Chain_Search_Stmt
	if !testing.expect(t, sqlite3_prepare_v2(state.index.db, "SELECT rowid, id, source_revision FROM task_chain_search_docs WHERE kind = 'topic-section'", -1, &stmt, nil) == TASK_CHAIN_SEARCH_SQLITE_OK) do return
	sections := 0
	for sqlite3_step(stmt) == TASK_CHAIN_SEARCH_SQLITE_ROW {
		id := task_chain_search_column_text(stmt, 1)
		migration := id == "ktop_migration"
		delete(id, runtime.default_allocator())
		// Migration points along x; every other topic points away from both queries.
		a, b: f32 = 1, 0
		if !migration do a, b = 0, -1
		testing.expect(t, recall_test_store_vector(&state.index, sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 2), a, b))
		sections += 1
	}
	sqlite3_finalize(stmt)
	testing.expect_value(t, sections, len(KC_TOPICS))
	state.index.vector_ready = true
	env := Knowledge_Check_Env{owner = "owner", state = &state, now = prompt_test_now(), vector_for = kc_fixed_vector}
	both_migration := []string{ids[0], ids[1]}
	kc_cosine_query = {0.8, 0.6} // cosine 0.80 with the migration section
	score, scored := knowledge_check_score(&env, kc_check(both_migration, 2))
	testing.expect(t, scored)
	testing.expect_value(t, kc_topic_ids(score), "ktop_migration=2")
	kc_cosine_query = {0.6, 0.8} // 0.60: below the floor although the words match
	score, scored = knowledge_check_score(&env, kc_check(both_migration, 3))
	testing.expect(t, scored && len(score.topics) == 0, kc_topic_ids(score))
}
