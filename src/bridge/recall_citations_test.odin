package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

@(private = "file")
recall_citations_test_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/recall-citations-%s-%d", os.temp_dir(context.temp_allocator), name, time.to_unix_nanoseconds(time.now()))
	_ = bridge_make_directory_all(dir)
	return dir
}

@(private = "file")
recall_citations_test_row :: proc(kind: Recall_Citation_Kind, subject, item: string, at_ms: i64 = 1_800_000_000_000) -> Recall_Citation {
	return {at_ms = at_ms, kind = kind, surface = .Message, subject_id = subject,
		conversation_id = "chat_c1", instance_id = "inst_a", item_id = item}
}

@(test)
recall_citations_store_dedups_and_survives_reopen :: proc(t: ^testing.T) {
	dir := recall_citations_test_dir("dedup")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/%s", dir, RECALL_CITATIONS_FILENAME)

	store, ok := recall_citations_open(path)
	testing.expect(t, ok)
	n, wrote := recall_citations_write(store, {
		recall_citations_test_row(.Shown, "msg_1", "task_a"),
		recall_citations_test_row(.Shown, "msg_1", "task_b"),
		recall_citations_test_row(.Shown, "msg_1", "task_a"), // duplicate in the batch
		recall_citations_test_row(.Cited, "msg_1", "task_a"), // same item, other kind
	})
	testing.expect(t, wrote)
	testing.expect_value(t, n, 4)
	_, _ = recall_citations_write(store, {recall_citations_test_row(.Shown, "msg_1", "task_b")}) // replay
	recall_citations_close(&store)

	// A fresh handle (as after a bridge restart or index rebuild) sees the same rows.
	store, ok = recall_citations_open(path)
	testing.expect(t, ok)
	defer recall_citations_close(&store)
	rows, read_ok := recall_citations_read(store, "chat_c1", "", 0, 100, context.temp_allocator)
	testing.expect(t, read_ok)
	testing.expect_value(t, len(rows), 3)
	if len(rows) == 3 {
		testing.expect_value(t, rows[0].item_id, "task_a")
		testing.expect_value(t, rows[0].kind, Recall_Citation_Kind.Shown)
		testing.expect_value(t, rows[2].kind, Recall_Citation_Kind.Cited)
		testing.expect(t, rows[0].seq < rows[1].seq && rows[1].seq < rows[2].seq)
	}
}

@(test)
recall_citations_read_is_incremental_per_scope :: proc(t: ^testing.T) {
	store, ok := recall_citations_open(":memory:")
	testing.expect(t, ok)
	defer recall_citations_close(&store)
	task_row := recall_citations_test_row(.Shown, "task_t1", "mem_x")
	task_row.surface, task_row.conversation_id, task_row.task_id = .Task, "", "task_t1"
	_, _ = recall_citations_write(store, {
		recall_citations_test_row(.Shown, "msg_1", "task_a"),
		task_row,
		recall_citations_test_row(.Shown, "msg_2", "task_c"),
	})

	first, _ := recall_citations_read(store, "chat_c1", "", 0, 100, context.temp_allocator)
	testing.expect_value(t, len(first), 2)
	if len(first) != 2 do return
	after, _ := recall_citations_read(store, "chat_c1", "", first[0].seq, 100, context.temp_allocator)
	testing.expect_value(t, len(after), 1)
	if len(after) == 1 do testing.expect_value(t, after[0].subject_id, "msg_2")
	none, _ := recall_citations_read(store, "chat_c1", "", first[1].seq, 100, context.temp_allocator)
	testing.expect_value(t, len(none), 0)

	tasks, _ := recall_citations_read(store, "", "task_t1", 0, 100, context.temp_allocator)
	testing.expect_value(t, len(tasks), 1)
	if len(tasks) == 1 do testing.expect_value(t, tasks[0].surface, Recall_Citation_Surface.Task)

	_, both_ok := recall_citations_read(store, "chat_c1", "task_t1", 0, 100, context.temp_allocator)
	testing.expect(t, !both_ok, "exactly one scope")
}

