package domain

// Sandbox_Event is one sandbox lifecycle/boundary event (docs/specs/sandboxed-agents.md
// §5.10). Plaintext fields are schedulable metadata; detail_sealed is a vault:v2
// envelope sealed by the bridge (or empty) and is never decrypted by the hub.
Sandbox_Event :: struct {
	id:                i64,
	bridge_id:         string,
	agent_instance_id: string,
	chain_id:          string,
	project_id:        string,
	kind:              string,
	decision:          string,
	detail_sealed:     string,
	count:             int,
	ts_ms:             i64,
	received_at:       i64,
}

SANDBOX_EVENT_KINDS :: [?]string{"spawn", "ready", "stop", "checkpoint", "egress_allow", "egress_deny", "capability_refused", "search", "limit_hit", "launch_failed", "boundary_access"}

sandbox_event_kind_valid :: proc(kind: string) -> bool {
	for k in SANDBOX_EVENT_KINDS do if k == kind do return true
	return false
}

SANDBOX_EVENT_DECISIONS :: [?]string{"", "allow", "deny", "refused", "unavailable", "ok", "failed", "killed", "timeout", "asked", "revoked"}

sandbox_event_decision_valid :: proc(decision: string) -> bool {
	for d in SANDBOX_EVENT_DECISIONS do if d == decision do return true
	return false
}

// sandbox_event_id_valid: chain/project/instance ids are opaque ids, never free
// text ([A-Za-z0-9_-], at most 128), so no human content rides in them.
sandbox_event_id_valid :: proc(id: string, allow_empty := true) -> bool {
	if id == "" do return allow_empty
	if len(id) > 128 do return false
	for c in id do if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-') do return false
	return true
}

// sandbox_event_detail_acceptable: details are sealed or absent, never plaintext.
sandbox_event_detail_acceptable :: proc(detail: string) -> bool {
	return detail == "" || (len(detail) > 9 && detail[:9] == "vault:v2:")
}

sandbox_event_destroy :: proc(e: ^Sandbox_Event) {
	if e == nil do return
	delete(e.bridge_id); delete(e.agent_instance_id); delete(e.chain_id); delete(e.project_id)
	delete(e.kind); delete(e.decision); delete(e.detail_sealed)
	e^ = {}
}
