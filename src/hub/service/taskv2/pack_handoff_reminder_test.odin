package taskv2

import "core:testing"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"

@(test)
test_handoff_reminder_replays_cleared_fold_blocks_and_review_rounds :: proc(t: ^testing.T) {
	fx, ok := fixture_open(t, "pack_handoff_reminder")
	defer fixture_close(fx)
	if !ok do return
	chain := seed_chain(t, fx, "chain_handoff_reminder", true)
	task := seed_task(t, fx, chain, "task_handoff_reminder")
	lease := domain.Task_Lease{lease_id = "lease_followup", task_id = task.task_id, phase = domain.LEASE_PHASE_ACTIVE, attempt_no = 2}
	inst := domain.Agent_Instance{agent_instance_id = "inst_handoff_reminder"}

	event :: proc(kind: string, payload := "{}") -> domain.Task_Event {
		return {kind = kind, payload_json = payload}
	}
	start := event(EV_LEASE_GRANTED, `{"lease_id":"lease_first","kind":"work"}`)
	resume := event(EV_LEASE_GRANTED, `{"lease_id":"lease_followup","kind":"work"}`)
	sent := event(EV_SUBMITTED)
	approve := event(EV_APPROVED)
	answer := event(EV_ANSWERED)
	for test_case in ([?]struct {
		name: string,
		events: []domain.Task_Event,
		reminder: bool,
	}{
		{"ordinary work", {start}, false},
		{"explicit block answered", {start, event(EV_BLOCKED), answer, resume}, true},
		{"past review round", {start, sent, event(EV_CHANGES_REQUESTED), resume, sent, approve, event(EV_REOPENED), resume}, true},
		{"human merge conflict answered", {start, sent, approve, event(EV_MERGE_CONFLICT, `{"worker_first":false}`), answer, resume}, true},
		{"worker-first merge conflict without block", {start, sent, approve, event(EV_MERGE_CONFLICT, `{"worker_first":true}`), resume}, false},
		{"counting lease expired at budget", {start, event(EV_LEASE_EXPIRED, `{"kind":"work","reason":"ttl","counting":true}`), answer, resume}, true},
		{"non-counting lease expiry", {start, event(EV_LEASE_EXPIRED, `{"kind":"work","reason":"ttl","counting":false}`), resume}, false},
	}) {
		task.brief_json = `{"reviewers":["agt_reviewer"]}`
		if test_case.name == "counting lease expired at budget" || test_case.name == "non-counting lease expiry" {
			task.brief_json = `{"budget":{"max_attempts":1},"reviewers":["agt_reviewer"]}`
		}
		view := fold_task(test_case.events, fold_input_for_task(task, true))
		testing.expectf(t, view.blocked_on_json == "", "%s must be an unblocked submission", test_case.name)
		pack := build_pack_json(&fx.svc, chain, task, lease, inst, test_case.events)
		reminder, present := jsonx.extract_bool_literal(pack, "handoff_reminder", true)
		testing.expectf(t, present && reminder == test_case.reminder, "%s", test_case.name)
	}
}