@(test)
recall_citations_reject_prose_and_bad_rows :: proc(t: ^testing.T) {
	testing.expect(t, recall_citation_valid(recall_citations_test_row(.Shown, "msg_1", "ktop_abc:2")))
	testing.expect(t, !recall_citation_valid(recall_citations_test_row(.Shown, "msg_1", "deploy the hub")), "spaces are prose")
	testing.expect(t, !recall_citation_valid(recall_citations_test_row(.Shown, "", "task_a")), "subject required")
	testing.expect(t, !recall_citation_valid(recall_citations_test_row(.Shown, "msg_1", "")), "item required")
	testing.expect(t, !recall_citation_valid(recall_citations_test_row(.Shown, "msg_1", "task_a", 0)), "timestamp required")
	shown_self := recall_citations_test_row(.Shown, "msg_1", "task_a")
	shown_self.self_found = true
	testing.expect(t, !recall_citation_valid(shown_self), "self_found only applies to cited rows")
	long: [RECALL_CITATIONS_ID_MAX + 1]byte
	for &b in long do b = 'a'
	testing.expect(t, !recall_citation_valid(recall_citations_test_row(.Shown, "msg_1", string(long[:]))))

	store, _ := recall_citations_open(":memory:")
	defer recall_citations_close(&store)
	n, ok := recall_citations_write(store, {recall_citations_test_row(.Shown, "msg_1", "has space"), recall_citations_test_row(.Shown, "msg_1", "task_a")})
	testing.expect(t, ok)
	testing.expect_value(t, n, 1)
}

@(test)
recall_citations_prune_drops_only_old_rows :: proc(t: ^testing.T) {
	store, _ := recall_citations_open(":memory:")
	defer recall_citations_close(&store)
	_, _ = recall_citations_write(store, {
		recall_citations_test_row(.Shown, "msg_old", "task_a", 1_000),
		recall_citations_test_row(.Shown, "msg_new", "task_b", 5_000),
	})
	testing.expect(t, recall_citations_prune(store, 2_000))
	rows, _ := recall_citations_read(store, "chat_c1", "", 0, 100, context.temp_allocator)
	testing.expect_value(t, len(rows), 1)
	if len(rows) == 1 do testing.expect_value(t, rows[0].subject_id, "msg_new")
}

@(test)
recall_citations_queue_batches_and_bounds :: proc(t: ^testing.T) {
	dir := recall_citations_test_dir("queue")
	defer os.remove_all(dir)
	q := Recall_Citation_Queue{path = fmt.tprintf("%s/%s", dir, RECALL_CITATIONS_FILENAME), run_inline = true}

	now_ms := time.to_unix_nanoseconds(time.now()) / i64(time.Millisecond)
	testing.expect(t, recall_citation_enqueue(recall_citations_test_row(.Shown, "msg_1", "task_a", now_ms), &q))
	testing.expect(t, recall_citation_enqueue(recall_citations_test_row(.Cited, "msg_1", "task_a", now_ms), &q))
	testing.expect(t, !recall_citation_enqueue(recall_citations_test_row(.Shown, "msg_1", "two words", now_ms), &q), "invalid rows are refused, not queued")
	testing.expect(t, !q.writing, "writer finished")
	testing.expect_value(t, len(q.rows), 0)
	testing.expect(t, q.last_prune_ms > 0, "first drain prunes once")

	// A writer already running only receives rows: nothing else starts.
	q.writing = true
	testing.expect(t, recall_citation_enqueue(recall_citations_test_row(.Shown, "msg_2", "task_b", now_ms), &q))
	testing.expect_value(t, len(q.rows), 1)
	recall_citation_writer(&q) // the running writer's next pass drains it
	testing.expect(t, !q.writing)

	// Bounded: a full queue drops instead of growing.
	q.writing = true
	for i in 0 ..< RECALL_CITATIONS_QUEUE_MAX {
		_ = recall_citation_enqueue(recall_citations_test_row(.Shown, fmt.tprintf("msg_f%d", i), "task_z", now_ms), &q)
	}
	dropped_before := q.dropped
	testing.expect(t, !recall_citation_enqueue(recall_citations_test_row(.Shown, "msg_over", "task_z", now_ms), &q))
	testing.expect_value(t, q.dropped, dropped_before + 1)
	recall_citation_writer(&q)

	store, _ := recall_citations_open(q.path)
	defer recall_citations_close(&store)
	rows, _ := recall_citations_read(store, "chat_c1", "", 0, 5000, context.temp_allocator)
	testing.expect_value(t, len(rows), 3 + RECALL_CITATIONS_QUEUE_MAX)
	delete(q.rows)
}

TASK_A :: "task_0123456789abcdef"
TASK_B :: "task_fedcba9876543210"
MEM_A :: "mem_00112233445566aa"
KTOP_A :: "ktop_aabbccddeeff0011"

