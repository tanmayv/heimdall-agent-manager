package contracts

Auth_Kind :: enum {
	None,
	Bridge_Token,
	Enrollment_Token,
	Instance_Token,
	OIDC,
	// Browser session established by the Hub's own OIDC login (opaque cookie).
	Session,
	// The Hub itself acting on behalf of a user (reaper, schedulers, card/action
	// follow-ups). Constructed in-process only; never resolved from a request.
	Internal_User,
}

Auth_Context :: struct {
	kind: Auth_Kind,
	user_id: string,
	name: string,
	display_name: string,
	email: string,
	bridge_id: string,
	agent_instance_id: string,
	token_scopes: []string,
	// Set only after transport verifies the device request proof. Never from headers alone.
	device_id: string,
	// Session: the SHA-256 (hex) of the session id, used to re-check long-lived
	// streams against the session store. Never the cookie value itself.
	session_id: string,
	// Unix ms after which this principal is no longer valid (OIDC: token exp plus
	// leeway; Session: absolute session expiry). 0 = no intrinsic bound.
	expires_ms: i64,
	// Set only by the Hub's MCP server for a call made through a delegated AI
	// connection (kind Internal_User): the grant id, recorded as the acting
	// principal of app runs (REQ-MCPAPP-6). Never from a header or token claim.
	mcp_grant_id: string,
	// Set only by the Hub when an external agent's seat token (hst_, ham-ctl
	// direct mode) authenticated this call. A seat context reaches only the
	// agent routes the transport's seat allowlist names, never routes that
	// launch, stop or reconfigure processes on a Bridge.
	seat_id: string,
}

// is_user_auth reports whether the principal is a human user (as opposed to a
// bridge, enrollment or agent-instance credential).
// is_direct_user_auth is a human user's own session: user auth that is not an
// AI connector acting through an MCP grant. Settings that bound what agents may do
// (for example the sandbox execution mode) require it.
is_direct_user_auth :: proc(ctx: Auth_Context) -> bool {
	return is_user_auth(ctx) && ctx.mcp_grant_id == ""
}

is_user_auth :: proc(ctx: Auth_Context) -> bool {
	#partial switch ctx.kind {
	case .Session, .OIDC, .Internal_User:
		return true
	}
	return false
}

// is_interactive_browser_auth reports whether the principal is an interactive
// browser session (the Hub's own session cookie). Never a bearer token.
is_interactive_browser_auth :: proc(ctx: Auth_Context) -> bool {
	return ctx.kind == .Session
}

HTTP_Header :: struct {
	name: string,
	value: string,
}
