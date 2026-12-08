package agent_runtime

import "core:strings"

// CALLER_IDENTIFIED_BY_PROCESS: on Linux and macOS the bridge identifies the agent
// that calls its local endpoint from the calling PROCESS (the peer of the unix
// socket, walked up its parent chain to the agent's launch root), never from a
// bearer token. No agent token is written to the run dir, the agent's env or its
// starter prompt there, and ham-ctl sends none. Windows keeps the per-launch token
// (see src/bridge/caller_identity.odin).
CALLER_IDENTIFIED_BY_PROCESS :: ODIN_OS == .Linux || ODIN_OS == .Darwin

// endpoint_identifies_caller reports whether the bridge identifies callers of this
// endpoint by process: a unix: endpoint on a process-identity OS.
endpoint_identifies_caller :: proc(endpoint: string) -> bool {
	return CALLER_IDENTIFIED_BY_PROCESS && strings.has_prefix(strings.trim_space(endpoint), "unix:")
}

// agent_credentials_ready reports whether an agent-mode call can be made: an
// endpoint, plus a token unless the endpoint identifies the caller by process.
agent_credentials_ready :: proc(endpoint, token: string) -> bool {
	if strings.trim_space(endpoint) == "" do return false
	return strings.trim_space(token) != "" || endpoint_identifies_caller(endpoint)
}
