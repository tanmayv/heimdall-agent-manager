package main

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): `ham-ctl agent sleep`, the
// agent.agents.sleep RPC (POST /api/v1/agent-actions/sleep). The hub checks the
// refusals; the CLI validates the flags so a typo never stops the agent.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"

AGENT_SLEEP_HELP :: `ham-ctl agent sleep --wake-on <type>[,<type>...] [--until <rfc3339>]
Stop this instance until an event of a listed type arrives for it, or until
--until (RFC 3339, in the future, at most 7 days ahead), whichever comes first.
Commit your work first: the instance exits right after the answer, and the
wake starts a fresh run that reads its events with ham-ctl events next.
A user stop ends the sleep for good; nothing wakes the instance after it.
Refused (409, nothing changes):
  holds_active_lease      you hold an active lease: submit, hand off or block it
  wake_on_not_subscribed  none of your subscriptions delivers a listed type:
                          ham-ctl events watch --chain <id> first
  wake_pending            an event of a listed type is already waiting:
                          ham-ctl events next
Event types: chain.state, task.state, task.review_requested_from_user,
  task.blocked_on_human, task.requirements_changed, task.review_verdict,
  task.merge_conflict, task.lease_stalled, chain.work_finished,
  chain.knowledge_check
Example:
  ham-ctl agent sleep --wake-on task.review_verdict,chain.work_finished --until 2026-12-25T09:00:00Z`

print_help_agent_sleep :: proc() {fmt.println(AGENT_SLEEP_HELP)}

// ctl_agent_sleep_params builds the request, or a usage message. now is the
// caller's clock (the hub re-checks --until against its own).
ctl_agent_sleep_params :: proc(args: []string, now: time.Time) -> (params, message: string) {
	types := collect_multi_values(args, "--wake-on")
	defer delete(types)
	if len(types) == 0 do return "", "--wake-on <type>[,<type>...] is required"
	for typ in types {
		if !contracts.event_catalog_type(typ) do return "", fmt.tprintf("--wake-on: %q is not an event type (see ham-ctl agent sleep --help)", typ)
	}
	until := strings.trim_space(option_value(args, "--until", ""))
	if has_flag(args, "--until") && (until == "" || strings.has_prefix(until, "--")) do return "", "--until requires an RFC 3339 time"
	if until != "" {
		at, consumed := time.rfc3339_to_time_utc(until)
		if consumed == 0 do return "", "--until must be an RFC 3339 time, e.g. 2026-12-25T09:00:00Z"
		ahead := time.diff(now, at)
		if ahead <= 0 do return "", "--until must be in the future"
		if ahead > time.Duration(contracts.AGENT_SLEEP_MAX_DAYS) * 24 * time.Hour do return "", fmt.tprintf("--until must be at most %d days ahead", contracts.AGENT_SLEEP_MAX_DAYS)
	}
	data, _ := json.marshal(contracts.Agent_Sleep_Input{wake_on = types[:], until = until}, allocator = context.temp_allocator)
	return string(data), ""
}

ctl_agent_sleep :: proc(endpoint, token: string, args: []string) {
	params, message := ctl_agent_sleep_params(args, time.now())
	if message != "" {
		fmt.println(ctl_error_json(message))
		os.exit(2)
	}
	ctl_agent_call_exit(endpoint, token, "agent.agents.sleep", params)
}
