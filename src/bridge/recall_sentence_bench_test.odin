package main

import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// Explicit opt-in before/after check for sentence-mode recall queries:
// -define:HEIMDALL_RECALL_SENTENCE_BENCH=<rows>. Synthetic in-memory index
// (no model, no Bridge profile, nothing written to disk) whose prose mixes
// function words with content words that share their prefixes ("to" ->
// "today", "not" -> "noticing"), as real handoffs do. Reports lexical+exact
// latency and top-3/top-10 noise: hits sharing no content word with the query.
RECALL_SENTENCE_BENCH_ROWS :: #config(HEIMDALL_RECALL_SENTENCE_BENCH, 0)

when RECALL_SENTENCE_BENCH_ROWS > 0 {
	@(test)
	recall_sentence_query_latency_and_noise_before_after :: proc(t: ^testing.T) {
		r := rand.create(7)
		context.random_generator = rand.default_random_generator(&r)
		stop := []string{"to", "the", "and", "not", "is", "for", "of", "in", "it", "on", "a", "with"}
		lookalike := []string{"today", "token", "total", "tooling", "theme", "android", "another", "noticing", "notes", "island", "format", "office", "item", "only"}
		content := make([]string, 2000, context.temp_allocator)
		for &w, i in content do w = fmt.tprintf("c%dq%c", i, 'a' + rune(i % 26))
		pick :: proc(content, stop, lookalike: []string, n: int) -> string {
			b := strings.builder_make(context.temp_allocator)
			for i in 0..<n {
				if i > 0 do strings.write_byte(&b, ' ')
				x := rand.float64()
				switch {
				case x < 0.40: strings.write_string(&b, stop[rand.int_max(len(stop))])
				case x < 0.55: strings.write_string(&b, lookalike[rand.int_max(len(lookalike))])
				case:
					// Zipf-like skew so some content words are common, as in real briefs.
					k := int(f64(len(content)) * rand.float64() * rand.float64() * rand.float64())
					strings.write_string(&b, content[k])
				}
			}
			return strings.to_string(b)
		}
		index, opened := task_chain_search_index_open()
		if !testing.expect(t, opened) do return
		defer task_chain_search_index_close(&index)
		if !testing.expect(t, task_chain_search_exec(&index, "BEGIN")) do return
		for i in 0..<RECALL_SENTENCE_BENCH_ROWS {
			if !testing.expect(t, task_chain_search_index_upsert(&index, {
				kind = "task", id = fmt.tprintf("task_%016x", i), task_id = fmt.tprintf("task_%016x", i),
				chain_id = fmt.tprintf("chain_%d", i / 40), owner_user_id = "owner",
				title = pick(content, stop, lookalike, 10), description = pick(content, stop, lookalike, 60),
				updated_at = "2026-11-12T00:00:00Z", source_revision = i64(i+1),
			})) { return }
		}
		if !testing.expect(t, task_chain_search_exec(&index, "COMMIT")) do return

		// Sentence queries: 3 content words wrapped in function words.
		queries := make([]string, 20, context.temp_allocator)
		for &q in queries {
			q = fmt.tprintf("how to %s the %s and not %s for it",
				content[rand.int_max(400)], content[rand.int_max(400)], content[rand.int_max(400)])
		}
		content_words :: proc(q: string, stop: []string) -> [dynamic]string {
			out := make([dynamic]string, context.temp_allocator)
			for w in strings.fields(q, context.temp_allocator) do if !slice.contains(stop, w) && w != "how" do append(&out, w)
			return out
		}
		now := time.unix(1700000000, 0)
		for sentence in ([]bool{false, true}) {
			ms := make([dynamic]f64, context.temp_allocator)
			noisy, shown, noisy3, shown3 := 0, 0, 0, 0
			for q in queries {
				start := time.tick_now()
				hits, ok := recall_hybrid_query(&index, q, {owner = "owner"}, 10, {}, now, {}, sentence = sentence)
				append(&ms, time.duration_milliseconds(time.tick_since(start)))
				if !testing.expect(t, ok) do return
				words := content_words(q, stop)
				for hit, rank in hits {
					shown += 1
					if rank < 3 do shown3 += 1
					text := strings.concatenate({hit.title, " ", hit.description_snippet}, context.temp_allocator)
					relevant := false
					for w in words do if strings.contains(text, w) do relevant = true
					if !relevant { noisy += 1; if rank < 3 do noisy3 += 1 }
				}
				task_chain_search_hits_destroy(hits)
			}
			slice.sort(ms[:])
			pct :: proc(v: []f64, p: f64) -> f64 { return v[min(len(v)-1, int(p*f64(len(v)-1)+0.5))] }
			fmt.printfln("recall-sentence bench rows=%d %s: p50=%.1f p95=%.1f ms; top-3 noise=%d/%d; top-10 noise=%d/%d",
				RECALL_SENTENCE_BENCH_ROWS, "after (sentence)" if sentence else "before (prefix)",
				pct(ms[:], 0.5), pct(ms[:], 0.95), noisy3, shown3, noisy, shown)
		}
	}
}
