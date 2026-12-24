package mcp

import "core:testing"

// work.pending statuses (docs/plans/external-agents.md 12.7 R3): what an
// external agent's pull loop does next for one task.
@(test)
test_work_pending_status :: proc(t: ^testing.T) {
	testing.expect_value(t, work_pending_status("ready", false, false, false), WORK_PENDING_UNCLAIMED)
	testing.expect_value(t, work_pending_status("ready", false, true, false), WORK_PENDING_CHANGES_REQUESTED)
	testing.expect_value(t, work_pending_status("in_progress", true, false, false), WORK_PENDING_CLAIMED)
	testing.expect_value(t, work_pending_status("in_progress", true, false, true), WORK_PENDING_BLOCKED)
	testing.expect_value(t, work_pending_status("in_review", true, false, false), WORK_PENDING_IN_REVIEW)
	// A blocked task is stored as backlog; one waiting on dependencies is not listed.
	testing.expect_value(t, work_pending_status("backlog", false, false, true), WORK_PENDING_BLOCKED)
	testing.expect_value(t, work_pending_status("backlog", false, false, false), "")
	for state in ([]string{"done", "cancelled"}) do testing.expect_value(t, work_pending_status(state, true, true, false), "")
}
