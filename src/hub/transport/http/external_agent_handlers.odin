package http

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import agent_service "odin_test:hub/service/agent"

// The owner's view of an external agent (docs/plans/external-agents.md 6.3):
// read it, edit its conversation link, detach it. A person's session only:
// instance and bridge tokens never edit an external agent's link.

@(private = "file")
external_agent_person :: proc(auth: contracts.Auth_Context) -> bool {return auth.kind == .OIDC || auth.kind == .Session}

@(private = "file")
external_agent_id :: proc(req: Request) -> (string, bool) {
	id := path_part(req.path, 4)
	return id, id != "" && !strings.contains(id, "/")
}

external_agent_wire :: proc(out: agent_service.External_Instance) -> contracts.External_Agent_Wire {
	return {
		agent_instance_id = out.instance.agent_instance_id, agent_id = out.instance.agent_id, chain_id = out.instance.chain_id,
		conversation_id = out.instance.conversation_id, kind = out.external.kind, state = out.external.state,
		detached_reason = out.external.detached_reason, label = out.external.label, conversation_url = out.external.conversation_url,
		revision = out.external.revision, last_seen_at = out.external.last_seen_at, updated_at = out.external.updated_at,
		connection_bound = out.external.mcp_connection_id != "",
	}
}

@(private = "file")
external_agent_respond :: proc(req: Request, auth: contracts.Auth_Context, out: agent_service.External_Instance) -> Response {
	o := out
	defer domain.agent_instance_destroy(&o.instance)
	encoded, err := json.marshal(external_agent_wire(out), allocator = context.temp_allocator)
	if err != nil do return respond_error(domain.domain_error(.Internal_Error, "could not encode external agent"), req.request_id)
	return respond_success(string(encoded), req.request_id, auth_ctx_server_time(req))
}

// GET /api/v1/agent-instances/{id}/external
external_agent_get_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Handlers)(ctx)
	auth, ok, refusal := require_auth(h.auth, req)
	if !ok do return refusal
	if !external_agent_person(auth) do return respond_error(domain.domain_error(.Forbidden, "an external agent is read by its owner"), req.request_id)
	id, valid := external_agent_id(req);if !valid do return respond_error(domain.domain_error(.Not_Found, "route not found"), req.request_id)
	out, found, err := agent_service.get_external_instance(h.agents, auth, id)
	if !found do return respond_error(err, req.request_id)
	return external_agent_respond(req, auth, out)
}

// PATCH /api/v1/agent-instances/{id}/external {expected_revision, label, conversation_url}
external_agent_update_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Handlers)(ctx)
	auth, ok, refusal := require_auth(h.auth, req)
	if !ok do return refusal
	if !external_agent_person(auth) do return respond_error(domain.domain_error(.Forbidden, "an external agent's link is edited by its owner"), req.request_id)
	id, valid := external_agent_id(req);if !valid do return respond_error(domain.domain_error(.Not_Found, "route not found"), req.request_id)
	input: contracts.External_Agent_Link_Update
	if json.unmarshal_string(req.body, &input, allocator = context.temp_allocator) != nil || input.expected_revision < 1 || input.label == "" || input.conversation_url == "" {
		return respond_error(domain.domain_error(.Validation_Failed, "expected_revision, label and conversation_url are required"), req.request_id)
	}
	out, updated, err := agent_service.update_external_instance(h.agents, auth, id, {expected_revision = input.expected_revision, label = input.label, conversation_url = input.conversation_url})
	if !updated do return respond_error(err, req.request_id)
	return external_agent_respond(req, auth, out)
}

// POST /api/v1/agent-instances/{id}/external/detach {expected_revision}
external_agent_detach_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Handlers)(ctx)
	auth, ok, refusal := require_auth(h.auth, req)
	if !ok do return refusal
	if !external_agent_person(auth) do return respond_error(domain.domain_error(.Forbidden, "an external agent is detached by its owner"), req.request_id)
	id, valid := external_agent_id(req);if !valid do return respond_error(domain.domain_error(.Not_Found, "route not found"), req.request_id)
	input: contracts.External_Agent_Detach
	if json.unmarshal_string(req.body, &input, allocator = context.temp_allocator) != nil || input.expected_revision < 1 {
		return respond_error(domain.domain_error(.Validation_Failed, "expected_revision is required"), req.request_id)
	}
	out, detached, err := agent_service.detach_external_instance(h.agents, auth, id, input.expected_revision, domain.EXTERNAL_DETACH_USER)
	if !detached do return respond_error(err, req.request_id)
	return external_agent_respond(req, auth, out)
}
