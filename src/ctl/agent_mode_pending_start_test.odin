package main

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
