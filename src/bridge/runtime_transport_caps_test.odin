package main

import "core:testing"

// Launch dispatch goes through Agent_Runtime (G9): each known transport has a
// runtime that launches, only ACP resumes a retried launch, and a transport
// with no runtime here (refused as unsupported_runtime_transport) has none.
@(test)
runtime_launch_dispatch_is_per_runtime :: proc(t: ^testing.T) {
	runtimes := bridge_agent_runtime_list()
	pty := bridge_runtime_lookup(runtimes[:], "pty")
	acp := bridge_runtime_lookup(runtimes[:], "acp")
	testing.expect(t, pty != nil && pty.launch == pty_agent_launch && pty.retry_launch == nil, "PTY launches on the pty host and never resumes")
	testing.expect(t, acp != nil && acp.launch == acp_agent_launch && acp.retry_launch == acp_runtime_retry_launch, "ACP launches and resumes its pipe")
	testing.expect(t, bridge_runtime_lookup(runtimes[:], "tmux") == nil)
	testing.expect(t, bridge_runtime_lookup(runtimes[:], "") == nil)
}

// owns_activity: an ACP instance's activity changes only through its protocol
// results; hooks and the screen detector still drive a PTY (or unrecorded)
// instance.
@(test)
runtime_activity_owned_by_the_protocol_only_for_acp :: proc(t: ^testing.T) {
	for source in ([]string{"pane_diff", "claude_extension", "wrapper"}) {
		acp := Bridge_Runtime_Instance{runtime_transport = "acp"}
		testing.expectf(t, !bridge_runtime_accept_activity_update(&acp, source, 1000), "ACP ignores %q", source)
		for transport in ([]string{"pty", ""}) {
			inst := Bridge_Runtime_Instance{runtime_transport = transport}
			testing.expectf(t, bridge_runtime_accept_activity_update(&inst, source, 1000), "%q accepts %q", transport, source)
		}
	}
	acp := Bridge_Runtime_Instance{runtime_transport = "acp"}
	testing.expect(t, bridge_runtime_accept_activity_update(&acp, BRIDGE_ACTIVITY_SOURCE_ACP, 1000), "ACP accepts its protocol's activity")
}