@(test)
recall_citation_tokens_find_recall_ids_only :: proc(t: ^testing.T) {
	out := make([dynamic]string, context.temp_allocator)
	text := "Followed " + TASK_A + ":1:decision:2, see " + MEM_A + ". Also " + KTOP_A + ":section:3: and " + TASK_A + ":1:decision:2 again; not pretask_0123456789abcdef, not task_short, not mem_ZZ00112233445566."
	recall_citation_tokens(text, &out)
	if !testing.expect_value(t, len(out), 3) do return
	testing.expect_value(t, out[0], TASK_A + ":1:decision:2")
	testing.expect_value(t, out[1], MEM_A)
	testing.expect_value(t, out[2], KTOP_A + ":section:3")
}

@(test)
recall_citations_attribute_cited_to_latest_shown :: proc(t: ^testing.T) {
	store, _ := recall_citations_open(":memory:")
	defer recall_citations_close(&store)
	at := i64(1_800_000_000_000)
	shown := recall_citation_shown_rows(.Message, "msg_1", "chat_c1", "", "inst_a", {TASK_A + ":1:decision:2", "", KTOP_A}, at)
	testing.expect_value(t, len(shown), 2)
	later := recall_citation_shown_rows(.Task, "task_t9", "", "task_t9", "inst_a", {KTOP_A}, at + 1)

	chat := `{"to":"user","body":"x","reply_to":"msg_9"}`
	cited := recall_citation_cited_rows("agent.chat.send", chat, "", "inst_a", {TASK_A, KTOP_A + ":section:3", MEM_A, TASK_B}, at + 2)
	other := recall_citation_cited_rows("agent.chat.send", chat, "", "inst_b", {TASK_A}, at + 2)
	rows := make([dynamic]Recall_Citation, context.temp_allocator)
	append(&rows, ..shown)
	append(&rows, ..later)
	append(&rows, ..cited) // same batch: attribution sees the uncommitted shown rows
	append(&rows, ..other)
	_, ok := recall_citations_write(store, rows[:])
	testing.expect(t, ok)

	msg_rows, _ := recall_citations_read(store, "chat_c1", "", 0, 100, context.temp_allocator)
	found_task := false
	for r in msg_rows do if r.kind == .Cited {
		testing.expect_value(t, r.subject_id, "msg_1")
		testing.expect_value(t, r.item_id, TASK_A + ":1:decision:2") // cited base, paired with the shown part
		testing.expect(t, !r.self_found)
		found_task = true
	}
	testing.expect(t, found_task)

	// The topic was shown again later for a task: the latest shown row wins.
	task_rows, _ := recall_citations_read(store, "", "task_t9", 0, 100, context.temp_allocator)
	cited_topic := 0
	for r in task_rows do if r.kind == .Cited && r.item_id == KTOP_A do cited_topic += 1
	testing.expect_value(t, cited_topic, 1)

	// Unshown memory is self-found under the reply's message; unshown task ids and
	// other instances' citations are dropped.
	stmt: Task_Chain_Search_Stmt
	_ = sqlite3_prepare_v2(store.db, "SELECT subject_id, self_found FROM recall_citations WHERE kind='cited' AND item_id=?1", -1, &stmt, nil)
	_ = task_chain_search_bind_text(stmt, 1, MEM_A)
	testing.expect_value(t, sqlite3_step(stmt), c.int(TASK_CHAIN_SEARCH_SQLITE_ROW))
	subject := task_chain_search_column_text(stmt, 0)
	testing.expect_value(t, subject, "msg_9")
	testing.expect_value(t, sqlite3_column_int64(stmt, 1), i64(1))
	_ = sqlite3_finalize(stmt)
	count: Task_Chain_Search_Stmt
	_ = sqlite3_prepare_v2(store.db, "SELECT count(*) FROM recall_citations WHERE kind='cited'", -1, &count, nil)
	_ = sqlite3_step(count)
	testing.expect_value(t, sqlite3_column_int64(count, 0), i64(3)) // task (msg_1), topic (task_t9), memory (self-found)
	_ = sqlite3_finalize(count)
}

@(test)
recall_citation_cited_rows_pick_fallback_subject :: proc(t: ^testing.T) {
	at := i64(1_800_000_000_000)
	comment := recall_citation_cited_rows("agent.task.comment", `{"task_id":"task_t1","body":"x"}`, "", "inst_a", {MEM_A}, at)
	testing.expect_value(t, comment[0].subject_id, "task_t1")
	testing.expect_value(t, comment[0].surface, Recall_Citation_Surface.Task)
	submit := recall_citation_cited_rows("agent.lease.submit", `{"summary":"x"}`, `{"v":1,"ok":true,"data":{"data":{"task":{"task_id":"task_t2"}}}}`, "inst_a", {MEM_A}, at)
	testing.expect_value(t, submit[0].subject_id, "task_t2")
	chat := recall_citation_cited_rows("agent.chat.send", `{"to":"user","body":"x"}`, "", "inst_a", {MEM_A}, at)
	testing.expect_value(t, chat[0].subject_id, "") // no reply_to: kept only if attributed
	testing.expect(t, recall_citation_valid(chat[0]))
	testing.expect_value(t, len(recall_citation_cited_rows("agent.chat.send", `{}`, "", "", {MEM_A}, at)), 0)
}

