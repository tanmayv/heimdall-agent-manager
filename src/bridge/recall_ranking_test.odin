package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import recall_eval "odin_test:lib/recall_eval"

Recall_Eval_Vectors :: struct {
	fingerprint: string,
	dims: int,
	docs, questions: map[string]string,
}

recall_eval_vector :: proc(encoded: string, dst: []f32) -> bool {
	bytes, err := base64.decode(encoded, allocator = context.temp_allocator)
	if err != nil || len(bytes) != len(dst) do return false
	for b, i in bytes do dst[i] = f32(transmute(i8)b)
	return true
}

@(test)
recall_small_tier_hybrid_quality_floor :: proc(t: ^testing.T) {
	recall_small_tier_quality(t, false)
}

// Explicit recall builds sentence-mode lexical queries; it must hold the same floor.
@(test)
recall_small_tier_sentence_quality_floor :: proc(t: ^testing.T) {
	recall_small_tier_quality(t, true)
}

recall_small_tier_quality :: proc(t: ^testing.T, sentence: bool) {
	fixture, ok := recall_eval.fixture_parse(recall_eval.SYNTHETIC_FIXTURE, context.temp_allocator)
	if !testing.expect(t, ok) do return
	vectors: Recall_Eval_Vectors
	err := json.unmarshal_string(#load("../lib/recall_eval/testdata/small_vectors.json", string), &vectors, allocator = context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	model := contracts.BRIDGE_EMBEDDING_MODELS[0]
	if !testing.expect(t, vectors.fingerprint == model.sha256 && vectors.dims == model.dims &&
		len(vectors.docs) == len(fixture.docs) && len(vectors.questions) == len(fixture.questions)) { return }
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	if !testing.expect(t, recall_index_set_model(&index, model.sha256)) do return
	for d, i in fixture.docs {
		kind := d.kind if d.kind != "chain" else "task-chain"
		if !testing.expect(t, task_chain_search_index_upsert(&index, {
			kind = kind, id = d.id, chain_id = d.chain_id, project_id = d.project_id, source_revision = i64(i+1),
			title = d.title, description = d.body, updated_at = d.updated_at, owner_user_id = "owner",
		})) { return }
		// Insert in the same order as the vector worker, with one row per doc.
		batch: Recall_Embedding_Batch
		if !testing.expect(t, recall_index_next_batch(&index, &batch) && batch.count > 0 && batch.rows[0].revision == i64(i+1)) do return
		batch.count, batch.encoded = 1, 1
		vector: [384]f32
		if !testing.expect(t, recall_eval_vector(vectors.docs[d.id], vector[:])) do return
		wire: [1 + size_of(vector)]byte
		wire[0] = 1
		copy(wire[1:], (cast([^]byte)&vector)[:size_of(vector)])
		if !testing.expect(t, recall_index_store_batch(&index, &batch, string(wire[:]), len(vector))) do return
	}
	Eval :: struct {
		index: ^Task_Chain_Search_Index,
		vectors: ^Recall_Eval_Vectors,
		queries: []recall_eval.Question,
		now: time.Time,
		sentence: bool,
	}
	now, _ := time.rfc3339_to_time_utc(fixture.now)
	data := Eval{&index, &vectors, fixture.questions, now, sentence}
	retrieve :: proc(query: string, k: int, user: rawptr) -> ([]string, bool) {
		eval := cast(^Eval)user
		vector: [384]f32
		for question in eval.queries {
			if question.query != query do continue
			if !recall_eval_vector(eval.vectors.questions[question.id], vector[:]) do return nil, false
			hits, ok := recall_hybrid_query(eval.index, query, {owner = "owner"}, k,
				{vector[:], eval.vectors.fingerprint}, eval.now, {}, sentence = eval.sentence)
			defer task_chain_search_hits_destroy(hits)
			ids := make([]string, len(hits), context.temp_allocator)
			for hit, i in hits do ids[i] = strings.clone(hit.id, context.temp_allocator)
			return ids, ok
		}
		return nil, false
	}
	report, scored := recall_eval.run(fixture, retrieve, &data, context.temp_allocator)
	if !testing.expect(t, scored) do return
	natural: f64
	natural_count := 0
	for cat in report.categories {
		if cat.category != "natural" do continue
		natural, natural_count = cat.recall_at_10, cat.count
	}
	fmt.printf("small-tier synthetic sentence=%v questions=%d Recall@5=%.3f Recall@10=%.3f MRR=%.3f natural@10=%.3f (%d questions)\n",
		sentence, report.count, report.recall_at_5, report.recall_at_10, report.mrr, natural, natural_count)
	testing.expect(t, report.recall_at_10 >= 0.85)
	testing.expect(t, natural_count > 0 && natural >= 0.5)
}

recall_test_store_vector :: proc(index: ^Task_Chain_Search_Index, rowid, revision: i64, a, b: f32) -> bool {
	batch := Recall_Embedding_Batch{count = 1, encoded = 1}
	batch.rows[0] = {rowid, revision, 0}
	vec := [2]f32{a,b}
	wire: [1 + size_of(vec)]byte
	wire[0] = 1
	copy(wire[1:], (cast([^]byte)&vec)[:size_of(vec)])
	return recall_index_store_batch(index, &batch, string(wire[:]), len(vec))
}

@(test)
recall_fusion_is_exact_first_scoped_and_stable :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	gold := Task_Chain_Search_Document{kind = "task", id = "gold", owner_user_id = "owner", title = "mirror", project_id = "p1", source_revision = 1}
	docs := []Task_Chain_Search_Document{
		gold,
		{kind = "task", id = "semantic", owner_user_id = "owner", title = "Reflection", project_id = "p1", source_revision = 2},
		{kind = "task", id = "foreign", owner_user_id = "other", title = "mirror", project_id = "p1", source_revision = 3},
		{kind = "task", id = "wrong_project", owner_user_id = "owner", title = "mirror", project_id = "p2", source_revision = 4},
	}
	for d in docs do if !testing.expect(t, task_chain_search_index_upsert(&index, d)) do return
	if !testing.expect(t, recall_index_set_model(&index, "model-a")) do return
	if !testing.expect(t, recall_test_store_vector(&index, 2, 2, 1, 0) && recall_test_store_vector(&index, 3, 3, 1, 0) &&
		recall_test_store_vector(&index, 4, 4, 1, 0)) { return }
	filter := Task_Chain_Search_Filter{owner = "owner", projects = "p1"}
	vector := Recall_Query_Vector{[]f32{1, 0}, "model-a"}
	now := time.unix(1700000000, 0)
	hits, ok := recall_hybrid_query(&index, "mirror", filter, 10, vector, now, {})
	defer task_chain_search_hits_destroy(hits)
	if !testing.expect(t, ok && len(hits) == 2) do return
	testing.expect_value(t, hits[0].id, "gold")
	testing.expect_value(t, hits[1].id, "semantic")

	// Equal RRF sums from two arms use identity, never response/insert order.
	a := Task_Chain_Search_Hit{rowid = 100, id = "a", kind = "task", score = 1}
	z := Task_Chain_Search_Hit{rowid = 101, id = "z", kind = "task", score = 1}
	rows := recall_rank(nil, {z, a}, {a, z}, now, {})
	if testing.expect_value(t, len(rows), 2) do testing.expect_value(t, rows[0].row.hit.id, "a")

	// Tombstones invalidate the exact same vector row within the feed transaction.
	if !testing.expect(t, task_chain_search_index_delete(&index, "semantic", 5, "task")) do return
	tombstoned, found := recall_hybrid_query(&index, "mirror", filter, 10, vector, now, {})
	defer task_chain_search_hits_destroy(tombstoned)
	testing.expect(t, found && len(tombstoned) == 1 && tombstoned[0].id == "gold")
}

