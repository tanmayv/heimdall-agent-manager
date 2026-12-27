package main

// REQ-ART-C2/C4: agent artifact comment-thread methods proxy to the Hub's
// agent-action routes, and the Hub's zero-payload notify_artifact_mention wake
// is a known, Hub-exempt command whose notice is built from ids only.

import "core:strings"
import "core:testing"

@(test)
bridge_artifact_thread_methods_route_to_agent_actions :: proc(t: ^testing.T) {
	cases := [][2]string{
		{"agent.artifact.threads.list", "/api/v1/agent-actions/artifacts/threads/list"},
		{"agent.artifact.threads.create", "/api/v1/agent-actions/artifacts/threads/create"},
		{"agent.artifact.threads.reply", "/api/v1/agent-actions/artifacts/threads/reply"},
		{"agent.artifact.threads.resolve", "/api/v1/agent-actions/artifacts/threads/resolve"},
		{"agent.artifact.threads.mentions", "/api/v1/agent-actions/artifacts/threads/mentions"},
	}
	for c in cases {
		r := bridge_agent_route(c[0], `{"artifact_id":"art_1"}`)
		testing.expect(t, r.kind == .Envelope, c[0])
		testing.expect_value(t, bridge_agent_route_target(r), c[1])
		testing.expect(t, bridge_agent_method_allowed(c[0]), c[0])
		testing.expect(t, bridge_local_method_allowed(c[0], .Agent), c[0])
	}
}

@(test)
bridge_notify_artifact_mention_is_a_known_exempt_notice :: proc(t: ^testing.T) {
	spec, known := bridge_command_spec("notify_artifact_mention")
	testing.expect(t, known, "the Hub's mention wake must have a dispatch spec")
	testing.expect(t, spec.queued && spec.requires_id && spec.timeout_ms > 0)
	authority, reason := bridge_command_authority("notify_artifact_mention")
	testing.expect(t, authority == .Exempt, "a notice to an already sealed agent needs no seal")
	testing.expect(t, reason != "")
	key := bridge_command_ordering_key("notify_artifact_mention", `{"agent_instance_id":"inst_a","artifact_id":"art_1"}`)
	defer delete(key)
	testing.expect_value(t, key, "agent:inst_a")
}

@(test)
bridge_artifact_mention_notice_carries_ids_only :: proc(t: ^testing.T) {
	line := bridge_artifact_mention_notice_line("art_18f1", 3)
	defer delete(line)
	testing.expect(t, strings.contains(line, "art_18f1"))
	testing.expect(t, strings.contains(line, "3 comment threads"))
	testing.expect(t, strings.contains(line, "ham-ctl artifact comments art_18f1 --open-only --with-context"))
	testing.expect(t, strings.contains(line, "ham-ctl artifact mentions"), "the notice points at the catch-up lookup (REQ-AML-5)")
	one := bridge_artifact_mention_notice_line("art_x", 1)
	defer delete(one)
	testing.expect(t, strings.contains(one, "a comment thread"))
	testing.expect(t, !strings.contains(one, "\n"))
	// Only id-shaped tokens reach the agent's input.
	testing.expect(t, bridge_artifact_mention_id_ok("art_18f1b51e"))
	testing.expect(t, bridge_artifact_mention_id_ok("inst_18f1b51e1088414d"))
	for bad in ([]string{"", "art x", "art\nrm -rf", "art;ls", "a/b", strings.repeat("a", 129, context.temp_allocator)}) {
		testing.expect(t, !bridge_artifact_mention_id_ok(bad), bad)
	}
}