@(test)
recall_citation_scan_collects_chat_and_comment_ids :: proc(t: ^testing.T) {
	plain :: proc(owned: string) -> string {return owned}
	ok := Bridge_Local_Relay_Result{ok = true, status = 200, body = "{}"}
	recall := make([dynamic]string, context.temp_allocator)
	ids := bridge_memory_write_citation_ids("agent.chat.send", `{"to":"user","body":"Per ` + TASK_A + ` and ` + MEM_A + `"}`, ok, plain, nil, &recall)
	testing.expect_value(t, len(ids), 0) // chat never counts as memory usage
	testing.expect_value(t, len(recall), 2)
	testing.expect_value(t, len(bridge_memory_write_citation_ids("agent.chat.send", `{"body":"` + MEM_A + `"}`, ok, plain)), 0)

	clear(&recall)
	topics := make([dynamic]string, context.temp_allocator)
	ids = bridge_memory_write_citation_ids("agent.task.comment", `{"task_id":"task_t1","body":"Used ` + MEM_A + ` and ` + KTOP_A + `"}`, ok, plain, &topics, &recall)
	testing.expect_value(t, len(ids), 1)
	testing.expect_value(t, len(topics), 1)
	testing.expect_value(t, len(recall), 2)
}

@(test)
recall_citations_read_response_pages_with_titles :: proc(t: ^testing.T) {
	dir := recall_citations_test_dir("read")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/%s", dir, RECALL_CITATIONS_FILENAME)
	store, _ := recall_citations_open(path)
	at := i64(1_800_000_000_000)
	rows := make([dynamic]Recall_Citation, context.temp_allocator)
	append(&rows, ..recall_citation_shown_rows(.Message, "msg_1", "chat_c1", "", "inst_a", {TASK_A + ":1:decision:2", KTOP_A, MEM_A}, at))
	_, _ = recall_citations_write(store, rows[:])
	recall_citations_close(&store)

	state: Task_Chain_Search_State
	index, opened := task_chain_search_index_open()
	testing.expect(t, opened)
	state.index, state.ready = index, true
	defer task_chain_search_index_close(&state.index)
	testing.expect(t, task_chain_search_index_upsert(&state.index, {kind = "task", id = TASK_A, task_id = TASK_A, title = "Deploy the Hub"}))
	testing.expect(t, task_chain_search_exec(&state.index, "INSERT INTO recall_topic_headers VALUES ('" + KTOP_A + "','o','','','How to deploy','','',0,'')"))

	page1, code1 := recall_citations_read_response({conversation_id = "chat_c1", limit = 2}, "req_1", "brg_x", path, &state)
	defer delete(page1)
	testing.expect_value(t, code1, "")
	testing.expect(t, strings.contains(page1, `"title":"Deploy the Hub"`), "composite id falls back to its task title")
	testing.expect(t, strings.contains(page1, `"title":"How to deploy"`), "topic title from its header")
	testing.expect(t, strings.contains(page1, `"has_more":true`))
	testing.expect(t, strings.contains(page1, `"titles_available":true`))

	page2, _ := recall_citations_read_response({conversation_id = "chat_c1", after = 2, limit = 2}, "req_2", "brg_x", path, &state)
	defer delete(page2)
	testing.expect(t, strings.contains(page2, MEM_A) && !strings.contains(page2, KTOP_A), "only rows after the cursor")
	testing.expect(t, strings.contains(page2, `"next_after":3,"has_more":false`))

	// Locked vault: rows still come back, titles do not.
	state.vault_locked = true
	locked, _ := recall_citations_read_response({conversation_id = "chat_c1", limit = 10}, "req_3", "brg_x", path, &state)
	defer delete(locked)
	testing.expect(t, strings.contains(locked, `"titles_available":false`) && !strings.contains(locked, "Deploy the Hub"))
}

