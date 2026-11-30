package taskv2

import "core:testing"

// A unit of work that only starts (or only stops) an instance leaves its key out
// of the other map. Ranging over that missing entry in place crashed the Hub.

@(test)
test_flush_wakes_start_without_stops :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "flush_wakes_start_only")
	defer lease_fixture_close(fx, log)
	if !ok do return
	u, begun, _ := begin_uow(&fx.svc)
	testing.expect(t, begun)
	key := effects_key(&u.effects, "br_1", "chain_1")
	// An empty run list reaches the stop loop without needing a real ticket.
	u.effects.runs[key] = nil
	testing.expect(t, len(u.effects.stops) == 0)
	committed, _ := end_uow(&fx.svc, &u, true)
	testing.expect(t, committed)
	testing.expect_value(t, len(log.cmds), 0)
}

@(test)
test_move_effects_stop_without_runs :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "move_effects_stop_only")
	defer lease_fixture_close(fx, log)
	if !ok do return
	u, begun, _ := begin_uow(&fx.svc)
	testing.expect(t, begun)
	src: Effects
	key := effects_key(&u.effects, "br_1", "chain_1")
	stops: [dynamic]Lease_Stop
	append(&stops, Lease_Stop{"inst_1", STOP_REASON_IDLE_TTL, 1})
	src.stops[key] = stops
	move_effects(&u.effects, &src)
	testing.expect_value(t, len(u.effects.stops[key]), 1)
	_, _ = end_uow(&fx.svc, &u, false)
}
