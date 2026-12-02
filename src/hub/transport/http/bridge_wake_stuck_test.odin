package http

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

// REQ-WAKE-4: the Hub accepts agent_wake_stuck, forwards it once to the alert
// port with the reporting Bridge, and refuses malformed frames (non-fatal).

@(private = "file")
Wake_Stuck_Calls :: struct {calls: int, bridge_id, instance_id: string}

@(private = "file")
wake_stuck_fake :: proc(ctx: rawptr, bridge_id, instance_id: string) -> (int, domain.Domain_Error) {
	c := (^Wake_Stuck_Calls)(ctx)
	c.calls += 1
	c.bridge_id, c.instance_id = strings.clone(bridge_id, context.temp_allocator), strings.clone(instance_id, context.temp_allocator)
	return 1, {}
}

@(test)
test_wake_stuck_frame_forwards_to_alert_port :: proc(t: ^testing.T) {
	calls: Wake_Stuck_Calls
	h := Bridge_Handlers{wake_stuck = {ctx = &calls, report = wake_stuck_fake}}
	frame := `{"type":"agent_wake_stuck","protocol_version":1,"agent_instance_id":"inst_bot","failures":3,"since_unix_ms":1000,"error":{"code":"hub_rejected","reason":"bridge_busy","class":"retriable","hub_status":503}}`
	raised, ok := bridge_apply_wake_stuck_frame(&h, "brg_a", frame)
	testing.expect(t, ok)
	testing.expect_value(t, raised, 1)
	testing.expect_value(t, calls.calls, 1)
	testing.expect_value(t, calls.bridge_id, "brg_a")
	testing.expect_value(t, calls.instance_id, "inst_bot")
}

@(test)
test_wake_stuck_frame_malformed_is_refused_without_alert :: proc(t: ^testing.T) {
	calls: Wake_Stuck_Calls
	h := Bridge_Handlers{wake_stuck = {ctx = &calls, report = wake_stuck_fake}}
	for frame in ([]string{
		`{"type":"agent_wake_stuck"`,
		`{"type":"agent_wake_stuck","protocol_version":1,"agent_instance_id":""}`,
		`{"type":"agent_wake_stuck","protocol_version":2,"agent_instance_id":"inst_bot"}`,
		`{"type":"other","protocol_version":1,"agent_instance_id":"inst_bot"}`,
	}) {
		_, ok := bridge_apply_wake_stuck_frame(&h, "brg_a", frame)
		testing.expectf(t, !ok, "refused: %s", frame)
	}
	testing.expect_value(t, calls.calls, 0)
	// No port wired (tests, in-memory doubles): accepted and ignored.
	bare: Bridge_Handlers
	raised, ok := bridge_apply_wake_stuck_frame(&bare, "brg_a", `{"type":"agent_wake_stuck","protocol_version":1,"agent_instance_id":"inst_bot"}`)
	testing.expect(t, ok)
	testing.expect_value(t, raised, 0)
}

// The bridge sends the report only to a Hub that advertises it.
@(test)
test_bridge_ready_advertises_wake_stuck_report :: proc(t: ^testing.T) {
	payload := bridge_ready_payload("brg_a", 1, false)
	defer delete(payload)
	testing.expect(t, strings.contains(payload, `"` + contracts.BRIDGE_READY_WAKE_STUCK_REPORT + `":true`), payload)
}
