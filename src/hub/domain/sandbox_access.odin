package domain

// Sandbox_Access_Decision is one remembered boundary_access answer
// (docs/specs/sandboxed-agents.md §5.12). The hub never sees the plaintext
// target: target_key is a keyed tag computed on the bridge (64 lowercase hex)
// and target_sealed is vault text only the user's devices decrypt. chain_id is
// '' for a project-scoped decision. revoked_at is '' while the decision is live.
// grant_mac is the bridge's MAC over the grant (64 lowercase hex): the bridge
// mints remembered grants and verifies the MAC on every lookup, so the hub can
// neither forge nor widen one. Required for an allow; '' for a deny.
Sandbox_Access_Decision :: struct {
	decision_id:   string,
	owner_user_id: User_ID,
	project_id:    string,
	chain_id:      string,
	resource:      string,
	target_key:    string,
	target_sealed: string,
	decision:      string,
	grant_mac:     string,
	created_at:    string,
	revoked_at:    string,
}

SANDBOX_ACCESS_RESOURCES :: [?]string{"host", "service", "browser"}
SANDBOX_ACCESS_SCOPES :: [?]string{"once", "chain", "project"}
// Scopes a decision can be remembered for (once is never stored).
SANDBOX_ACCESS_REMEMBERED_SCOPES :: [?]string{"chain", "project"}
SANDBOX_ACCESS_TARGET_SEALED_MAX :: 4096

sandbox_access_resource_valid :: proc(resource: string) -> bool {
	for r in SANDBOX_ACCESS_RESOURCES do if r == resource do return true
	return false
}

sandbox_access_scope_valid :: proc(scope: string) -> bool {
	for s in SANDBOX_ACCESS_SCOPES do if s == scope do return true
	return false
}

sandbox_access_decision_valid :: proc(decision: string) -> bool {
	return decision == "allow" || decision == "deny"
}

sandbox_access_remembered_scope_valid :: proc(scope: string) -> bool {
	for s in SANDBOX_ACCESS_REMEMBERED_SCOPES do if s == scope do return true
	return false
}

// sandbox_access_target_key_valid: exactly 64 lowercase hex characters.
sandbox_access_target_key_valid :: proc(key: string) -> bool {
	return sandbox_access_hex64(key)
}

// sandbox_access_grant_mac_valid: 64 lowercase hex for an allow; a deny takes ''
// (or a MAC, which is stored as given).
sandbox_access_grant_mac_valid :: proc(decision, mac: string) -> bool {
	if mac == "" do return decision == "deny"
	return sandbox_access_hex64(mac)
}

// sandbox_access_scope_allowed: the shared browser grants full control of a
// signed-in browser, so it is remembered for a chain at most.
sandbox_access_scope_allowed :: proc(resource, scope: string) -> bool {
	return !(resource == "browser" && scope == "project")
}

@(private = "file")
sandbox_access_hex64 :: proc(s: string) -> bool {
	if len(s) != 64 do return false
	for c in s do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return false
	return true
}

// sandbox_access_target_sealed_valid: vault text or empty, bounded.
sandbox_access_target_sealed_valid :: proc(sealed: string) -> bool {
	if len(sealed) > SANDBOX_ACCESS_TARGET_SEALED_MAX do return false
	return sealed == "" || (len(sealed) > 9 && sealed[:9] == "vault:v2:")
}

sandbox_access_decision_destroy :: proc(d: ^Sandbox_Access_Decision, allocator := context.allocator) {
	if d == nil do return
	context.allocator = allocator
	delete(d.decision_id); delete(string(d.owner_user_id)); delete(d.project_id); delete(d.chain_id)
	delete(d.resource); delete(d.target_key); delete(d.target_sealed); delete(d.decision); delete(d.grant_mac)
	delete(d.created_at); delete(d.revoked_at)
	d^ = {}
}
