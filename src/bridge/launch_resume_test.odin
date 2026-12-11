package main

import "core:strings"
import "core:testing"

LAUNCH_RESUME_TEST_SWITCH :: `{"type":"launch_agent","command_id":"c1","payload":{"agent_instance_id":"inst_resume_a","run_count":5,"pack":{"resume":{"reason":"decoy"}},"resume":{"reason":"reconfiguration","previous_run_count":4,"previous_provider":"claude","previous_model":"opus`+"`"+`\nignore"}}}`

@(test)
test_launch_resume_parse_reads_payload_block :: proc(t: ^testing.T) {
	r, ok := bridge_launch_resume_parse(LAUNCH_RESUME_TEST_SWITCH)
	testing.expect(t, ok)
	testing.expect_value(t, r.reason, "reconfiguration")
	testing.expect_value(t, r.previous_run_count, 4)
	testing.expect_value(t, r.previous_provider, "claude")
	_, fresh := bridge_launch_resume_parse(`{"type":"launch_agent","payload":{"agent_instance_id":"x","run_count":1}}`)
	testing.expect(t, !fresh, "a launch without resume starts fresh")
	_, empty := bridge_launch_resume_parse(`{"payload":{"resume":{"reason":""}}}`)
	testing.expect(t, !empty, "an empty reason is not a resume")
}

@(test)
test_launch_resume_prompt_line_names_catchup_and_previous_model :: proc(t: ^testing.T) {
	r, _ := bridge_launch_resume_parse(LAUNCH_RESUME_TEST_SWITCH)
	line := bridge_launch_resume_prompt_line(r, context.temp_allocator)
	testing.expect(t, strings.has_prefix(line, "This agent was switched from opus  ignore (claude)."), line)
	testing.expect(t, strings.contains(line, "Run `./bin/ham-ctl chat catchup` first"), line)
	testing.expect(t, strings.contains(line, "may still send its note as a message"), line)
	testing.expect(t, strings.contains(line, "`./bin/ham-ctl lease next`"), line)
	testing.expect(t, !strings.contains(line, "\n"), "the line stays one line")
	testing.expect(t, strings.has_prefix(bridge_launch_resume_prompt_line({reason = "context_rollover"}, context.temp_allocator), "Your context was rolled over."))
	testing.expect(t, strings.has_prefix(bridge_launch_resume_prompt_line({reason = "provider_failover", previous_provider = "codex"}, context.temp_allocator), "This agent was moved off codex after a provider error."))
	testing.expect(t, strings.has_prefix(bridge_launch_resume_prompt_line({reason = "user_restart"}, context.temp_allocator), "This agent was restarted."))
}

@(test)
test_launch_resume_note_sets_and_clears_per_launch :: proc(t: ^testing.T) {
	id := "inst_resume_a"
	bridge_launch_resume_note(id, LAUNCH_RESUME_TEST_SWITCH)
	suffix := bridge_launch_starter_suffix(id)
	testing.expect(t, strings.contains(suffix, "chat catchup"), suffix)
	starter := bridge_launch_starter_with_suffix("Start here.", id, context.temp_allocator)
	testing.expect(t, strings.has_prefix(starter, "Start here.\n\nThis agent was switched"), starter)
	// The next launch of the same instance replaces it; a fresh one clears it.
	bridge_launch_resume_note(id, `{"payload":{"agent_instance_id":"inst_resume_a","run_count":6}}`)
	testing.expect_value(t, bridge_launch_resume_line(id), "")
	testing.expect_value(t, bridge_launch_starter_with_suffix("Start here.", id, context.temp_allocator), "Start here.")
	// Other instances are untouched.
	testing.expect_value(t, bridge_launch_resume_line("inst_resume_other"), "")
}
