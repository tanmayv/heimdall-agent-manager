package http

import "core:testing"
import "core:time"
import budget "odin_test:lib/budget"

@(private = "file")
flow_pacing_test_clock: i64

// Retrying the same upload after a partial grant must not charge the upload
// again. Drive refill from the reader check rather than waiting on wall time.
@(test)
test_flow_pacing_upload_retries_count_bytes_once :: proc(t: ^testing.T) {
	reg: budget.Registry
	budget.registry_init(&reg)
	defer budget.registry_destroy(&reg)
	flow_pacing_test_clock = i64(time.Second)
	reg.now_ns = proc() -> i64 { return flow_pacing_test_clock }
	res := budget.declare(&reg, {name = "tunnel.bytes", kind = .Rate, unit = "byte", scope = .Owner, rate = 10_000, burst = 10, on_full = .Delay, mode = .Enforce})
	checks := 0
	owner := budget.owner("test-owner")
	ok := flow_pace({resource = res, owner = owner, stop_ctx = &checks, stopped = proc(ctx: rawptr) -> bool {
		n := (^int)(ctx)
		n^ += 1
		flow_pacing_test_clock += i64(time.Millisecond)
		return n^ > 3
	}}, 25)
	testing.expect(t, ok, "the chunk should finish after the third grant")
	testing.expect_value(t, checks, 3)
	a := budget.account_get(&reg, owner)
	defer budget.account_put(a)
	testing.expect_value(t, a.cells[res.id].used, u64(25))

	// A download over the same owner's exhausted budget still grants all bytes.
	received, wait := budget.reserve_principal(res, owner, 40, observe_only = true)
	testing.expect_value(t, received, 40)
	testing.expect_value(t, wait, 0)
	testing.expect_value(t, a.cells[res.id].used, u64(65))
}
