package main

import agent_runtime "odin_test:lib/agent_runtime"

// ctl_agent_ready reports whether agent mode can call the local bridge: an
// endpoint, plus HEIMDALL_AGENT_TOKEN unless the bridge identifies the calling
// process on that endpoint (a unix: endpoint on Linux/macOS, where no token is
// issued to agents; see src/bridge/caller_identity.odin).
ctl_agent_ready :: proc(endpoint, token: string) -> bool {
	return agent_runtime.agent_credentials_ready(endpoint, token)
}

CTL_AGENT_CREDENTIALS_HINT :: "HEIMDALL_BRIDGE_ENDPOINT (or --bridge-endpoint), plus HEIMDALL_AGENT_TOKEN (or --agent-token) where the bridge cannot identify the calling process"
