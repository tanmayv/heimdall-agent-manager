package main

import "core:strings"
import "core:testing"
import httpc "odin_test:lib/httpc"

// REQ-TTU-4: `task token-usage <task-id>` and `task-chain token-usage <chain>
// --by-task` build the hub reads of REQ-TTU-3; both transports send the same
// Ctl_Request (hub mode directly, agent mode through agent.rest.request).

@(private = "file")
ttu4_path :: proc(req: Ctl_Request) -> string {
	return strings.join(req.path, "/", context.temp_allocator)
}

@(test)
test_ctl_task_chain_token_usage_request_by_task_flag :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	plain := ctl_task_chain_token_usage_request("chain_1", nil)
	testing.expect_value(t, plain.method, httpc.Method.GET)
	testing.expect_value(t, ttu4_path(plain), "api/v1/task-chains/chain_1/token-usage")
	testing.expect_value(t, len(plain.query), 0) // unchanged request without the flag

	by_task := ctl_task_chain_token_usage_request("chain_1", []string{"--by-task"})
	testing.expect_value(t, ttu4_path(by_task), "api/v1/task-chains/chain_1/token-usage")
	if testing.expect_value(t, len(by_task.query), 1) {
		testing.expect_value(t, by_task.query[0].name, "include")
		testing.expect_value(t, by_task.query[0].value, "tasks")
	}
	testing.expect_value(t, ctl_test_target(t, by_task), "/api/v1/task-chains/chain_1/token-usage?include=tasks")
	testing.expect_value(t, ctl_test_target(t, ctl_task_token_usage_request("task_9")), "/api/v1/tasks/task_9/token-usage")
}

@(test)
test_ctl_task_token_usage_request_and_id :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	req := ctl_task_token_usage_request("task_9")
	testing.expect_value(t, req.method, httpc.Method.GET)
	testing.expect_value(t, ttu4_path(req), "api/v1/tasks/task_9/token-usage")
	testing.expect_value(t, len(req.query), 0)

	testing.expect_value(t, ctl_task_token_usage_id([]string{"task_pos"}, []string{"--task", "task_flag"}), "task_pos")
	testing.expect_value(t, ctl_task_token_usage_id(nil, []string{"--task", "task_flag"}), "task_flag")
	testing.expect_value(t, ctl_task_token_usage_id(nil, []string{"--task-id", "task_a", "--task", "task_b"}), "task_a")
	testing.expect_value(t, ctl_task_token_usage_id([]string{"  "}, nil), "")
	testing.expect_value(t, ctl_task_token_usage_id(nil, nil), "") // usage error, no request
}

// --by-task is a boolean flag: it must not swallow the chain id that follows,
// while --task / --chain values never become positionals.
@(test)
test_ctl_token_usage_command_tokens :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cmd := command_tokens([]string{"ham-ctl", "task-chain", "token-usage", "--by-task", "chain_1"})
	testing.expect_value(t, strings.join(cmd[:], " ", context.temp_allocator), "task-chain token-usage chain_1")

	cmd = command_tokens([]string{"ham-ctl", "task", "token-usage", "--task", "task_9"})
	testing.expect_value(t, strings.join(cmd[:], " ", context.temp_allocator), "task token-usage")
	testing.expect_value(t, ctl_task_token_usage_id(cmd[2:], []string{"--task", "task_9"}), "task_9")

	cmd = command_tokens([]string{"ham-ctl", "task-chain", "token-usage", "--chain", "chain_2", "--by-task"})
	testing.expect_value(t, strings.join(cmd[:], " ", context.temp_allocator), "task-chain token-usage")
}

@(test)
test_ctl_token_usage_usage_lines_list_new_forms :: proc(t: ^testing.T) {
	testing.expect(t, strings.contains(CTL_TASK_CHAIN_TOKEN_USAGE_USAGE, "--by-task"))
	testing.expect(t, strings.contains(CTL_TASK_TOKEN_USAGE_USAGE, "task token-usage <task-id>"))
}
