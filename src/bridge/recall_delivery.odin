package main

import "core:c"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// Delivery uses bounded lexical evidence. Message hints may also use an
// already warm model, but ranks alone cannot distinguish a strong match
// from the best result for an incidental term.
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

// Function words never carry recall evidence. As OR'd prefix terms they
// expand to unrelated tokens ("to"* matches "today") and flood the bounded
// lexical shortlist that rank fusion then scores by position.
RECALL_MATCH_STOPWORDS :: "|a|an|and|are|as|at|be|been|but|by|can|could|did|do|does|for|from|go|had|has|have|how|i|if|in|is|it|its|just|me|my|not|of|on|or|our|please|so|than|that|the|them|then|there|these|they|this|to|us|use|was|we|were|what|when|where|which|who|why|will|with|would|you|your|ahead|thanks|thank|yes|"

// Builds an OR of distinct lowercased terms. Terms at least prefix_min
// bytes long become FTS prefix terms; prefix_min 0 keeps every term whole.
// With skip_stop, stopwords and one-character terms are dropped.
recall_match_build :: proc(query: string, max_terms, prefix_min: int, skip_stop: bool) -> string {
	ta := context.temp_allocator
	parts := strings.fields(query, ta)
	seen := make(map[string]bool, ta)
	b := strings.builder_make(ta)
	for part in parts {
		term := strings.to_lower(strings.trim(part, `.,:;!?()[]{}<>/\"'`), ta)
		if term == "" || seen[term] do continue
		if skip_stop && (len(term) < 2 || strings.contains(RECALL_MATCH_STOPWORDS, fmt.tprintf("|%s|", term))) do continue
		seen[term] = true
		if len(b.buf) > 0 do strings.write_string(&b, " OR ")
		strings.write_byte(&b, '"')
		for ch in term {
			if ch == '"' do strings.write_byte(&b, '"')
			strings.write_rune(&b, ch)
		}
		strings.write_byte(&b, '"')
		if prefix_min > 0 && len(term) >= prefix_min do strings.write_byte(&b, '*')
		if len(seen) == max_terms do break
	}
	return strings.to_string(b)
}

// Long briefs otherwise expand up to 64 prefix terms, including common
// words. Delivery uses a smaller, distinct-token, whole-term query with
// FTS's normal stemming. Interactive Search keeps prefix behavior.
recall_delivery_match :: proc(query: string) -> string {
	return recall_match_build(query, 18, 0, true)
}

RECALL_SENTENCE_MAX_TERMS :: 32
RECALL_SENTENCE_PREFIX_MIN :: 4

// Explicit recall and brief-driven selection take whole sentences, not
// keystrokes: drop stopwords and keep prefix expansion only for words long
// enough to be specific. A query made only of stopwords still matches those
// words whole, so it is never silently empty.
recall_sentence_match :: proc(query: string) -> string {
	match := recall_match_build(query, RECALL_SENTENCE_MAX_TERMS, RECALL_SENTENCE_PREFIX_MIN, true)
	if match == "" do match = recall_match_build(query, RECALL_SENTENCE_MAX_TERMS, 0, false)
	return match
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
	Too_Short, // message recall only: not substantive enough to look up
}

Recall_Delivery_Trace :: struct {
	status: Recall_Delivery_Status,
	candidates, attached, score, duplicate, limit, scope, prose, bytes: int,
	elapsed: time.Duration, // selection wall time, including lock wait and embedding
}

recall_delivery_log :: proc(surface: string, trace: Recall_Delivery_Trace) {
	if !recall_timing_enabled() do return
	fmt.eprintfln("recall_delivery surface=%s candidates=%d attached=%d status=%d drop_score=%d drop_duplicate=%d drop_limit=%d drop_scope=%d drop_prose=%d drop_bytes=%d elapsed_ms=%d",
		surface, trace.candidates, trace.attached, int(trace.status), trace.score,
		trace.duplicate, trace.limit, trace.scope, trace.prose, trace.bytes, i64(trace.elapsed)/i64(time.Millisecond))
}

// One handler per connection, one deadline per calling thread. SQLite
// serializes calls internally, but readers can interleave statements and
// cannot replace one another's progress callback or deadline.
@(thread_local) recall_delivery_deadline: time.Tick

recall_delivery_expired :: proc "c" (_: rawptr) -> c.int {
	return 1 if recall_delivery_deadline._nsec != 0 && time.tick_diff(recall_delivery_deadline, time.tick_now()) >= 0 else 0
}

recall_delivery_deadline_passed :: proc(deadline: time.Tick) -> bool {
	return time.tick_diff(deadline, time.tick_now()) >= 0
}

recall_delivery_pause :: proc(_: ^Task_Chain_Search_State, delay: time.Duration) {
	time.sleep(delay)
}

// A read-only selector can wait briefly for a refresh, but never waits
// under the shared lock for readiness, the model or the Hub.
recall_delivery_lock :: proc(state: ^Task_Chain_Search_State, deadline: time.Tick,
	pause: proc(^Task_Chain_Search_State, time.Duration) = recall_delivery_pause) -> Recall_Delivery_Status {
	status := Recall_Delivery_Status.Deadline
	for !recall_delivery_deadline_passed(deadline) {
		if sync.rw_mutex_try_shared_lock(&state.mutex) {
			if state.vault_locked {
				sync.rw_mutex_shared_unlock(&state.mutex)
				return .Vault_Locked
			}
			if state.stale {
				sync.rw_mutex_shared_unlock(&state.mutex)
				return .Stale
			}
			if state.index.db != nil && state.index.recall_ready do return .Ready
			sync.rw_mutex_shared_unlock(&state.mutex)
			status = .Cold
		} else {
			status = .Busy
		}
		pause(state, min(time.Millisecond, max(0, time.tick_diff(time.tick_now(), deadline))))
	}
	return status
}

