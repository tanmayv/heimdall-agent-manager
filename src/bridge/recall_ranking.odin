package main

import "base:runtime"
import "core:c"
import "core:crypto"
import "core:mem"
import "core:math"
import "core:slice"
import "core:strings"
import "core:time"

// The reciprocal-rank arms compare positions, not unlike score scales.
// Stable identity, recency and budgeted output are adapted from Synap Core
// retrieval_manager.py and scope_closeness.py (9eb5159).
RECALL_ARM_DEPTH :: 256
RECALL_RRF_K :: 60.0

Recall_Query_Vector :: struct {
	values: []f32,
	fingerprint: string,
}

Recall_Closeness :: struct {
	project, chain, task: string,
}

Recall_Ranked_Hit :: struct {
	hit: Task_Chain_Search_Hit,
	exact, lexical, semantic: int,
	lexical_score, semantic_score: f64,
}

recall_bind_vector :: proc(stmt: Task_Chain_Search_Stmt, col: int, vector: []f32) -> bool {
	return sqlite3_bind_blob(stmt, c.int(col), raw_data(vector), c.int(len(vector) * size_of(f32)), TASK_CHAIN_SEARCH_SQLITE_TRANSIENT) == TASK_CHAIN_SEARCH_SQLITE_OK
}

// SQLite does not promise float32 alignment. Copy each BLOB once into
// aligned storage, then accumulate in the original order and precision.
recall_sql_cosine :: proc "c" (ctx: rawptr, argc: c.int, argv: [^]rawptr) {
	n := int(sqlite3_value_bytes(argv[0]))
	ap := sqlite3_value_blob(argv[0])
	bp := sqlite3_value_blob(argv[1])
	if n <= 0 || n > 4096 || n % 4 != 0 || n != int(sqlite3_value_bytes(argv[1])) || ap == nil || bp == nil {
		sqlite3_result_double(ctx, -2)
		return
	}
	a: [1024]f32 = ---
	b: [1024]f32 = ---
	mem.copy(&a, ap, n)
	mem.copy(&b, bp, n)
	defer {
		crypto.zero_explicit(&a, n)
		crypto.zero_explicit(&b, n)
	}
	ab, aa, bb: f64
	for i in 0..<n/size_of(f32) {
		x, y := f64(a[i]), f64(b[i])
		ab += x*y
		aa += x*x
		bb += y*y
	}
	result := -2.0
	if aa > 0 && bb > 0 {
		d := ab / math.sqrt(aa * bb)
		if d >= -1.000001 && d <= 1.000001 do result = clamp(d, -1.0, 1.0)
	}
	sqlite3_result_double(ctx, c.double(result))
}

recall_rrf :: proc(rank: int) -> f64 {
	return 1.0 / (RECALL_RRF_K + f64(rank)) if rank > 0 else 0
}

recall_rank_score :: proc(row: Recall_Ranked_Hit, now: time.Time, scope: Recall_Closeness) -> f64 {
	h := row.hit
	// Keep metadata boosts bounded so they refine relevance, not replace it.
	recency, kind, close: f64
	stamp, consumed := time.rfc3339_to_time_utc(h.updated_at)
	if consumed > 0 && consumed == len(h.updated_at) {
		days := max(0.0, f64(time.diff(stamp, now)) / f64(24 * time.Hour))
		recency = 0.08 / (1.0 + days / 30.0)
	}
	switch h.kind {
	case "decision", "dead_end": kind = 0.06
	case "task", "memory": kind = 0.04
	}
	if scope.task != "" && h.task_id == scope.task do close = 0.10
	else if scope.chain != "" && h.chain_id == scope.chain do close = 0.07
	else if scope.project != "" && h.project_id == scope.project do close = 0.04
	return (recall_rrf(row.lexical) + recall_rrf(row.semantic) + recall_rrf(row.exact)) * (1.0 + recency + kind + close)
}

Recall_Scored_Hit :: struct {
	row: Recall_Ranked_Hit,
	score: f64,
}

recall_order_less :: proc(a, b: Recall_Scored_Hit) -> bool {
	ax, bx := a.row.exact != 0, b.row.exact != 0
	// An exact copied citation is authoritative, even over a matching topic.
	ai, bi := ax && a.row.hit.score == 3, bx && b.row.hit.score == 3
	if ai != bi do return ai
	// Text-matching topics answer questions directly. Vector-only topics
	// stay in the normal ranker and cannot swamp phrase or title matches.
	at := a.row.hit.kind == "topic-section" && (ax || a.row.lexical != 0)
	bt := b.row.hit.kind == "topic-section" && (bx || b.row.lexical != 0)
	if at != bt do return at
	if ax != bx do return ax
	if ax && a.row.hit.score != b.row.hit.score do return a.row.hit.score > b.row.hit.score
	// At the same match tier keep explicit evidence ahead of derived hiccups.
	ah, bh := a.row.hit.kind == "hiccup", b.row.hit.kind == "hiccup"
	if ah != bh do return !ah
	if a.score != b.score do return a.score > b.score
	if a.row.hit.id != b.row.hit.id do return strings.compare(a.row.hit.id, b.row.hit.id) < 0
	return strings.compare(a.row.hit.kind, b.row.hit.kind) < 0
}

