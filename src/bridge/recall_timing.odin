package main

import "core:fmt"
import "core:os"
import "core:time"

// Opt-in, bridge-local diagnostic. Never include request IDs, parameters,
// result content, or audience identifiers in the timing line.
Recall_Timing :: struct {
	endpoint, audience, embedding, index_lock, exact, bm25, vector, fusion, render, response, usage: time.Duration,
}

recall_timing_enabled :: proc() -> bool {
	return os.get_env("HAM_RECALL_TIMING", context.temp_allocator) == "1"
}

recall_timing_start :: proc(trace: ^Recall_Timing) -> time.Tick {
	return time.tick_now() if trace != nil else {}
}

recall_timing_log :: proc(trace: Recall_Timing, method: string, total: time.Duration) {
	fmt.eprintf("recall_timing op=%s total_us=%d endpoint_us=%d audience_us=%d embedding_us=%d index_lock_us=%d exact_us=%d bm25_us=%d vector_us=%d fusion_us=%d render_us=%d response_us=%d usage_us=%d\n",
		"recall" if method == "agent.recall" else "search", i64(total)/i64(time.Microsecond), i64(trace.endpoint)/i64(time.Microsecond),
		i64(trace.audience)/i64(time.Microsecond), i64(trace.embedding)/i64(time.Microsecond), i64(trace.index_lock)/i64(time.Microsecond),
		i64(trace.exact)/i64(time.Microsecond), i64(trace.bm25)/i64(time.Microsecond), i64(trace.vector)/i64(time.Microsecond), i64(trace.fusion)/i64(time.Microsecond),
		i64(trace.render)/i64(time.Microsecond), i64(trace.response)/i64(time.Microsecond), i64(trace.usage)/i64(time.Microsecond))
}
