// Package apps is the Apps & Scripts service.
package apps

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import ownership "odin_test:hub/service/ownership"

// Action names everything a principal can do to an app (REQ-AZ-2).
Action :: enum {
	View,
	Open,
	Run,
	Stop,
	Logs,
	Data,
	Secrets,
	Configure,
	Share,
	Delete,
}

// app_authorize is the only place that decides access to an app (REQ-AZ-1): handlers, streams,
// search and the gateway all call it and compare no owners themselves.
//
// Phase 1: the owner, and agents acting for the owner, may do everything except share. Share is making
// and ending secret links, and only the owner in person may: an agent asks with an action card.
// Everyone else gets the same Not_Found as for a missing app (REQ-AZ-5). Bridge and
// enrollment credentials are machines, not principals, and are refused the same way.
app_authorize :: proc(principal: contracts.Auth_Context, action: Action, app: domain.App) -> (bool, domain.Domain_Error) {
	if principal.user_id == "" do return false, domain.domain_error(.Unauthenticated, "authenticated user is required")
	not_found := domain.domain_error(.Not_Found, domain.APP_NOT_FOUND_MESSAGE)
	if app.app_id == "" do return false, not_found
	if _, is_actor := app_actor(principal); !is_actor do return false, not_found
	if owned, _ := ownership.require_owner(principal, app.owner_user_id); !owned do return false, not_found
	switch action {
	case .View, .Open, .Run, .Stop, .Logs, .Data, .Secrets, .Configure:
		return true, {}
	case .Delete:
		#partial switch principal.kind {
		case .Session, .OIDC: return true, {}
		}
		return false, domain.domain_error(.Forbidden, "only the owner can delete an app")
	case .Share:
		#partial switch principal.kind {
		case .Session, .OIDC: return true, {}
		}
		return false, domain.domain_error(.Forbidden, SHARE_OWNER_ONLY_MESSAGE)
	}
	return false, not_found
}

SHARE_OWNER_ONLY_MESSAGE :: "only the owner can make or end a secret link; an agent asks with an app.link.create action card"

// app_authorize_link is app_authorize for a visitor, who has no identity, only a link: it may open the
// published environment it was made for, while it is active, and do nothing else.
app_authorize_link :: proc(link: domain.App_Link, action: Action, app: domain.App, env: domain.App_Env, now: string) -> (bool, domain.Domain_Error) {
	ended := domain.domain_error(.Forbidden, LINK_ENDED_MESSAGE)
	if action != .Open || link.link_id == "" || app.app_id == "" || env.env_id == "" do return false, ended
	if link.env_id != env.env_id || link.app_id != app.app_id || env.app_id != app.app_id do return false, ended
	if link.owner_user_id == "" || link.owner_user_id != app.owner_user_id || env.owner_user_id != app.owner_user_id do return false, ended
	if env.name != .Prod || app.state != .Active || domain.app_link_state(link, now) != .Active do return false, ended
	return true, {}
}

// One message for a link that is unknown, expired, revoked, or of another app.
LINK_ENDED_MESSAGE :: "this link no longer works"

// app_actor is the principal to record as started_by / changed_by (REQ-AZ-3). It borrows the
// principal's strings. ok is false for a principal that cannot act on apps.
app_actor :: proc(principal: contracts.Auth_Context) -> (actor: domain.App_Actor, ok: bool) {
	switch principal.kind {
	case .Session, .OIDC:
		return {.User, principal.user_id}, principal.user_id != ""
	case .Internal_User:
		// An AI connection acts as the owner and is recorded as itself.
		if principal.mcp_grant_id != "" do return {.Mcp, principal.mcp_grant_id}, principal.user_id != ""
		return {.Internal, principal.user_id}, principal.user_id != ""
	case .Instance_Token:
		return {.Agent, principal.agent_instance_id}, principal.agent_instance_id != ""
	case .None, .Bridge_Token, .Enrollment_Token:
	}
	return {}, false
}
