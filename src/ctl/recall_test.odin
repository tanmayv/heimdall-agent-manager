package main

import "core:testing"

@(test)
ctl_recall_builds_typed_local_request :: proc(t: ^testing.T) {
	args := []string{"ham-ctl", "recall", "--token-budget", "512", "--near-task-id", "task_a",
		"what changed", "--scope", "task,memory", "--project-ids", "proj_a,proj_b", "--limit", "7"}
	positional := command_tokens(args)
	defer delete(positional)
	if !testing.expect_value(t, len(positional), 2) do return
	request, err := ctl_recall_request(positional[1:], args)
	testing.expect_value(t, err, "")
	testing.expect_value(t, request.query, "what changed")
	testing.expect_value(t, request.scopes, "task,memory")
	testing.expect_value(t, request.project_ids, "proj_a,proj_b")
	testing.expect_value(t, request.near_task_id, "task_a")
	testing.expect_value(t, request.token_budget, 512)
	testing.expect_value(t, request.limit, 7)
}

@(test)
ctl_recall_rejects_invalid_budgets_and_unknown_flags :: proc(t: ^testing.T) {
	for args in ([?][]string{
		{"ham-ctl", "recall", "q", "--token-budget", "0"},
		{"ham-ctl", "recall", "q", "--token-budget", "50000"},
		{"ham-ctl", "recall", "q", "--token-budget"},
		{"ham-ctl", "recall", "q", "--hub-url", "https://invalid.example"},
	}) {
		positional := command_tokens(args)
		defer delete(positional)
		_, err := ctl_recall_request(positional[1:], args)
		testing.expect(t, err != "")
	}
}

@(test)
ctl_recall_include_archived_is_an_opt_in_switch :: proc(t: ^testing.T) {
	default_request, default_error := ctl_recall_request({"quartz"}, {"ham-ctl","recall","quartz"})
	archived_request, archived_error := ctl_recall_request({"quartz"}, {"ham-ctl","recall","--include-archived","quartz"})
	testing.expect(t, default_error=="" && !default_request.include_archived)
	testing.expect(t, archived_error=="" && archived_request.include_archived)
}
