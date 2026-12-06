package main

import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// Explicit opt-in latency check for the TASK.md prior-work selector:
// -define:HEIMDALL_PROMPT_RECALL_BENCH=<rows>. It compares the old 45 ms
// lexical budget with the 1 s hint budget on a synthetic in-memory index
// (no model, no Bridge profile, nothing written to disk).
PROMPT_RECALL_BENCH_ROWS :: #config(HEIMDALL_PROMPT_RECALL_BENCH, 0)

when PROMPT_RECALL_BENCH_ROWS > 0 {
	@(test)
	prompt_recall_render_latency_before_after :: proc(t: ^testing.T) {
		r := rand.create(42)
		context.random_generator = rand.default_random_generator(&r)
		vocab := make([]string, 3000, context.temp_allocator)
		for &w, i in vocab do w = fmt.tprintf("w%dx%c", i, 'a' + rune(i % 26))
		words :: proc(vocab: []string, n: int) -> string {
			b := strings.builder_make(context.temp_allocator)
			for i in 0..<n {
				if i > 0 do strings.write_byte(&b, ' ')
				// Zipf-like skew so common terms match many rows, as real briefs do.
				k := int(f64(len(vocab)) * rand.float64() * rand.float64() * rand.float64())
				strings.write_string(&b, vocab[k])
			}
			return strings.to_string(b)
		}
		kinds := [?]string{"task", "decision", "dead_end", "handoff", "hiccup"}
		state: Task_Chain_Search_State
		defer task_chain_search_index_close(&state.index)
		state.index, state.ready = task_chain_search_index_open()
		if !testing.expect(t, state.ready) do return
		if !testing.expect(t, task_chain_search_exec(&state.index, "BEGIN")) do return
		for i in 0..<PROMPT_RECALL_BENCH_ROWS {
			task := fmt.tprintf("task_%016x", i / 4)
			kind := kinds[i % len(kinds)]
			id := task if kind == "task" else fmt.tprintf("%s:%d:%d:1", task, 1, i)
			if kind == "hiccup" do id = fmt.tprintf("%s:event:%d:lease_lost", task, i)
			if !testing.expect(t, task_chain_search_index_upsert(&state.index, {
				kind = kind, id = id, task_id = task, attempt_no = 1, part = 1,
				chain_id = fmt.tprintf("chain_%d", i / 40), owner_user_id = "owner",
				title = words(vocab, 10), description = words(vocab, 60),
				updated_at = "2026-11-12T00:00:00Z", source_revision = i64(i+1),
			})) { return }
		}
		if !testing.expect(t, task_chain_search_exec(&state.index, "COMMIT")) do return
		state.index.recall_ready = true

		Run :: struct { name: string, budget: time.Duration, embed: proc(^Task_Chain_Search_State, string, []f32, time.Tick) -> Recall_Query_Vector }
		runs := [?]Run{{"before (45 ms, lexical)", 45 * time.Millisecond, nil}, {"after (1 s, hybrid)", PROMPT_RECALL_BUDGET, bridge_hint_query_vector}}
		queries := make([]string, 20, context.temp_allocator)
		for &q in queries do q = words(vocab, 120)
		for run in runs {
			select_ms := make([dynamic]f64, context.temp_allocator)
			render_ms := make([dynamic]f64, context.temp_allocator)
			loaded, not_loaded := 0, 0
			for q in queries {
				pack := fmt.tprintf(`{{"task_id":"task_current","task":{{"title":"Bench"}},"brief":{{"goal":"%s"}},"chain":{{"chain_id":"chain_current"}}}}`, q)
				start := time.tick_now()
				selection := prompt_recall_select(&state, q, "owner", {chain="chain_current", task="task_current"}, true, time.now(), run.budget, embed=run.embed)
				append(&select_ms, time.duration_milliseconds(selection.trace.elapsed))
				md := bridge_taskv2_render_task_md(pack, recall=&selection)
				append(&render_ms, time.duration_milliseconds(time.tick_since(start)))
				if strings.contains(md, "Prior work not loaded") do not_loaded += 1
				else if strings.contains(md, "## Relevant prior work") do loaded += 1
				delete(md)
				prompt_recall_destroy(&selection)
			}
			slice.sort(select_ms[:])
			slice.sort(render_ms[:])
			pct :: proc(v: []f64, p: f64) -> f64 { return v[min(len(v)-1, int(p*f64(len(v)-1)+0.5))] }
			fmt.printfln("prompt-recall bench rows=%d %s: select p50=%.1f p95=%.1f ms; select+render p50=%.1f p95=%.1f ms; section=%d not_loaded=%d none=%d",
				PROMPT_RECALL_BENCH_ROWS, run.name, pct(select_ms[:], 0.5), pct(select_ms[:], 0.95),
				pct(render_ms[:], 0.5), pct(render_ms[:], 0.95), loaded, not_loaded, len(queries)-loaded-not_loaded)
			testing.expect(t, pct(render_ms[:], 0.95) < f64(PROMPT_RECALL_BUDGET/time.Millisecond) + 250)
		}
	}
}
