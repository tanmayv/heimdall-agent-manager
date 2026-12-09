package main

import "core:os"
import "core:sync"
import "core:testing"

// A Bridge-launched agent on Linux or macOS gets HEIMDALL_BRIDGE_ENDPOINT=unix:...
// and NO token (the bridge identifies it by process, F10). Such an agent must still
// dispatch `chat read`, `lease next`, ... to agent mode instead of user mode.
@(test)
agent_context_does_not_need_a_token_on_a_unix_endpoint :: proc(t: ^testing.T) {
	// The process environment is shared: hold the lock every env-mutating ctl test takes.
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	old_endpoint := os.get_env_alloc("HEIMDALL_BRIDGE_ENDPOINT", context.allocator)
	old_token := os.get_env_alloc("HEIMDALL_AGENT_TOKEN", context.allocator)
	defer {
		os.set_env("HEIMDALL_BRIDGE_ENDPOINT", old_endpoint)
		os.set_env("HEIMDALL_AGENT_TOKEN", old_token)
		delete(old_endpoint)
		delete(old_token)
	}
	args := []string{"ham-ctl", "chat", "read"}

	os.set_env("HEIMDALL_BRIDGE_ENDPOINT", "unix:/tmp/bridge.sock")
	os.set_env("HEIMDALL_AGENT_TOKEN", "")
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		testing.expect(t, ctl_in_agent_context(args), "unix endpoint without a token is an agent context")
	} else {
		testing.expect(t, !ctl_in_agent_context(args), "elsewhere a token is required")
	}

	os.set_env("HEIMDALL_BRIDGE_ENDPOINT", "tcp:127.0.0.1:4000")
	testing.expect(t, !ctl_in_agent_context(args), "a tcp endpoint still needs the token")
	os.set_env("HEIMDALL_AGENT_TOKEN", "hat_x")
	testing.expect(t, ctl_in_agent_context(args), "tcp endpoint with a token")

	os.set_env("HEIMDALL_BRIDGE_ENDPOINT", "")
	testing.expect(t, !ctl_in_agent_context(args), "no endpoint is never an agent context")
}
