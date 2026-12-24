package main

import "core:strings"
import "core:testing"

// C4.2a: a 202 with pending_start is not an error: ham-ctl prints the response (with
// the instance id) and a notice on stderr, and exits 0.
@(test)
test_ctl_pending_start_notice_on_a_202 :: proc(t: ^testing.T) {
	pending := `{"ok":true,"data":{"agent_instance_id":"inst_1","runtime_status":"stopped","pending_start":"remote_start"}}`
	testing.expect_value(t, ctl_pending_start_notice(pending), "ham-ctl: starting your cloud bridge; the agent launches when it is ready")
	testing.expect_value(t, ctl_pending_start_notice(`{"ok":true,"data":{"agent_instance_id":"inst_1"}}`), "")
	testing.expect_value(t, ctl_pending_start_notice(`{"ok":false,"message":"remote_start_failed"}`), "")
}

// The command path: `agents new-instance` and `agents start` send their methods to the
// local Bridge, which answers with the hub's 202 body relayed as data (the bridge side
// is test_agent_api_relays_a_202_pending_start_for_new_instance_and_start); ham-ctl
// prints it with pending_start intact, plus the notice.
@(test)
test_ctl_agent_call_prints_a_relayed_pending_start :: proc(t: ^testing.T) {
	line := `{"v":1,"id":"1","ok":true,"data":{"data":{"agent_instance_id":"inst_pending","runtime_status":"stopped","pending_start":"remote_start"}}}` + "\n"
	fb := fake_bridge_start(t, []string{line, line})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	for method in ([]string{"agent.agents.new_instance", "agent.agents.instance_start"}) {
		out, notice, ok := ctl_agent_call_lines(fb.endpoint, "tok", method, `{"agent_id":"agt_1","instance_id":"inst_pending"}`)
		testing.expectf(t, ok && strings.contains(out, `"pending_start":"remote_start"`) && strings.contains(out, `"agent_instance_id":"inst_pending"`), "%s printed: %s", method, out)
		testing.expect_value(t, notice, "ham-ctl: starting your cloud bridge; the agent launches when it is ready")
	}
	testing.expect(t, strings.contains(fake_bridge_request(fb, 0), `"agent.agents.new_instance"`), fake_bridge_request(fb, 0))
	testing.expect(t, strings.contains(fake_bridge_request(fb, 1), `"agent.agents.instance_start"`), fake_bridge_request(fb, 1))
}