// Borrow the best presentation of a row (exact, then lexical, then semantic).
// The caller owns the arm slices until it has serialized or taken its page.
recall_rank :: proc(exact, lexical, semantic: []Task_Chain_Search_Hit,
	now: time.Time, scope: Recall_Closeness) -> []Recall_Scored_Hit {
	ta := context.temp_allocator
	rows := make([dynamic]Recall_Scored_Hit, 0, len(exact)+len(lexical)+len(semantic), ta)
	positions := make(map[i64]int, cap(rows), ta)
	for hits, arm in ([?][]Task_Chain_Search_Hit{exact, lexical, semantic}) {
		for hit, i in hits {
			if arm == 2 && hit.score <= 0 do continue
			at, exists := positions[hit.rowid]
			if !exists {
				at = len(rows)
				positions[hit.rowid] = at
				append(&rows, Recall_Scored_Hit{row = {hit = hit}})
			}
			switch arm {
			case 0: rows[at].row.exact = i+1
			case 1:
				rows[at].row.lexical = i+1
				rows[at].row.lexical_score = hit.score
			case 2: rows[at].row.semantic, rows[at].row.semantic_score = i+1, hit.score
			}
		}
	}
	for &row in rows do row.score = recall_rank_score(row.row, now, scope)
	slice.sort_by(rows[:], recall_order_less)
	return rows[:]
}

recall_hybrid_query :: proc(index: ^Task_Chain_Search_Index, query: string, filter: Task_Chain_Search_Filter,
	limit: int, vector: Recall_Query_Vector, now: time.Time, scope: Recall_Closeness,
	min_score: f64 = 0, excluded_ids: map[string]struct{} = nil, timing: ^Recall_Timing = nil,
	delivery: ^Recall_Delivery_Trace = nil, focus := "") -> ([]Task_Chain_Search_Hit, bool) {
	arm_filter := filter
	arm_filter.offset = 0
	depth := RECALL_ARM_DEPTH
	match: string
	citation: bool
	if delivery != nil {
		kind, _ := recall_delivery_citation_key(query)
		citation = kind != ""
		if !citation {
			match = recall_delivery_match(query)
			if match == "" do return nil, true
		}
		depth = RECALL_DELIVERY_ARM_DEPTH
	}
	exact: []Task_Chain_Search_Hit
	defer if delivery == nil || citation do task_chain_search_hits_destroy(exact)
	if delivery == nil || citation {
		exact_start := recall_timing_start(timing)
		exact_ok: bool
		exact, exact_ok = recall_index_arm(index, query, arm_filter, 1 if citation else depth, .Citation if citation else .Exact)
		if timing != nil do timing.exact = time.tick_since(exact_start)
		if !exact_ok do return nil, false
	}
	bm25_start := recall_timing_start(timing)
	lexical: []Task_Chain_Search_Hit
	defer task_chain_search_hits_destroy(lexical)
	if !citation {
		lexical_ok: bool
		lexical, lexical_ok = recall_index_arm(index, query, arm_filter, depth, .Lexical, delivery_match=match)
		if timing != nil do timing.bm25 = time.tick_since(bm25_start)
		if !lexical_ok do return nil, false
	}
	bm25_peaks: [Recall_Delivery_Source]f64
	if delivery != nil && !citation {
		exact = recall_delivery_exact(query, lexical)
		// For a multi-clue brief, weak incidental terms should not fill the
		// block just because results with stronger evidence already ranked.
		for hit in lexical {
			if !recall_delivery_valid_hit(hit) do continue
			source := recall_delivery_source(hit.kind)
			bm25_peaks[source] = max(bm25_peaks[source], hit.score)
		}
	}
	semantic: []Task_Chain_Search_Hit
	if vector.fingerprint != "" && vector.fingerprint == index.vector_fingerprint {
		ok: bool
		vector_start := recall_timing_start(timing)
		semantic, ok = recall_index_arm(index, query, arm_filter, RECALL_ARM_DEPTH, .Vector, vector.values)
		if timing != nil do timing.vector = time.tick_since(vector_start)
		if !ok do return nil, false
	}
	defer task_chain_search_hits_destroy(semantic)
	fusion_start := recall_timing_start(timing)
	defer if timing != nil do timing.fusion = time.tick_since(fusion_start)
	ranked := recall_rank(exact, lexical, semantic, now, scope)
	if delivery != nil do delivery.candidates = len(ranked)
	if min_score != 0 || excluded_ids != nil || delivery != nil {
		// Select before paging so prior hints don't consume the small message-time
		// window. Rank tiers can precede score, so a low score does not end the scan.
		n := 0
		query_terms, focus_terms: map[string]bool
		terms, focused := 0, 0
		if delivery != nil && !citation {
			query_terms = recall_delivery_terms(query)
			for _, useful in query_terms do if useful do terms += 1
			if focus != "" {
				focus_terms = recall_delivery_focus_terms(focus)
				for _, useful in focus_terms do if useful do focused += 1
			}
		}
		min_terms := clamp(terms, 2, 3)
		for r in ranked {
			if r.score <= min_score {
				if delivery != nil do delivery.score += 1
				continue
			}
			if delivery != nil && !recall_delivery_evidence(r.row, query_terms, focus_terms, min_terms, min(2,focused), bm25_peaks[recall_delivery_source(r.row.hit.kind)], citation) {
				if delivery != nil do delivery.score += 1
				continue
			}
			if r.row.hit.id in excluded_ids {
				if delivery != nil do delivery.duplicate += 1
				continue
			}
			ranked[n] = r
			n += 1
		}
		ranked = ranked[:n]
	}
	lo := clamp(filter.offset, 0, len(ranked))
	if delivery != nil do delivery.limit = max(0, len(ranked)-lo-limit)
	out := make([]Task_Chain_Search_Hit, min(limit, len(ranked)-lo), runtime.default_allocator())
	for &dst, i in out {
		r := ranked[lo+i]
		dst = r.row.hit
		dst.score = r.score
		for field in ([?]^string{&dst.kind, &dst.id, &dst.task_id, &dst.chain_id, &dst.project_id,
			&dst.status, &dst.updated_at, &dst.title, &dst.description_snippet}) {
			field^ = strings.clone(field^, runtime.default_allocator())
		}
	}
	return out, true
}
