package main

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import ws "odin_test:lib/ws"
import contracts "odin_test:contracts"

@(private = "file")
roster_loss_test_frames: [dynamic]string
@(private = "file")
roster_loss_test_fail: bool

@(private = "file")
roster_loss_test_send :: proc(conn: ^ws.Connection, text: string) -> bool {
	if roster_loss_test_fail do return false
	append(&roster_loss_test_frames, strings.clone(text))
	return true
}

// A failed send keeps the hint pending; a later run replaces an older pending one and is never
// lowered; malformed notes are dropped; a sent hint is gone.
@(test)
test_agent_roster_loss_drain_keeps_pending_on_failure :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	bridge_agent_roster_loss_reset(); defer bridge_agent_roster_loss_reset()
	defer { for f in roster_loss_test_frames do delete(f); clear(&roster_loss_test_frames); roster_loss_test_fail = false }

	bridge_agent_roster_loss_note("", 1)
	bridge_agent_roster_loss_note("inst_bad", 0)
	bridge_agent_roster_loss_note(strings.repeat("x", contracts.AGENT_ROSTER_LOSS_INSTANCE_ID_MAX + 1, context.temp_allocator), 1)
	bridge_agent_roster_loss_note("inst_rl", 2)
	roster_loss_test_fail = true
	bridge_agent_roster_loss_drain_via(nil, roster_loss_test_send)
	testing.expect_value(t, len(roster_loss_test_frames), 0)
	bridge_agent_roster_loss_note("inst_rl", 1) // an older run never lowers the pending one
	roster_loss_test_fail = false
	bridge_agent_roster_loss_drain_via(nil, roster_loss_test_send)
	if !testing.expect_value(t, len(roster_loss_test_frames), 1) do return
	frame: contracts.Agent_Roster_Loss_Frame
	testing.expect(t, json.unmarshal_string(roster_loss_test_frames[0], &frame, allocator = context.temp_allocator) == nil, roster_loss_test_frames[0])
	testing.expect_value(t, frame.type, contracts.AGENT_ROSTER_LOSS_FRAME)
	testing.expect_value(t, frame.agent_instance_id, "inst_rl")
	testing.expect_value(t, frame.run_count, 2)
	bridge_agent_roster_loss_drain_via(nil, roster_loss_test_send)
	testing.expect_value(t, len(roster_loss_test_frames), 1) // nothing left
}
