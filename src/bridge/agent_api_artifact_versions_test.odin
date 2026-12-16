package main

// REQ-ART-P4: the Bridge relays artifact versioning methods to the Hub's
// agent-actions endpoints and forwards `version` on show/content untouched.

import "core:strings"
import "core:testing"

@(test)
bridge_artifact_version_methods_route_to_agent_actions :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // route params are temp-allocated
	cases := [][2]string{
		{"agent.artifact.update", "/api/v1/agent-actions/artifacts/update"},
		{"agent.artifact.versions", "/api/v1/agent-actions/artifacts/versions"},
		{"agent.artifact.rollback", "/api/v1/agent-actions/artifacts/rollback"},
		{"agent.artifact.show", "/api/v1/agent-actions/artifacts/show"},
		{"agent.artifact.content", "/api/v1/agent-actions/artifacts/content"},
	}
	for c in cases {
		r := bridge_agent_route(c[0], `{"artifact_id":"art_x","version":3}`)
		testing.expectf(t, r.kind == .Envelope, "%s is an agent-actions envelope", c[0])
		testing.expect_value(t, bridge_agent_route_target(r), c[1])
		testing.expectf(t, bridge_agent_method_allowed(c[0]), "%s is in the agent method allowlist", c[0])
		testing.expectf(t, bridge_local_method_allowed(c[0], .Agent), "agent tokens may call %s", c[0])
		testing.expectf(t, !bridge_local_method_allowed(c[0], .Wrapper), "wrapper tokens may not call %s", c[0])
	}
}

@(test)
bridge_artifact_version_params_forwarded_verbatim :: proc(t: ^testing.T) {
	// The envelope body is the params as sent: no rewrite drops `version`,
	// `base_version` or the sealed change_summary.
	for m in ([]string{"agent.artifact.show", "agent.artifact.content", "agent.artifact.update", "agent.artifact.rollback"}) {
		params := `{"artifact_id":"art_x","version":"v2","base_version":4,"change_summary":"vault:v2:abc"}`
		out := bridge_agent_rewrite_params(m, params)
		testing.expect_value(t, out, params)
		testing.expect(t, strings.contains(out, `"version":"v2"`), "version survives")
	}
}
