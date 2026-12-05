package main

import "core:c"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// Delivery cannot wait for an embedding worker. One high-ranked lexical
// match can suffice, but RRF rank alone cannot distinguish a strong match
// from the best result for a stray term in an OR query.
RECALL_DELIVERY_MIN_SCORE :: 0.014
RECALL_DELIVERY_MIN_BM25 :: 2.0
RECALL_DELIVERY_RELATIVE_BM25 :: 0.45
RECALL_DELIVERY_ARM_DEPTH :: 48

Recall_Delivery_Source :: enum { Evidence, Topic, Memory }

recall_delivery_source :: proc(kind: string) -> Recall_Delivery_Source {
	switch kind {
	case "topic-section": return .Topic
	case "memory": return .Memory
	}
	return .Evidence
}

// A copied citation should not need its ID to appear in indexed prose.
// Identify the indexed (kind, id) key without putting input into SQL.
recall_delivery_citation_key :: proc(query: string) -> (kind, id: string) {
	if len(query) > 128 do return
	for ch in query {
		if !(ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '_' || ch == ':' || ch == '-') do return
	}
	parts := strings.split(query, ":", context.temp_allocator)
	switch {
	case len(parts) == 3 && strings.has_prefix(parts[0], "ktop_") && parts[1] == "section":
		return "topic-section", parts[0]
	case len(parts) == 1 && strings.has_prefix(query, "msg_"):
		return "message", query
	case len(parts) == 1 && strings.has_prefix(query, "mem_"):
		return "memory", query
	case len(parts) == 1 && strings.has_prefix(query, "task_"):
		return "task", query
	case len(parts) == 4 && strings.has_prefix(parts[0], "task_"):
		if parts[2] == "handoff" || parts[2] == "decision" || parts[2] == "dead_end" do return parts[2], parts[0]
	}
	return
}

// Long briefs otherwise expand up to 64 prefix terms, including common
// words. Delivery uses a smaller, distinct-token, whole-term query with
// FTS's normal stemming. Explicit Search and Recall keep prefix behavior.
recall_delivery_match :: proc(query: string) -> string {
	ta := context.temp_allocator
	parts := strings.fields(query, ta)
	seen := make(map[string]bool, ta)
	b := strings.builder_make(ta)
	stop :: "|a|an|and|are|as|at|be|been|but|by|can|could|did|do|does|for|from|go|had|has|have|how|i|if|in|is|it|its|just|me|my|not|of|on|or|our|please|so|than|that|the|them|then|there|these|they|this|to|us|use|was|we|were|what|when|where|which|who|why|will|with|would|you|your|ahead|thanks|thank|yes|"
	for part in parts {
		term := strings.to_lower(strings.trim(part, `.,:;!?()[]{}<>/\"'`), ta)
		if len(term) < 2 || seen[term] || strings.contains(stop, fmt.tprintf("|%s|", term)) do continue
		seen[term] = true
		if len(b.buf) > 0 do strings.write_string(&b, " OR ")
		strings.write_byte(&b, '"')
		for ch in term {
			if ch == '"' do strings.write_byte(&b, '"')
			strings.write_rune(&b, ch)
		}
		strings.write_byte(&b, '"')
		if len(seen) == 18 do break
	}
	return strings.to_string(b)
}

// Exact-title and phrase boosts are only calculated over the bounded
// lexical shortlist. An unrestricted substring scan can use the whole
// delivery budget before BM25 even runs.
recall_delivery_exact :: proc(query: string, lexical: []Task_Chain_Search_Hit) -> []Task_Chain_Search_Hit {
	if len(query) > 96 do return nil
	ta := context.temp_allocator
	lower := strings.to_lower(query, ta)
	exact := make([dynamic]Task_Chain_Search_Hit, 0, len(lexical), ta)
	for hit in lexical {
		candidate := hit
		switch {
		case hit.id == query: candidate.score = 3
		case strings.equal_fold(hit.title, query): candidate.score = 2
		case strings.contains(strings.to_lower(hit.title, ta), lower),
		     strings.contains(strings.to_lower(hit.description_snippet, ta), lower): candidate.score = 1
		case: continue
		}
		append(&exact, candidate)
	}
	slice.sort_by(exact[:], proc(a, b: Task_Chain_Search_Hit) -> bool {
		if a.score != b.score do return a.score > b.score
		if a.updated_at != b.updated_at do return a.updated_at > b.updated_at
		if a.kind != b.kind do return a.kind < b.kind
		return a.id < b.id
	})
	return exact[:]
}

Recall_Delivery_Status :: enum {
	Ready, Disabled, No_Owner, Invalid_Query, Missing_Scope, Busy, Cold,
	Vault_Locked, Stale, Deadline, Query_Error, Fenced, Key_Unavailable,
	Unseal_Failed, No_Space, Encode_Failed, Queue_Failed,
}

Recall_Delivery_Trace :: struct {
	status: Recall_Delivery_Status,
	candidates, attached, score, duplicate, limit, scope, prose, bytes: int,
}

recall_delivery_log :: proc(surface: string, trace: Recall_Delivery_Trace) {
	if !recall_timing_enabled() do return
	fmt.eprintfln("recall_delivery surface=%s candidates=%d attached=%d status=%d drop_score=%d drop_duplicate=%d drop_limit=%d drop_scope=%d drop_prose=%d drop_bytes=%d",
		surface, trace.candidates, trace.attached, int(trace.status), trace.score,
		trace.duplicate, trace.limit, trace.scope, trace.prose, trace.bytes)
}

recall_delivery_expired :: proc "c" (arg: rawptr) -> c.int {
	return 1 if time.tick_diff((^time.Tick)(arg)^, time.tick_now()) >= 0 else 0
}

recall_delivery_deadline_passed :: proc(deadline: time.Tick) -> bool {
	return time.tick_diff(deadline, time.tick_now()) >= 0
}

recall_delivery_pause :: proc(_: ^Task_Chain_Search_State, delay: time.Duration) {
	time.sleep(delay)
}

// Exclusive access is required for a connection-local SQLite progress
// handler. Never wait under the lock for readiness, the model or the Hub.
recall_delivery_lock :: proc(state: ^Task_Chain_Search_State, deadline: time.Tick,
	pause: proc(^Task_Chain_Search_State, time.Duration) = recall_delivery_pause) -> Recall_Delivery_Status {
	status := Recall_Delivery_Status.Deadline
	for !recall_delivery_deadline_passed(deadline) {
		if sync.rw_mutex_try_lock(&state.mutex) {
			if state.vault_locked {
				sync.rw_mutex_unlock(&state.mutex)
				return .Vault_Locked
			}
			if state.stale {
				sync.rw_mutex_unlock(&state.mutex)
				return .Stale
			}
			if state.index.db != nil && state.index.recall_ready do return .Ready
			sync.rw_mutex_unlock(&state.mutex)
			status = .Cold
		} else {
			status = .Busy
		}
		pause(state, min(time.Millisecond, max(0, time.tick_diff(time.tick_now(), deadline))))
	}
	return status
}
