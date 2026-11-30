package taskv2

import "core:testing"

// Regression: ranging `for x in m[key]` over an absent map key dereferences a
// nil value pointer in this Odin toolchain (SIGSEGV at address 0x8). A bridge
// hello resend queues runs for a (bridge × chain) key that has no stops, and a
// savepoint can carry stops for a key the parent has no runs for.

@(test)
test_flush_wakes_runs_without_stops_for_key :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "absent_stop_key")
	defer lease_fixture_close(fx, log)
	if !ok do return
	e := Effects{}
	e.runs = make(map[string][dynamic]Lease_Wake)
	e.stops = make(map[string][dynamic]Lease_Stop)
	defer destroy_effects(&e)
	key := effects_key(&e, "br_absent", "chain_absent")
	wakes := make([dynamic]Lease_Wake)
	// A failed resolution never sends; it settles a (missing) lease and moves on.
	append(&wakes, Lease_Wake{agent_instance_id = "inst_absent", failure = "synthetic resolution failure"})
	e.runs[key] = wakes
	flush_wakes(&fx.svc, &e)
	testing.expect_value(t, len(log.cmds), 0)
}

@(test)
test_move_effects_stops_for_key_without_parent_runs :: proc(t: ^testing.T) {
	dst := Effects{}
	dst.runs = make(map[string][dynamic]Lease_Wake)
	dst.stops = make(map[string][dynamic]Lease_Stop)
	defer destroy_effects(&dst)
	src := Effects{}
	src.runs = make(map[string][dynamic]Lease_Wake)
	src.stops = make(map[string][dynamic]Lease_Stop)
	key := effects_key(&src, "br_absent", "chain_absent")
	stops := make([dynamic]Lease_Stop)
	append(&stops, Lease_Stop{instance_id = "inst_absent", reason = "idle", run_count = 1})
	src.stops[key] = stops
	move_effects(&dst, &src)
	moved := dst.stops[key]
	if !testing.expect_value(t, len(moved), 1) do return
	testing.expect_value(t, moved[0].instance_id, "inst_absent")
}
