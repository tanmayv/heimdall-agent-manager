package taskv2

import "core:testing"
import domain "odin_test:hub/domain"

@(test)
test_handoff_reminder_keeps_cleared_blocks_and_past_review_rounds :: proc(t: ^testing.T) {
	routine := [?]domain.Task_Event{{kind = EV_LEASE_GRANTED}, {kind = EV_REVIEW_POSTED}, {kind = EV_APPROVED}}
	blocked := [?]domain.Task_Event{{kind = EV_BLOCKED}, {kind = EV_ANSWERED}, {kind = EV_LEASE_GRANTED}}
	reviewed := [?]domain.Task_Event{{kind = EV_CHANGES_REQUESTED}, {kind = EV_APPROVED}, {kind = EV_REOPENED}}
	testing.expect(t, !task_history_needs_handoff_reminder(routine[:], 0))
	testing.expect(t, task_history_needs_handoff_reminder(blocked[:], 0))
	testing.expect(t, task_history_needs_handoff_reminder(reviewed[:], 0))
}