@(test)
recall_model_switch_purges_old_vectors_without_hiding_lexical :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	testing.expect(t, task_chain_search_index_upsert(&index, {
		kind = "memory", id = "entry", title = "bridge checklist", source_revision = 1,
	}))
	testing.expect(t, recall_index_set_model(&index, "old"))
	testing.expect(t, recall_test_store_vector(&index, 1, 1, 1, 0))
	now := time.unix(1700000000, 0)
	query := Recall_Query_Vector{[]f32{1, 0}, "old"}
	old, ok := recall_hybrid_query(&index, "unrelated", {}, 10, query, now, {})
	defer task_chain_search_hits_destroy(old)
	testing.expect(t, ok && len(old) == 1)
	testing.expect(t, recall_index_set_model(&index, "new") && index.vector_pending)
	miss, healthy := recall_hybrid_query(&index, "unrelated", {}, 10, query, now, {})
	defer task_chain_search_hits_destroy(miss)
	testing.expect(t, healthy && len(miss) == 0)
	current, lex_ok := recall_hybrid_query(&index, "checklist", {}, 10, query, now, {})
	defer task_chain_search_hits_destroy(current)
	testing.expect(t, lex_ok && len(current) == 1 && current[0].id == "entry")
	testing.expect(t, recall_test_store_vector(&index, 1, 1, 0, 1))
	new, new_ok := recall_hybrid_query(&index, "unrelated", {}, 10, {[]f32{0,1}, "new"}, now, {})
	defer task_chain_search_hits_destroy(new)
	testing.expect(t, new_ok && len(new) == 1 && new[0].id == "entry")
}

