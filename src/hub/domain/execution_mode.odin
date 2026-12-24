package domain

// Execution mode (docs/specs/sandboxed-agents.md REQ-SBX-1). Only the user sets it,
// on a project and optionally overridden per chain. `host` runs agents directly on
// the bridge machine ("full machine access"); `sandbox` runs every worker and
// reviewer of the chain inside a container, and only the chain's coordinator or
// soloist instance stays on the host, for coordinating only.
EXECUTION_MODE_HOST    :: "host"
EXECUTION_MODE_SANDBOX :: "sandbox"
// A chain with no explicit mode inherits its project's.
EXECUTION_MODE_INHERIT :: ""

// Content provenance (M1.9): chat messages, task comments and task events written
// by an instance whose current generation runs sandboxed carry this origin; host
// and human content carry CONTENT_ORIGIN_HOST (""). Decided by the hub from the
// recorded launch mode, never from anything the caller sends.
CONTENT_ORIGIN_HOST    :: ""
CONTENT_ORIGIN_SANDBOX :: "sandbox"

// Lease refusal and placement codes (spec §2, §5.1).
EXECUTION_REFUSAL_SANDBOX_REQUIRED    :: "sandbox_required"
EXECUTION_CAUSE_SANDBOX_UNAVAILABLE   :: "sandbox_unavailable"

execution_mode_valid :: proc(mode: string) -> bool {
	return mode == EXECUTION_MODE_HOST || mode == EXECUTION_MODE_SANDBOX
}

// normalize_project_execution_mode maps anything unknown to host (fail safe for
// reads; writes are validated before they reach storage).
normalize_project_execution_mode :: proc(mode: string) -> string {
	if mode == EXECUTION_MODE_SANDBOX do return EXECUTION_MODE_SANDBOX
	return EXECUTION_MODE_HOST
}

normalize_chain_execution_mode :: proc(mode: string) -> string {
	if execution_mode_valid(mode) do return mode
	return EXECUTION_MODE_INHERIT
}

// resolve_execution_mode: the chain's explicit mode wins, else the project's.
resolve_execution_mode :: proc(chain_mode, project_mode: string) -> string {
	if execution_mode_valid(chain_mode) do return chain_mode
	return normalize_project_execution_mode(project_mode)
}

// instance_execution_mode is the mode an instance of a chain runs in: in a sandbox
// chain everything except the coordinator instance is sandboxed.
instance_execution_mode :: proc(resolved_chain_mode: string, coordinator_instance_id, instance_id: string) -> string {
	if resolved_chain_mode != EXECUTION_MODE_SANDBOX do return EXECUTION_MODE_HOST
	if instance_id != "" && instance_id == coordinator_instance_id do return EXECUTION_MODE_HOST
	return EXECUTION_MODE_SANDBOX
}
