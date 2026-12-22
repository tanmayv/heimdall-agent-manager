package main

import agent_runtime "odin_test:lib/agent_runtime"

// ctl_agent_ready reports whether agent mode can call the local bridge: an
// endpoint, plus HEIMDALL_AGENT_TOKEN unless the bridge identifies the calling
// process on that endpoint (a unix: endpoint on Linux/macOS, where no token is
// issued to agents; see src/bridge/caller_identity.odin).
ctl_agent_ready :: proc(endpoint, token: string) -> bool {
	// Direct mode identifies the caller by its seat token, not a local token.
	if endpoint == CTL_DIRECT_ENDPOINT do return true
	return agent_runtime.agent_credentials_ready(endpoint, token)
}

// ctl_in_agent_context reports whether this ham-ctl runs inside a Bridge-launched
// agent, so the agent-facing groups (chat, lease, task, ...) dispatch to agent mode.
// On Linux and macOS a unix: endpoint carries no token (the bridge identifies the
// caller by process), so the endpoint alone is enough there; requiring a token sent
// every such agent's `chat read` to user mode, which printed the help text.
ctl_in_agent_context :: proc(args: []string) -> bool {
	return ctl_agent_ready(agent_mode_endpoint(args), agent_mode_token(args))
}

CTL_AGENT_CREDENTIALS_HINT :: "HEIMDALL_BRIDGE_ENDPOINT (or --bridge-endpoint), plus HEIMDALL_AGENT_TOKEN (or --agent-token) where the bridge cannot identify the calling process"