@(test)
recall_bundle_charges_citations_and_receipts_only_returned_memory :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	state := Task_Chain_Search_State{index = index}
	defer task_chain_search_index_close(&state.index)
	state.index.recall_ready = true
	testing.expect(t, task_chain_search_index_upsert(&state.index, {
		kind = "memory", id = "mem_returned", title = "checklist", owner_user_id = "owner", source_revision = 1,
	}))
	reply, ids := bridge_agent_recall_rpc_via("test", `{"query":"checklist","token_budget":350}`, "owner", &state)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, "mem_returned") && strings.contains(reply, "semantic_unavailable"))
	if testing.expect_value(t, len(ids), 1) do testing.expect_value(t, ids[0], "mem_returned")
	short, skipped := bridge_agent_recall_rpc_via("test", `{"query":"checklist","token_budget":1}`, "owner", &state)
	defer delete(short)
	testing.expect(t, strings.contains(short, "token_budget_reached") && !strings.contains(short, "mem_returned") && len(skipped) == 0)
	state.vault_locked = true
	locked, locked_ids := bridge_agent_recall_rpc_via("test", `{"query":"checklist"}`, "owner", &state)
	defer delete(locked)
	testing.expect(t, strings.contains(locked, "vault_locked") && !strings.contains(locked, "mem_returned") && len(locked_ids) == 0)
	invalid, _ := bridge_agent_recall_rpc_via("test", `{"query":"prefix vault:v1:broken"}`, "owner", &state)
	defer delete(invalid)
	testing.expect(t, strings.contains(invalid, "validation_failed"))
}


recall_test_fixed_query_vector :: proc(state: ^Task_Chain_Search_State, query: string, buffer: []f32) -> Recall_Query_Vector {
	buffer[0], buffer[1] = 1, 0
	return {buffer[:2], "model"}
}

