package main

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): `ham-ctl agent sleep` flags.

import "core:encoding/json"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

@(test)
test_agent_sleep_cli_params :: proc(t: ^testing.T) {
	now, _ := time.rfc3339_to_time_utc("2026-12-24T12:00:00Z")
	params, message := ctl_agent_sleep_params([]string{"--wake-on", "task.review_verdict,chain.work_finished", "--until", "2026-12-25T09:00:00+01:00"}, now)
	testing.expect_value(t, message, "")
	input: contracts.Agent_Sleep_Input
	testing.expect(t, json.unmarshal(transmute([]byte)params, &input, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(input.wake_on), 2)
	testing.expect_value(t, input.until, "2026-12-25T09:00:00+01:00")
	for args in ([][]string{
		{},
		{"--wake-on", "task.nope"},
		{"--wake-on", "task.state", "--until", "tomorrow"},
		{"--wake-on", "task.state", "--until", "2026-12-24T11:00:00Z"},
		{"--wake-on", "task.state", "--until", "2027-01-01T12:00:01Z"},
		{"--wake-on", "task.state", "--until"},
	}) {
		_, bad := ctl_agent_sleep_params(args, now)
		testing.expectf(t, bad != "", "%v is refused", args)
	}
}
