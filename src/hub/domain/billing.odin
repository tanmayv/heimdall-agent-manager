package domain

// Feature code consumes these account-scoped parameters, never a plan ID.
User_Entitlements :: struct {
	max_bridges: int, // -1 = unlimited; 0 permits none
	terminal_streaming_enabled: bool,
	terminal_input_enabled: bool,
	max_concurrent_streams: int, // -1 = unlimited; 0 permits none
	shells_enabled: bool,
	// Invite-only: no plan includes WhatsApp; operators grant it per account.
	whatsapp_enabled: bool,
	// The cloud (remote) bridge: every plan but free (cloud_bridge_001_hobbyist.sql).
	cloud_bridge_enabled: bool,
	// MCP connections (Claude, ChatGPT and other clients): every plan but free (mcp_plan_001_hobbyist.sql).
	mcp_enabled: bool,
}

Billing_Plan :: struct {
	plan_id: string,
	plan_label: string,
	price_id: string,
	entitlements: User_Entitlements,
}

Account_Billing :: struct {
	user_id: string,
	plan_id: string,
	plan_label: string,
	status: string,
	customer_id: string,
	subscription_id: string,
	price_id: string,
	renews_at: string,
	cancels_at: string,
	grace_until: string,
	last_event_ns: i64,
	entitlements: User_Entitlements,
	checkout_pending: bool,
	created_at: string,
	updated_at: string,
}

Billing_Checkout :: struct {
	reference: string,
	user_id: string,
	plan_id: string,
	price_id: string,
	transaction_id: string,
	expires_at: string,
}

Billing_Event :: struct {
	event_id: string,
	event_type: string,
	occurred_ns: i64,
	checkout_reference: string,
	subscription_id: string,
	customer_id: string,
	price_id: string,
	status: string,
	renews_at: string,
	cancels_at: string,
	grace_until: string,
}

// Quota_Source orders quota rows by precedence, lowest first (budgets, Q0 8.3).
Quota_Source :: enum u8 {
	Hub,      // plan_quotas row with plan_id '*'
	Plan,     // plan_quotas row for the account's effective plan
	Override, // account_quota_overrides row
}

// Quota_Row is one key-value quota (plan_quotas / account_quota_overrides).
Quota_Row :: struct {
	source: Quota_Source,
	resource: string,
	value_json: string,
}

// A zero-valued lookup is permissive for self-hosted hubs and isolated tests.
// Feature code can depend on this seam without importing the billing service.
Entitlement_Lookup :: struct {
	ctx: rawptr,
	lookup: proc(ctx: rawptr, user_id: string) -> (User_Entitlements, Domain_Error),
	// Error formatting shares billing's cached effective plan metadata.
	limit_error: proc(ctx: rawptr, user_id, limit: string, allowed, current: int) -> Domain_Error,
}

unlimited_entitlements :: proc() -> User_Entitlements {
	return {max_bridges = -1, terminal_streaming_enabled = true,
		terminal_input_enabled = true, max_concurrent_streams = -1, shells_enabled = true, whatsapp_enabled = true, cloud_bridge_enabled = true, mcp_enabled = true}
}

lookup_entitlements :: proc(source: Entitlement_Lookup, user_id: string) -> (User_Entitlements, Domain_Error) {
	if source.lookup == nil do return unlimited_entitlements(), {}
	return source.lookup(source.ctx, user_id)
}

// Isolated services without billing metadata retain a neutral label.
entitlement_limit_error :: proc(source: Entitlement_Lookup, user_id, limit: string, allowed, current: int) -> Domain_Error {
	if source.limit_error != nil do return source.limit_error(source.ctx, user_id, limit, allowed, current)
	return plan_limit_error(limit, allowed, current, "Current")
}

// Usage_Row is one line of "used of allowed" in GET /api/v1/account/billing
// (budgets design Q0 section 8.5). allowed -1 = unlimited. A resource declared
// later appears in the list without a UI change.
Usage_Row :: struct {
	resource: string `json:"resource"`,
	label:    string `json:"label"`,
	used:     int    `json:"used"`,
	allowed:  int    `json:"allowed"`,
	unit:     string `json:"unit"`,
}
