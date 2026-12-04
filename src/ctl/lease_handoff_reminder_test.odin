package main

import "core:strings"
import "core:testing"

@(test)
test_lease_submit_reminds_only_for_friction_without_explicit_handoff_details :: proc(t: ^testing.T) {
	quiet, quiet_found := ctl_lease_peek_parse(`{"data":{"data":{"status":"current","lease":{"lease_id":"lease_1"},"task":{"task_id":"task_1"},"pack":{"handoff_reminder":false}}}}`)
	friction, found := ctl_lease_peek_parse(`{"data":{"data":{"status":"current","lease":{"lease_id":"lease_1"},"task":{"task_id":"task_1"},"pack":{"handoff_reminder":true}}}}`)
	testing.expect(t, quiet_found && found)
	testing.expect_value(t, ctl_lease_submit_reminder(quiet, quiet_found, "", ""), "")
	prompt := ctl_lease_submit_reminder(friction, found, `{"next_steps":"run check"}`, "")
	testing.expect(t, strings.contains(prompt, "--decision") && strings.contains(prompt, "--dead-end"))
	testing.expect_value(t, ctl_lease_submit_reminder(friction, found, `{"dead_ends":["the first attempt raced"]}`, ""), "")
	testing.expect_value(t, ctl_lease_submit_reminder(friction, found, `{"decisions":["serialize retries"]}`, ""), "")
	testing.expect_value(t, ctl_lease_submit_reminder(friction, found, "", "lease_other"), "")
	friction.status = "waiting"
	testing.expect_value(t, ctl_lease_submit_reminder(friction, found, "", ""), "")
}
