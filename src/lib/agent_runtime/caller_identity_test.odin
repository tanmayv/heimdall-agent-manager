package agent_runtime

import "core:strings"
import "core:testing"

@(test)
test_agent_credentials_ready_by_endpoint :: proc(t: ^testing.T) {
	testing.expect(t, !agent_credentials_ready("", "tok"), "no endpoint, no call")
	testing.expect(t, agent_credentials_ready("tcp:127.0.0.1:1", "tok"), "a token always suffices")
	testing.expect(t, !agent_credentials_ready("tcp:127.0.0.1:1", ""), "TCP has no peer process")
	testing.expect_value(t, agent_credentials_ready("unix:/tmp/b.sock", ""), CALLER_IDENTIFIED_BY_PROCESS)
	testing.expect_value(t, endpoint_identifies_caller(" unix:/tmp/b.sock"), CALLER_IDENTIFIED_BY_PROCESS)
}

@(test)
test_starter_prompt_without_token_names_no_token :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	profile := Agent_Profile{starter_prompt = "Run {ctl_bin} --token {token} lease next as {instance}."}
	out := render_starter_prompt_for_agent(profile, "", "", "inst_x")
	testing.expect(t, !strings.contains(out, "--token") && !strings.contains(out, "agent token"), "no token flag or sentence")
	testing.expect(t, strings.contains(out, "./bin/ham-ctl lease next as inst_x") && strings.contains(out, "HEIMDALL_AGENT_INSTANCE_ID"))
	with := render_starter_prompt_for_agent(profile, "", "tok", "inst_x")
	testing.expect(t, strings.contains(with, "Your agent token is `tok`"), "a token is still named where one is issued")
}