@(test)
recall_citations_read_response_validates_and_handles_missing_file :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	_, bad_scope := recall_citations_read_response({limit = 10}, "r", "b", "/nonexistent/x.db", &state)
	testing.expect_value(t, bad_scope, "invalid_envelope")
	_, both := recall_citations_read_response({conversation_id = "chat_c1", task_id = "task_t1", limit = 10}, "r", "b", "/nonexistent/x.db", &state)
	testing.expect_value(t, both, "invalid_envelope")
	_, prose := recall_citations_read_response({task_id = "task t1", limit = 10}, "r", "b", "/nonexistent/x.db", &state)
	testing.expect_value(t, prose, "invalid_envelope")
	_, limit := recall_citations_read_response({task_id = "task_t1", limit = RECALL_CITATIONS_READ_MAX + 1}, "r", "b", "/nonexistent/x.db", &state)
	testing.expect_value(t, limit, "limit_exceeded")
	empty, code := recall_citations_read_response({task_id = "task_t1", limit = 10}, "r", "b", "/nonexistent/x.db", &state)
	defer delete(empty)
	testing.expect_value(t, code, "")
	testing.expect(t, strings.contains(empty, `"rows":[],"next_after":0,"has_more":false`))
}

@(test)
recall_citations_read_response_previews_messages :: proc(t: ^testing.T) {
	dir := recall_citations_test_dir("msgpreview")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/%s", dir, RECALL_CITATIONS_FILENAME)
	store, _ := recall_citations_open(path)
	rows := make([dynamic]Recall_Citation, context.temp_allocator)
	append(&rows, ..recall_citation_shown_rows(.Message, "msg_now", "chat_c1", "", "inst_a", {"msg_old1", "msg_gone"}, i64(1_800_000_000_000)))
	_, _ = recall_citations_write(store, rows[:])
	recall_citations_close(&store)

	state: Task_Chain_Search_State
	index, opened := task_chain_search_index_open()
	testing.expect(t, opened)
	state.index, state.ready = index, true
	defer task_chain_search_index_close(&state.index)
	body := "Ship the  vault\nunlock flow first.\n\nQuoted context (source material):\nsecret quoted text"
	testing.expect(t, task_chain_search_index_upsert(&state.index, {kind = "message", id = "msg_old1", conversation_id = "chat_c0", description = body}))

	page, code := recall_citations_read_response({conversation_id = "chat_c1", limit = 10}, "req_1", "brg_x", path, &state)
	defer delete(page)
	testing.expect_value(t, code, "")
	testing.expect(t, strings.contains(page, `"item_id":"msg_old1","title":"Ship the vault unlock flow first.","item_conversation_id":"chat_c0"`), page)
	testing.expect(t, !strings.contains(page, "secret quoted text"), "quoted context is not previewed")
	testing.expect(t, strings.contains(page, `"item_id":"msg_gone","title":"","item_conversation_id":""`), "an unindexed message has no preview")

	state.vault_locked = true
	locked, _ := recall_citations_read_response({conversation_id = "chat_c1", limit = 10}, "req_2", "brg_x", path, &state)
	defer delete(locked)
	testing.expect(t, !strings.contains(locked, "Ship the") && !strings.contains(locked, "chat_c0"), "locked vault hides previews")
}

@(test)
recall_citation_excerpt_caps_on_a_rune_boundary :: proc(t: ^testing.T) {
	long := strings.repeat("é", RECALL_CITATION_EXCERPT_MAX, context.temp_allocator)
	got := recall_citation_excerpt(long)
	testing.expect(t, strings.has_suffix(got, "…"))
	testing.expect(t, len(got) <= RECALL_CITATION_EXCERPT_MAX + len("…"))
	testing.expect(t, utf8.valid_string(got))
	testing.expect_value(t, recall_citation_excerpt("  a \n\t b  "), "a b")
}

@(test)
recall_citation_label_caps_an_indexed_message_title :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	testing.expect(t, opened)
	defer task_chain_search_index_close(&index)
	title := strings.concatenate({"  Ship\n\nthe ", strings.repeat("x", RECALL_CITATION_EXCERPT_MAX, context.temp_allocator)}, context.temp_allocator)
	testing.expect(t, task_chain_search_index_upsert(&index, {kind = "message", id = "msg_titled", conversation_id = "chat_c0", title = title, description = "body"}))
	label := recall_citation_label(&index, "msg_titled")
	testing.expect(t, strings.has_prefix(label.title, "Ship the x"), label.title)
	testing.expect(t, strings.has_suffix(label.title, "…"), label.title)
	testing.expect(t, len(label.title) <= RECALL_CITATION_EXCERPT_MAX + len("…"))
	testing.expect_value(t, label.conversation_id, "chat_c0")
}
