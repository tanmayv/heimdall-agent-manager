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

@(test)
test_telemetry_pending_held_until_send_delay :: proc(t: ^testing.T) {
	interval :: contracts.BRIDGE_TELEMETRY_WINDOW_MS
	begin :: interval * 100
	// The bridge does not send at its own boundary: it waits SEND_DELAY, and
	// may still send until the Hub's grace ends.
	testing.expect(t, !contracts.telemetry_batch_send_due(begin, begin + interval))
	testing.expect(t, !contracts.telemetry_batch_send_due(begin, begin + interval + contracts.BRIDGE_TELEMETRY_SEND_DELAY_MS - 1))
	testing.expect(t, contracts.telemetry_batch_send_due(begin, begin + interval + contracts.BRIDGE_TELEMETRY_SEND_DELAY_MS))
	testing.expect(t, contracts.BRIDGE_TELEMETRY_SEND_DELAY_MS < contracts.BRIDGE_TELEMETRY_GRACE_MS)
	// A bridge clock ahead of the Hub's by up to SEND_DELAY + EARLY_SKEW
	// sends a window the Hub accepts; a delayed window held by the bridge
	// survives advance until it is sent.
	send_at := begin + interval + contracts.BRIDGE_TELEMETRY_SEND_DELAY_MS
	for ahead in ([]i64{0, 200, contracts.BRIDGE_TELEMETRY_SEND_DELAY_MS + contracts.BRIDGE_TELEMETRY_EARLY_SKEW_MS}) {
		testing.expectf(t, contracts.telemetry_batch_window_valid(begin, send_at - ahead), "bridge %d ms ahead", ahead)
	}
	state: Bridge_Telemetry_State
	bridge_telemetry_advance(&state, begin + 10)
	bridge_telemetry_add_resources(&state.window, Heartbeat_Stats{ok = true, rss = 10})
	bridge_telemetry_advance(&state, begin + interval)
	bridge_telemetry_advance(&state, send_at - 1)
	testing.expect_value(t, state.pending.start, begin)
	testing.expect_value(t, state.pending.length, 3) // rss, pty-host rss, cpu
}
