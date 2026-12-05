package main

import "core:testing"
import contracts "odin_test:contracts"

@(test)
test_telemetry_closed_window_keeps_aggregates_and_expires :: proc(t: ^testing.T) {
	state: Bridge_Telemetry_State
	interval :: contracts.BRIDGE_TELEMETRY_WINDOW_MS
	begin :: interval * 100
	bridge_telemetry_advance(&state, begin + 10)
	bridge_telemetry_add_resources(&state.window, Heartbeat_Stats{ok = true, rss = 10})
	bridge_telemetry_add_resources(&state.window, Heartbeat_Stats{ok = true, rss = 30, has_load1 = true, load1 = 2})
	bridge_telemetry_advance(&state, begin + interval - 1)
	testing.expect_value(t, state.pending.length, 0)
	bridge_telemetry_advance(&state, begin + interval)
	testing.expect_value(t, state.pending.start, begin)
	testing.expect_value(t, state.window.length, 0)
	if !testing.expect_value(t, state.pending.length, 4) do return
	rss := state.pending.rows[0]
	testing.expect_value(t, rss.metric, "resource.rss_bytes")
	testing.expect_value(t, rss.count, 2)
	testing.expect_value(t, rss.sum, 40.0)
	testing.expect_value(t, rss.min, 10.0)
	testing.expect_value(t, rss.max, 30.0)
	testing.expect_value(t, state.pending.rows[3].count, 1)
	bridge_telemetry_advance(&state, begin + interval + contracts.BRIDGE_TELEMETRY_GRACE_MS + 1)
	testing.expect_value(t, state.pending.length, 0)
}