@(test)
recall_and_search_return_the_same_top_local_evidence :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	state := Task_Chain_Search_State{index = index}
	defer task_chain_search_index_close(&state.index)
	state.index.recall_ready = true
	testing.expect(t, task_chain_search_index_upsert(&state.index, {kind = "memory", id = "exact",
		title = "mirror", source_revision = 1, owner_user_id = "owner"}))
	testing.expect(t, task_chain_search_index_upsert(&state.index, {kind = "memory", id = "semantic",
		title = "reflection", source_revision = 2, owner_user_id = "owner"}))
	testing.expect(t, recall_index_set_model(&state.index, "model"))
	testing.expect(t, recall_test_store_vector(&state.index, 2, 2, 1, 0))
	params :: `{"query":"mirror","scopes":"memory"}`
	warming, _ := bridge_agent_recall_rpc_via("recall", params, "owner", &state, recall_test_fixed_query_vector)
	defer delete(warming)
	testing.expect(t, strings.contains(warming, "semantic_unavailable") && !strings.contains(warming, "reflection"),
		"initial or model-change backfill must not expose a partial semantic arm")
	// An already usable index keeps serving matching-revision vectors while
	// incremental work fills in missing or changed documents.
	state.index.vector_ready = true
	recall, ids := bridge_agent_recall_rpc_via("recall", params, "owner", &state, recall_test_fixed_query_vector)
	defer delete(recall)
	if testing.expect_value(t, len(ids), 2) {
		testing.expect_value(t, ids[0], "exact")
		testing.expect_value(t, ids[1], "semantic")
	}
	rvalue, rerr := json.parse_string(recall, allocator = context.temp_allocator)
	response := rvalue.(json.Object) or_else nil
	bundle := response["data"].(json.Object) or_else nil
	testing.expect(t, rerr == .None && bundle["mode"].(json.String) == "hybrid")
	search := bridge_agent_search_rpc_via("search", params, {}, "owner", &state, agent_search_test_relay, recall_test_fixed_query_vector)
	defer delete(search)
	value, err := json.parse_string(search, allocator = context.temp_allocator)
	if !testing.expect(t, err == .None) do return
	page := agent_search_test_group(value.(json.Object) or_else nil, "memory")
	if testing.expect_value(t, len(page), 2) {
		testing.expect_value(t, page[0].(json.Object)["id"].(json.String) or_else "", json.String("exact"))
		testing.expect_value(t, page[1].(json.Object)["id"].(json.String) or_else "", json.String("semantic"))
	}
}

@(test)
recall_batch_cannot_publish_replaced_or_armored_documents :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	testing.expect(t, recall_index_set_model(&index, "model"))
	doc := Task_Chain_Search_Document{kind = "memory", id = "only", title = "one", source_revision = 1}
	testing.expect(t, task_chain_search_index_upsert(&index, doc))
	batch: Recall_Embedding_Batch
	testing.expect(t, recall_index_next_batch(&index, &batch) && batch.count == 1 && batch.encoded == 1)
	doc.title, doc.source_revision = "two", 2
	testing.expect(t, task_chain_search_index_upsert(&index, doc))
	// Model inference finished after the feed replaced row 1. Its old
	// revision must not appear in vector search over the replacement.
	testing.expect(t, recall_test_store_vector(&index, batch.rows[0].rowid, batch.rows[0].revision, 1, 0))
	hits, ok := recall_index_arm(&index, "one", {}, 10, .Vector, {1, 0})
	defer task_chain_search_hits_destroy(hits)
	testing.expect(t, ok && len(hits) == 0)

	batch = {}
	testing.expect(t, recall_batch_push(&batch, 1, 2, "prefix vault:v1/not-authenticated"))
	testing.expect_value(t, batch.encoded, 0)
	testing.expect_value(t, batch.size, 0)
}

recall_test_scored :: proc(id, kind: string, score: f64, task_id := "") -> Recall_Scored_Hit {
	return {row = {hit = {id = id, kind = kind, task_id = task_id}, lexical = 1}, score = score}
}

