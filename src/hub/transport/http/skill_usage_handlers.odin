package http

// POST /api/v1/bridge/skill-usage (docs/plans/skills-catalog-and-usage.md
// §3.3): a bridge's batch of skill load events and instance delivery reports.

import "core:encoding/json"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import skill_service "odin_test:hub/service/skill"

// A full batch (256 events, 16 reports of 128 items) is well under this.
SKILL_USAGE_BODY_MAX :: 1024 * 1024

Skill_Usage_Handlers :: struct {
	bridge: ^Bridge_Handlers, // bridge token verification
	usage:  ^skill_service.Skill_Usage_Service,
}

skill_usage_ingest_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skill_Usage_Handlers)(ctx)
	if rejected, resp := reject_query_or_body_token(req); rejected do return resp
	bridge_auth, bridge_ok, refusal := require_bridge_bearer(h.bridge, req)
	if !bridge_ok do return refusal
	batch: contracts.Skill_Usage_Batch
	if len(req.body) > SKILL_USAGE_BODY_MAX || json.unmarshal_string(req.body, &batch, allocator = context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid skill usage batch"), req.request_id)
	}
	res, err := skill_service.ingest_usage(h.usage, bridge_auth.user_id, bridge_auth.bridge_id, batch, time.now())
	if err.code != .None do return respond_error(err, req.request_id)
	body, merr := json.marshal(res, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "cannot encode skill usage result"), req.request_id)
	return respond_success(string(body), req.request_id, auth_ctx_server_time(req))
}
