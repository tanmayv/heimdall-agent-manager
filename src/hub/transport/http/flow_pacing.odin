package http

import "base:runtime"
import "core:time"
import budget "odin_test:lib/budget"

Flow_Pacing :: struct {
	resource: ^budget.Resource,
	owner: budget.Principal,
	stop_ctx: rawptr,
	stopped: proc(ctx: rawptr) -> bool,
}

// Reserve on the owning reader only. Observe and Off always grant the whole
// chunk immediately. A partial grant is retried without double-counting it.
flow_pace :: proc(flow: Flow_Pacing, units: int) -> bool {
	remaining := units
	meter := true
	for remaining > 0 {
		if flow.stopped != nil && flow.stopped(flow.stop_ctx) do return false
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		granted, wait_ms := budget.reserve_principal(flow.resource, flow.owner, remaining, meter = meter)
		remaining -= granted
		if remaining == 0 do return true
		meter = false
		// Periodically notice teardown and changed quotas even at a zero rate.
		time.sleep(time.Duration(clamp(wait_ms, 1, 100)) * time.Millisecond)
	}
	return true
}