@(test)
recall_lower_scored_topic_cannot_precede_higher_scored_task :: proc(t: ^testing.T) {
	now := time.unix(1700000000, 0)
	// The real-chain failure: a topic with one weak lexical match was listed
	// ahead of a task that both arms ranked first.
	topic := Task_Chain_Search_Hit{rowid = 1, id = "ktop_a:section:1", kind = "topic-section", score = 1}
	task := Task_Chain_Search_Hit{rowid = 2, id = "task_b", kind = "task", task_id = "task_b", score = 1}
	filler := [4]Task_Chain_Search_Hit{
		{rowid = 3, id = "c3", kind = "task-chain", score = 1}, {rowid = 4, id = "c4", kind = "task-chain", score = 1},
		{rowid = 5, id = "c5", kind = "task-chain", score = 1}, {rowid = 6, id = "c6", kind = "task-chain", score = 1},
	}
	lexical := []Task_Chain_Search_Hit{task, filler[0], filler[1], filler[2], filler[3], topic}
	semantic := []Task_Chain_Search_Hit{task}
	rows := recall_rank(nil, lexical, semantic, now, {})
	if !testing.expect_value(t, len(rows), 6) do return
	testing.expect_value(t, rows[0].row.hit.id, "task_b")
	for i in 1..<len(rows) do testing.expect(t, rows[i-1].score >= rows[i].score)
	topic_at := -1
	for r, i in rows do if r.row.hit.kind == "topic-section" do topic_at = i
	testing.expect_value(t, topic_at, 5)

	// Message-time hints keep their topic-first tier.
	hint := recall_rank(nil, lexical, semantic, now, {}, delivery = true)
	if testing.expect_value(t, len(hint), 6) do testing.expect_value(t, hint[0].row.hit.kind, "topic-section")
}

@(test)
recall_page_caps_topics_and_credits_comments_to_their_task :: proc(t: ^testing.T) {
	// Six strong topics cannot fill a ten-slot page: three stay, the rest
	// move to the next page ahead of weaker hits.
	rows := make([dynamic]Recall_Scored_Hit, context.temp_allocator)
	for i in 0..<6 do append(&rows, recall_test_scored(fmt.tprintf("ktop_%d:section:1", i), "topic-section", 0.9 - f64(i)*0.01))
	for i in 0..<12 do append(&rows, recall_test_scored(fmt.tprintf("task_%02d", i), "task", 0.5 - f64(i)*0.01))
	shaped := recall_shape_page(rows[:], 10)
	if !testing.expect_value(t, len(shaped), 18) do return
	count :: proc(page: []Recall_Scored_Hit) -> (n: int) {
		for r in page do if r.row.hit.kind == "topic-section" do n += 1
		return
	}
	testing.expect_value(t, count(shaped[:10]), 3)
	testing.expect_value(t, count(shaped[10:]), 3)
	testing.expect_value(t, shaped[0].row.hit.id, "ktop_0:section:1")
	testing.expect_value(t, shaped[3].row.hit.id, "task_00")
	// The deferred topics lead the next page, still in score order.
	testing.expect_value(t, shaped[10].row.hit.id, "ktop_3:section:1")
	testing.expect_value(t, shaped[12].row.hit.id, "ktop_5:section:1")
	seen := make(map[string]bool, context.temp_allocator)
	for r in shaped {
		testing.expect(t, !seen[r.row.hit.id])
		seen[r.row.hit.id] = true
	}

	// With nothing else left, overflow topics still fill the page.
	only := make([dynamic]Recall_Scored_Hit, context.temp_allocator)
	for i in 0..<5 do append(&only, recall_test_scored(fmt.tprintf("ktop_%d:section:1", i), "topic-section", 0.9 - f64(i)*0.01))
	testing.expect_value(t, len(recall_shape_page(only[:], 10)), 5)

	// A comment credits its candidate parent task and gives up its slot;
	// without a parent candidate only the best comment per task stays.
	mixed := []Recall_Scored_Hit{
		recall_test_scored("cmt_1", "comment", 0.8, task_id = "task_low"),
		recall_test_scored("task_mid", "task", 0.6, task_id = "task_mid"),
		recall_test_scored("cmt_2", "comment", 0.5, task_id = "task_orphan"),
		recall_test_scored("cmt_3", "comment", 0.4, task_id = "task_orphan"),
		recall_test_scored("task_low", "task", 0.2, task_id = "task_low"),
	}
	listed := recall_shape_page(mixed, 10)
	testing.expect_value(t, len(listed), 5)
	collapsed := recall_shape_page(mixed, 10, collapse_comments = true)
	if !testing.expect_value(t, len(collapsed), 3) do return
	testing.expect_value(t, collapsed[0].row.hit.id, "task_low")
	testing.expect_value(t, collapsed[0].score, 0.8)
	testing.expect_value(t, collapsed[1].row.hit.id, "task_mid")
	testing.expect_value(t, collapsed[2].row.hit.id, "cmt_2")

	// An exact-tier comment (citation or copied phrase) is never folded,
	// even when its parent task is a candidate, and keeps the exact tier.
	exact_comment := recall_test_scored("cmt_exact", "comment", 0.1, task_id = "task_parent")
	exact_comment.row.exact = 1
	exact_comment.row.hit.score = 3
	cited := []Recall_Scored_Hit{
		exact_comment,
		recall_test_scored("task_parent", "task", 0.7, task_id = "task_parent"),
		recall_test_scored("cmt_sibling", "comment", 0.6, task_id = "task_parent"),
		recall_test_scored("task_other", "task", 0.5, task_id = "task_other"),
	}
	kept := recall_shape_page(cited, 10, collapse_comments = true)
	if !testing.expect_value(t, len(kept), 3) do return
	testing.expect_value(t, kept[0].row.hit.id, "cmt_exact")
	testing.expect_value(t, kept[1].row.hit.id, "task_parent")
	testing.expect_value(t, kept[1].score, 0.7)
	testing.expect_value(t, kept[2].row.hit.id, "task_other")
}

