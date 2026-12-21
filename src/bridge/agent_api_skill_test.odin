package main

import "core:testing"

// Skills T7 (plan §3.4): agents read the catalog through two relayed methods
// and have no install/write method at all (REQ-SKILL-9).
@(test)
test_skill_agent_routes_read_only :: proc(t: ^testing.T) {
	for verb in ([]string{"list", "show"}) {
		method := verb == "list" ? "agent.skill.list" : "agent.skill.show"
		route := bridge_agent_route(method, `{"slug":"pdf-tools"}`)
		testing.expect(t, route.kind == .Envelope, method)
		if testing.expect_value(t, len(route.path), 5) {
			testing.expect_value(t, route.path[2], "agent-actions")
			testing.expect_value(t, route.path[3], "skill")
			testing.expect_value(t, route.path[4], verb)
		}
		testing.expect(t, bridge_agent_method_allowed(method), method)
	}
	for method in ([]string{"agent.skill.install", "agent.skill.uninstall", "agent.skill.enable", "agent.skill.disable", "agent.skill.create", "agent.skill.usage"}) {
		testing.expect(t, bridge_agent_route(method, "{}").kind == .Unknown, method)
		testing.expect(t, !bridge_agent_method_allowed(method), method)
	}
}
