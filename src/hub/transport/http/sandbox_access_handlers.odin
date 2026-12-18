package http

import domain "odin_test:hub/domain"
import agent_service "odin_test:hub/service/agent"
import jsonx "odin_test:lib/jsonx"

// Remembered boundary_access decisions (docs/specs/sandboxed-agents.md §5.12).
//   POST /api/v1/bridge/sandbox-access/remember {agent_instance_id, resource, target_key,   (bridge bearer)
//        target_sealed, scope: chain|project, decision: allow|deny, grant_mac}
//        -> {decision_id, scope, chain_id, project_id}
//   POST /api/v1/bridge/sandbox-access/lookup {agent_instance_id, resource, target_key}  (bridge bearer)
//        -> {decision: "allow"|"deny"|"", scope: "chain"|"project"|"", decision_id,
//            chain_id, project_id, grant_mac}
//   GET  /api/v1/sandbox-access/decisions?project_id=&include_revoked=1                  (user)
//   POST /api/v1/sandbox-access/decisions/{id}/revoke                                    (user)

// POST /api/v1/bridge/sandbox-access/remember: the bridge stores a grant it
// minted from the user's device-sealed answer. The instance must run on the
// calling bridge of the same owner (else 404).
bridge_sandbox_access_remember_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	if rejected, resp := reject_query_or_body_token(req); rejected do return resp
	bridge_auth, bridge_ok, refusal := require_bridge_bearer(h, req)
	if !bridge_ok do return refusal
	field :: proc(req: Request, name: string) -> string { return jsonx.extract_string(req.body, name, top_level_only = true) }
	body, ok, err := agent_service.sandbox_access_remember_for_bridge(h.agents, domain.User_ID(bridge_auth.user_id), bridge_auth.bridge_id,
		field(req, "agent_instance_id"), field(req, "resource"), field(req, "target_key"), field(req, "target_sealed"),
		field(req, "scope"), field(req, "decision"), field(req, "grant_mac"))
	if !ok do return respond_error(err, req.request_id)
	return respond_success(body, req.request_id, auth_ctx_server_time(req))
}

// POST /api/v1/bridge/sandbox-access/lookup
bridge_sandbox_access_lookup_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	if rejected, resp := reject_query_or_body_token(req); rejected do return resp
	bridge_auth, bridge_ok, refusal := require_bridge_bearer(h, req)
	if !bridge_ok do return refusal
	instance_id := jsonx.extract_string(req.body, "agent_instance_id", top_level_only = true)
	resource := jsonx.extract_string(req.body, "resource", top_level_only = true)
	target_key := jsonx.extract_string(req.body, "target_key", top_level_only = true)
	body, ok, err := agent_service.sandbox_access_lookup_for_bridge(h.agents, domain.User_ID(bridge_auth.user_id), bridge_auth.bridge_id, instance_id, resource, target_key)
	if !ok do return respond_error(err, req.request_id)
	return respond_success(body, req.request_id, auth_ctx_server_time(req))
}

// GET /api/v1/sandbox-access/decisions?project_id=&include_revoked=1
sandbox_access_decisions_list_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Handlers)(ctx)
	auth_ctx, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	include := query_value(req.query, "include_revoked")
	body, listed, err := agent_service.list_sandbox_access_decisions(h.agents, auth_ctx, query_value(req.query, "project_id"), include == "1" || include == "true")
	if !listed do return respond_error(err, req.request_id)
	return respond_success(body, req.request_id, auth_ctx_server_time(req))
}

// POST /api/v1/sandbox-access/decisions/*/revoke
sandbox_access_decision_revoke_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Handlers)(ctx)
	auth_ctx, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	decision_id := path_part(req.path, 5)
	if decision_id == "" do return respond_error(domain.domain_error(.Not_Found, "route not found"), req.request_id)
	body, revoked, err := agent_service.revoke_sandbox_access_decision(h.agents, auth_ctx, decision_id)
	if !revoked do return respond_error(err, req.request_id)
	return respond_success(body, req.request_id, auth_ctx_server_time(req))
}
