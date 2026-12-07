package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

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
