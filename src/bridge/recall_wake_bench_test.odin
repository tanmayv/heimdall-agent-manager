package main

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

// RC1 (P-cloud4): opt-in cost of rebuilding the in-memory recall index after a
// cloud bridge wake, -define:HEIMDALL_RECALL_WAKE_BENCH=<documents>. It runs the
// wake path on sealed task documents: the JSON feed page (500 per page, the hub
// maximum) is decoded, every field is opened with the keyring and indexed in
// FTS5 (bridge_recall_feed_decode + recall_feed_apply_page). Run it under the
// cloud container's limits (podman --cpus 0.5 --memory 4g). Prints the
// rebuild time, the resident-set growth and the query latency after the build.
RECALL_WAKE_BENCH_DOCS :: #config(HEIMDALL_RECALL_WAKE_BENCH, 0)

when RECALL_WAKE_BENCH_DOCS > 0 && ODIN_OS == .Linux {
	recall_wake_bench_rss_kib :: proc() -> int {
		data, err := os.read_entire_file("/proc/self/status", context.temp_allocator)
		if err != nil do return -1
		for line in strings.split_lines(string(data), context.temp_allocator) {
			if !strings.has_prefix(line, "VmRSS:") do continue
			fields := strings.fields(line, context.temp_allocator)
			if len(fields) < 2 do return -1
			n := 0
			for c in fields[1] do n = n*10 + int(c - '0')
			return n
		}
		return -1
	}

	@(test)
	recall_wake_rebuild_cost :: proc(t: ^testing.T) {
		N :: RECALL_WAKE_BENCH_DOCS
		PAGE :: 500
		words := strings.fields("migration index rollback lease vault bridge recall cursor embedding wake container durable object worker sqlite fts5 token budget prompt hub owner device keyring sealed envelope handoff review decision dead end gotcha build link nats curl static podman seccomp selinux label restore drain snapshot quota plan cost latency throughput", context.temp_allocator)
		para :: proc(words: []string, i, n: int) -> string {
			b := strings.builder_make(context.temp_allocator)
			for k in 0..<n {
				if k > 0 do strings.write_byte(&b, ' ')
				strings.write_string(&b, words[(i*7 + k*13 + (k*k)%11) % len(words)])
			}
			return strings.to_string(b)
		}
		kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
		defer vault.keyring_wipe(&kr)

		// Build the sealed wire pages first (the hub's work, not timed).
		pages := make([dynamic]string, context.temp_allocator)
		sealed_bytes := 0
		for start := 0; start < N; start += PAGE {
			end := min(start+PAGE, N)
			docs := make([]contracts.Recall_Feed_Document, end-start, context.temp_allocator)
			for i in start..<end {
				title, ok1 := vault.seal_string(fmt.tprintf("Task %d: %s", i, para(words, i, 6)), &kr, context.temp_allocator)
				desc, ok2 := vault.seal_string(fmt.tprintf("%s. Unique marker rc1seed%d. %s.", para(words, i, 120), i, para(words, i+3, 80)), &kr, context.temp_allocator)
				if !testing.expect(t, ok1 && ok2) do return
				sealed_bytes += len(title) + len(desc)
				docs[i-start] = {revision = i64(i+1), operation = "upsert", kind = "task", id = fmt.tprintf("task_%d", i),
					chain_id = "chain_rc1", owner_user_id = "test", title = title, description = desc}
			}
			page := contracts.Recall_Feed_Page{next_revision = i64(end), has_more = end < N, documents = docs}
			body, err := json.marshal(page, allocator = context.temp_allocator)
			if !testing.expect(t, err == nil) do return
			append(&pages, fmt.tprintf(`{{"data":%s}}`, string(body)))
		}

		rss0 := recall_wake_bench_rss_kib()
		start := time.tick_now()
		index, opened := task_chain_search_index_open()
		if !testing.expect(t, opened) do return
		defer task_chain_search_index_close(&index)
		for body in pages {
			scratch: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) do return
			context.temp_allocator = virtual.arena_allocator(&scratch)
			page, decoded := bridge_recall_feed_decode(body)
			applied := decoded && recall_feed_apply_page(&index, page, "test", &kr)
			virtual.arena_destroy(&scratch)
			if !testing.expect(t, applied) do return
		}
		rebuild := time.tick_since(start)
		rss1 := recall_wake_bench_rss_kib()

		lat := make([dynamic]time.Duration, context.temp_allocator)
		for q in 0..<50 {
			start := time.tick_now()
			hits, found := task_chain_search_index_query_filtered(&index, fmt.tprintf("rc1seed%d %s", (q*97) % N, words[q % len(words)]), {}, 10)
			append(&lat, time.tick_since(start))
			task_chain_search_hits_destroy(hits)
			if !testing.expect(t, found && len(hits) > 0) do return
		}
		slice.sort(lat[:])
		fmt.printf("RC1 wake rebuild: %d sealed task docs (%.1f MiB sealed), %d pages: rebuild %v, RSS +%.1f MiB (%.1f -> %.1f MiB), query p50 %v p95 %v\n",
			N, f64(sealed_bytes)/1048576, len(pages), rebuild, f64(rss1-rss0)/1024, f64(rss0)/1024, f64(rss1)/1024, lat[25], lat[47])
	}
}
