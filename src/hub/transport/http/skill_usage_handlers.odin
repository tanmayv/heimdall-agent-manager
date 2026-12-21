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

// GET /api/v1/skill-usage?skill=&agent_id=&provider=&from=&to=&group_by=
// -> Skill_Usage_Report (owner session; §3.2).
skill_usage_report_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	report, err := skill_service.skill_usage_report(h.skills, auth, skill_service.Skill_Usage_Report_Input{
		skill    = query_value(req.query, "skill"),
		agent_id = query_value(req.query, "agent_id"),
		provider = query_value(req.query, "provider"),
		from     = query_value(req.query, "from"),
		to       = query_value(req.query, "to"),
		group_by = query_value(req.query, "group_by"),
	})
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(report, req.request_id, auth_ctx_server_time(req))
}

// GET /api/v1/skill-usage/events?skill=&agent_id=&cursor=&limit=
// -> [Skill_Usage_Event_View], newest first; next_cursor is the last seq.
skill_usage_events_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	page, err := skill_service.skill_usage_events(h.skills, auth, skill_service.Skill_Usage_Events_Input{
		skill    = query_value(req.query, "skill"),
		agent_id = query_value(req.query, "agent_id"),
		cursor   = query_value(req.query, "cursor"),
		limit    = query_int(req.query, "limit", skill_service.SKILL_USAGE_EVENTS_DEFAULT_LIMIT),
	})
	if err.code != .None do return respond_error(err, req.request_id)
	data, merr := json.marshal(page.rows, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "failed to encode the response"), req.request_id)
	return respond_list(string(data), contracts.API_Page{limit = len(page.rows), next_cursor = page.next_cursor, has_more = page.has_more}, req.request_id, auth_ctx_server_time(req))
}
