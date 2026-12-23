package mcp

import "core:encoding/json"
import domain "odin_test:hub/domain"

// MCP connections are a Hobbyist feature (mcp_plan_001_hobbyist.sql). The gate
// refuses what would give a free account new access: a new grant (the consent
// page and its POST) and every tools/call. Listing, Disconnect, initialize,
// tools/list and token refresh stay open, so a downgraded account keeps its
// connections visible and revocable and its client shows the plan message on use
// instead of a broken sign-in. Nothing stored changes, so an upgrade works at once.

ENTITLEMENT_MCP :: "mcp_enabled"
PLAN_REQUIRED :: "plan_required"
PLAN_REQUIRED_MESSAGE :: "MCP connections are part of the Hobbyist plan; upgrade to connect an AI client"
// What a client (and the model using it) reads on a refused tool call.
PLAN_REQUIRED_TOOL_TEXT :: "plan_required: MCP connections are part of the Hobbyist plan. The account owner can upgrade in Ninjy Settings › Account; existing connections can still be disconnected there."

// plan_allows answers whether owner's effective plan includes MCP connections.
// A zero lookup (self-hosted hubs without plan limits, isolated tests) allows
// everyone; a failed read fails closed with its error.
plan_allows :: proc(svc: ^Delegation_Service, owner: string) -> (bool, domain.Domain_Error) {
	if svc == nil do return true, {}
	ents, err := domain.lookup_entitlements(svc.entitlements, owner)
	if err.code != .None do return false, err
	return ents.mcp_enabled, {}
}

// plan_refusal is the account-wide plan-limit shape (402 with details.limit, the
// plan label and upgrade_path, so the UI's upgrade prompt applies), plus
// details.reason and cause = plan_required.
plan_refusal :: proc(svc: ^Delegation_Service, owner: string) -> domain.Domain_Error {
	source: domain.Entitlement_Lookup
	if svc != nil do source = svc.entitlements
	e := domain.entitlement_limit_error(source, owner, ENTITLEMENT_MCP, 0, 0)
	e.message = PLAN_REQUIRED_MESSAGE
	Details :: struct {limit: string, allowed: int, current: int, plan_label: string, upgrade_path: string, reason: string}
	d: Details
	_ = json.unmarshal_string(e.details_json, &d, allocator = context.temp_allocator)
	d.limit, d.reason = ENTITLEMENT_MCP, PLAN_REQUIRED
	if d.upgrade_path == "" do d.upgrade_path = "/settings/account"
	encoded, _ := json.marshal(d, allocator = context.temp_allocator)
	e.details_json = string(encoded)
	e.cause = PLAN_REQUIRED
	return e
}

// plan_gate is plan_allows folded into one refusal: {} when allowed, the plan
// refusal when not, the lookup error when the plan cannot be read.
plan_gate :: proc(svc: ^Delegation_Service, owner: string) -> domain.Domain_Error {
	allowed, err := plan_allows(svc, owner)
	if err.code != .None do return err
	if !allowed do return plan_refusal(svc, owner)
	return {}
}
