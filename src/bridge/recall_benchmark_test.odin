package main

import "core:crypto"
import "core:fmt"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// Explicit opt-in performance verification with user-selected public models.
// The ordinary suite never reads a Bridge profile or downloads anything.
RECALL_BENCH_MODEL_DIR :: #config(HEIMDALL_RECALL_BENCH_MODEL_DIR, "")
RECALL_BENCH_TIER :: #config(HEIMDALL_RECALL_BENCH_TIER, "")
when RECALL_BENCH_MODEL_DIR != "" && ODIN_OS == .Linux {
	@(test)
	recall_native_bridge_throughput :: proc(t: ^testing.T) {
		tiers := 0
		for model in contracts.BRIDGE_EMBEDDING_MODELS {
			if RECALL_BENCH_TIER != "" && model.tier != RECALL_BENCH_TIER do continue
			tiers += 1
			items := 10_000 if model.tier == "small" else 1024
			index, opened := task_chain_search_index_open()
			if !testing.expect(t, opened) do return
			defer task_chain_search_index_close(&index)
			if !testing.expect(t, recall_index_set_model(&index, model.sha256)) do return
			if !testing.expect(t, task_chain_search_exec(&index, "BEGIN")) do return
			for i in 0..<items {
				text := fmt.tprintf("Task %d: check deployment and record the result.", i)
				if !testing.expect(t, task_chain_search_index_upsert(&index, {
					kind = "task", id = fmt.tprintf("t%d", i), title = text, source_revision = i64(i+1),
				})) { return }
			}
			if !testing.expect(t, task_chain_search_exec(&index, "COMMIT")) do return
			backend := bridge_embedding_backend_path(RECALL_BENCH_MODEL_DIR)
			weights := bridge_app_join(RECALL_BENCH_MODEL_DIR, "/", model.sha256, ".gguf")
			if !testing.expect(t, bridge_embedding_verify(weights, model)) do return
			start := time.tick_now()
			count := 0
			for {
				batch: Recall_Embedding_Batch
				defer crypto.zero_explicit(&batch.data, size_of(batch.data))
				if !testing.expect(t, recall_index_next_batch(&index, &batch, recall_model_batch_rows(model))) do return
				if batch.count == 0 do break
				output, ok := bridge_embedding_run_batch(backend, weights, model, &batch)
				defer if len(output) != 0 do crypto.zero_explicit(raw_data(output), len(output))
				if !testing.expectf(t, ok, "batch failed on %s after %d rows", model.tier, count) do return
				for i in 0..<batch.encoded {
					if !testing.expect_value(t, output[i*(1+model.dims*size_of(f32))], byte(1)) do return
				}
				if !testing.expect(t, recall_index_store_batch(&index, &batch, output, model.dims)) do return
				count += batch.count
			}
			elapsed := time.tick_since(start)
			fmt.printf("Bridge %s: %d rows in %.2fs (%.1f items/s)\n", model.tier, count,
				f64(elapsed)/f64(time.Second), f64(count)*f64(time.Second)/f64(elapsed))
			testing.expect_value(t, count, items)
			if model.tier == "small" do testing.expect(t, elapsed <= 10*time.Minute)
		}
		testing.expect(t, tiers > 0, "benchmark tier must be small, medium, large or unset")
	}
}
