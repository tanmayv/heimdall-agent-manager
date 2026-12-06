package main

import "core:strings"
import "core:testing"

@(test)
test_lease_submit_reminds_without_explicit_handoff_details :: proc(t: ^testing.T) {
	quiet, quiet_found := ctl_lease_peek_parse(`{"data":{"data":{"status":"current","lease":{"lease_id":"lease_1"},"task":{"task_id":"task_1"},"pack":{"handoff_reminder":false}}}}`)
	friction, found := ctl_lease_peek_parse(`{"data":{"data":{"status":"current","lease":{"lease_id":"lease_1"},"task":{"task_id":"task_1"},"pack":{"handoff_reminder":true}}}}`)
	testing.expect(t, quiet_found && found)
	// No friction and no decisions or dead ends: the generic, non-blocking hint.
	testing.expect_value(t, ctl_lease_submit_reminder(quiet, quiet_found, "", ""), LEASE_SUBMIT_LEARNINGS_HINT)
	testing.expect_value(t, ctl_lease_submit_reminder({}, false, `{"next_steps":"run check","decisions":["  "]}`, ""), LEASE_SUBMIT_LEARNINGS_HINT)
	testing.expect_value(t, ctl_lease_submit_reminder(quiet, quiet_found, `{"decisions":["sha256 hashes: bcrypt too slow per request"]}`, ""), "")
	testing.expect_value(t, ctl_lease_submit_reminder(quiet, quiet_found, `{"dead_ends":["partial index rejected by migrator"]}`, ""), "")
	testing.expect(t, !strings.contains(LEASE_SUBMIT_LEARNINGS_HINT, "\n"), "the hint is one line")
	prompt := ctl_lease_submit_reminder(friction, found, `{"next_steps":"run check"}`, "")
	testing.expect(t, strings.contains(prompt, "--decision") && strings.contains(prompt, "--dead-end"))
	testing.expect_value(t, ctl_lease_submit_reminder(friction, found, `{"dead_ends":["the first attempt raced"]}`, ""), "")
	testing.expect_value(t, ctl_lease_submit_reminder(friction, found, `{"decisions":["serialize retries"]}`, ""), "")
	// Friction belongs to another lease or a waiting claim: fall back to the generic hint.
	testing.expect_value(t, ctl_lease_submit_reminder(friction, found, "", "lease_other"), LEASE_SUBMIT_LEARNINGS_HINT)
	friction.status = "waiting"
	testing.expect_value(t, ctl_lease_submit_reminder(friction, found, "", ""), LEASE_SUBMIT_LEARNINGS_HINT)
}