@(test)
recall_search_topic_cap_follows_the_client_page :: proc(t: ^testing.T) {
	// agent.search over-fetches limit+1 to probe for more, so it shapes with
	// page = limit. Reviewer scenario: 8 strong tasks, 10 topics, weaker tasks.
	scenario :: proc() -> []Recall_Scored_Hit {
		rows := make([dynamic]Recall_Scored_Hit, context.temp_allocator)
		for i in 0..<8 do append(&rows, recall_test_scored(fmt.tprintf("task_a%d", i), "task", 0.9 - f64(i)*0.01))
		for i in 0..<10 do append(&rows, recall_test_scored(fmt.tprintf("ktop_%d:section:1", i), "topic-section", 0.7 - f64(i)*0.01))
		for i in 0..<20 do append(&rows, recall_test_scored(fmt.tprintf("task_z%02d", i), "task", 0.5 - f64(i)*0.01))
		return rows[:]
	}
	worst_page :: proc(shaped: []Recall_Scored_Hit, limit: int) -> (worst: int) {
		for lo := 0; lo < len(shaped); lo += limit {
			n := 0
			for r in shaped[lo:min(lo+limit, len(shaped))] do if r.row.hit.kind == "topic-section" do n += 1
			worst = max(worst, n)
		}
		return
	}
	limit := 10
	// Shaping on the over-fetch size misaligns the cap with the client's pages.
	testing.expect(t, worst_page(recall_shape_page(scenario(), limit + 1), limit) > recall_topic_page_cap(limit))
	shaped := recall_shape_page(scenario(), limit)
	testing.expect_value(t, worst_page(shaped, limit), recall_topic_page_cap(limit))
	testing.expect_value(t, len(shaped), 38)
	testing.expect_value(t, shaped[8].row.hit.kind, "topic-section")
	testing.expect_value(t, shaped[10].row.hit.kind, "topic-section")

	// End to end through the index: search-style paging never repeats a hit.
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	for i in 0..<25 {
		if !testing.expect(t, task_chain_search_index_upsert(&index, {kind = "task", id = fmt.tprintf("task_%02d", i),
			owner_user_id = "owner", title = "lantern", source_revision = i64(i+1)})) { return }
	}
	seen := make(map[string]bool, context.temp_allocator)
	for offset := 0; offset < 30; offset += limit {
		hits, ok := recall_hybrid_query(&index, "lantern", {owner = "owner", offset = offset}, limit + 1, {}, time.unix(1700000000, 0), {}, page = limit)
		if !testing.expect(t, ok) { task_chain_search_hits_destroy(hits); return }
		for h in hits[:min(limit, len(hits))] {
			testing.expect(t, !seen[h.id])
			seen[strings.clone(h.id, context.temp_allocator)] = true
		}
		task_chain_search_hits_destroy(hits)
	}
	testing.expect_value(t, len(seen), 25)
}