// Production task, memory and topic identifiers come from platform.time_id_generate.
// A few message producers deliberately use a SHA-256 key instead. Validate the
// exact public citation shape, not merely a lookalike prefix.
recall_delivery_typed_id :: proc(id, prefix: string, size := 16) -> bool {
	if len(id) != len(prefix)+size || !strings.has_prefix(id, prefix) do return false
	for c in id[len(prefix):] {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return false
	}
	return true
}

recall_delivery_decimal :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 19 do return false
	for c in s do if c < '0' || c > '9' do return false
	return true
}

recall_delivery_valid_hit :: proc(hit: Task_Chain_Search_Hit) -> bool {
	id := hit.id
	switch hit.kind {
	case "task": return recall_delivery_typed_id(id, "task_")
	case "memory": return recall_delivery_typed_id(id, "mem_")
	case "comment": return recall_delivery_typed_id(id, "cmt_") && recall_delivery_typed_id(hit.task_id, "task_")
	case "message":
		return recall_delivery_typed_id(id, "msg_") ||
		       recall_delivery_typed_id(id, "msg_channel_", 64) ||
		       recall_delivery_typed_id(id, "msg_pctx_", 64) ||
		       recall_delivery_typed_id(id, "msg_", 64)
	case "topic-section":
		at := strings.index(id, ":section:")
		return at > 0 && recall_delivery_typed_id(id[:at], "ktop_") && recall_delivery_decimal(id[at+len(":section:"):])
	case "decision", "dead_end", "handoff", "hiccup":
		parts := strings.split(id, ":", context.temp_allocator)
		if len(parts) != 4 || !recall_delivery_typed_id(parts[0], "task_") do return false
		if hit.kind == "hiccup" {
			if (parts[1] != "event" && parts[1] != "scope") || !recall_delivery_decimal(parts[2]) || parts[3] == "" do return false
			for c in parts[3] do if !(c >= 'a' && c <= 'z' || c == '_') do return false
			return true
		}
		return recall_delivery_decimal(parts[1]) && parts[2] == hit.kind && recall_delivery_decimal(parts[3])
	}
	return false
}

// Quoted browser context is appended as structured JSON to the sealed
// body. It remains available in normal chat, but its metadata and selected
// quotes are not evidence of what the user is asking us to recall now.
recall_delivery_message_text :: proc(text: string) -> string {
	marker :: "\n\nQuoted context (source material):\n"
	if at := strings.index(text, marker); at >= 0 do return strings.trim_space(text[:at])
	return text
}

recall_delivery_terms :: proc(text: string) -> map[string]bool {
	terms := prompt_recall_dead_tokens(text)
	// Conversational filler ("lets", "also", "please") is never evidence; a
	// short question would otherwise need it to match. Project-wide nouns such
	// as bridge/build/live stay listed: they occur in most records here.
	stop :: "|about|after|again|agent|agents|also|approved|before|being|both|branch|bridge|build|change|check|commit|context|could|done|each|first|from|head|have|here|into|just|lets|live|make|more|need|next|only|other|over|page|plan|please|quick|same|show|should|some|task|tasks|test|tests|than|thanks|that|their|them|then|there|these|they|thing|this|through|time|using|user|users|want|were|what|when|where|which|will|with|work|would|your|"
	acronyms :: "|acp|fts|nas|png|pty|rpc|ssh|tag|tls|vcs|wal|"
	for term in terms {
		key := fmt.tprintf("|%s|", term)
		if (len(term) < 4 && !strings.contains(acronyms, key)) || strings.contains(stop, key) do terms[term] = false
	}
	return terms
}

recall_delivery_focus_terms :: proc(title: string) -> map[string]bool {
	terms := recall_delivery_terms(title)
	// An exact git operation is not evidence for the feature being operated on.
	procedural :: "|integrate|integration|main|merge|merged|onto|origin|push|"
	for term in terms {
		if strings.contains(procedural, fmt.tprintf("|%s|", term)) do terms[term] = false
	}
	return terms
}

recall_delivery_evidence :: proc(row: Recall_Ranked_Hit, query_terms, focus_terms: map[string]bool, min_terms, min_focus: int, lexical_peak: f64, citation: bool) -> bool {
	if !recall_delivery_valid_hit(row.hit) do return false
	if citation do return row.exact != 0
	title := recall_delivery_terms(row.hit.title)
	excerpt_text := row.hit.description_snippet
	if row.hit.kind == "message" do excerpt_text = recall_delivery_message_text(excerpt_text)
	excerpt := recall_delivery_terms(excerpt_text)
	focused := 0
	for f, useful in focus_terms {
		if useful && (title[f] || excerpt[f]) do focused += 1
	}
	if focused < min_focus do return false
	matches := 0
	for q, useful in query_terms {
		if useful && (title[q] || excerpt[q]) do matches += 1
	}
	lexical := row.lexical_score >= max(RECALL_DELIVERY_MIN_BM25, lexical_peak*RECALL_DELIVERY_RELATIVE_BM25)
	// Rank fusion and recency are not relevance signals. Require multiple distinct
	// terms, with stronger evidence for a multi-clue query, or agreement from
	// the warm model in addition to a lexical match.
	return (matches >= min_terms && (lexical || row.exact != 0)) ||
	       (matches >= 2 && lexical && row.semantic_score >= 0.80)
}
