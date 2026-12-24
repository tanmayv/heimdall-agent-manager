package mcp

import "core:testing"

// work.pending statuses (docs/plans/external-agents.md 12.7 R3): what an
// external agent's pull loop does next for one task.
@(test)
test_work_pending_status :: proc(t: ^testing.T) {
	testing.expect_value(t, work_pending_status("ready", false, false, false), WORK_PENDING_UNCLAIMED)
	testing.expect_value(t, work_pending_status("ready", true, false, false), WORK_PENDING_CLAIMED)
	testing.expect_value(t, work_pending_status("ready", true, true, false), WORK_PENDING_CHANGES_REQUESTED)
	testing.expect_value(t, work_pending_status("ready", false, true, false), WORK_PENDING_CHANGES_REQUESTED)
	testing.expect_value(t, work_pending_status("in_progress", true, false, false), WORK_PENDING_CLAIMED)
	testing.expect_value(t, work_pending_status("in_progress", true, false, true), WORK_PENDING_BLOCKED)
	testing.expect_value(t, work_pending_status("in_review", true, false, false), WORK_PENDING_IN_REVIEW)
	// A blocked task nobody holds is not work to pick up.
	testing.expect_value(t, work_pending_status("ready", false, false, true), "")
	testing.expect_value(t, work_pending_status("ready", true, false, true), WORK_PENDING_BLOCKED)
	for state in ([]string{"backlog", "done", "cancelled"}) do testing.expect_value(t, work_pending_status(state, true, true, false), "")
}
