package http

// Agent skill reads (docs/plans/skills-catalog-and-usage.md §3.4): `ham-ctl
// skill list|show` inside a Bridge-launched agent, relayed by the bridge as
// agent.skill.list / agent.skill.show. Both are read-only. Agents cannot
// install or author catalog skills (REQ-SKILL-9): no write route exists here,
// and the owner REST routes refuse instance tokens. Sealed fields are returned
// as stored; ham-ctl opens them with the bridge keyring, as for memories.

import "core:encoding/json"
import "core:fmt"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import skill_service "odin_test:hub/service/skill"
import jsonx "odin_test:lib/jsonx"

// POST /api/v1/agent-actions/skill/list
// params: {installed?, source?, status?, q?, cursor?, limit?} -> [Skill_Summary]
agent_action_skill_list_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, inst, ok, resp := require_instance_action_auth(h, req)
	if !ok do return resp
	if h.skills == nil do return respond_error(domain.domain_error(.Internal_Error, "skill catalog is not configured"), req.request_id)
	params := json_object_raw(req.body, "params")
	installed, _ := jsonx.extract_bool_literal(params, "installed", true)
	page, err := skill_service.list_skills(h.skills, auth, skill_service.Skill_List_Input{
		source    = json_string(params, "source"),
		status    = json_string(params, "status"),
		installed = installed,
		query     = json_string(params, "q"),
		cursor    = json_string(params, "cursor"),
		limit     = json_int(params, "limit", skill_service.SKILL_LIST_DEFAULT_LIMIT),
	})
	if err.code != .None do return respond_error(err, req.request_id)
	publish_agent_action(h, inst, "skill_list", "listed skills")
	data, merr := json.marshal(page.rows, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "failed to encode the response"), req.request_id)
	return respond_list(string(data), contracts.API_Page{limit = len(page.rows), next_cursor = page.next_cursor, has_more = page.has_more}, req.request_id, auth_ctx_server_time(req))
}

// POST /api/v1/agent-actions/skill/show  params: {slug, revision?} -> Skill_Detail
agent_action_skill_show_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, inst, ok, resp := require_instance_action_auth(h, req)
	if !ok do return resp
	if h.skills == nil do return respond_error(domain.domain_error(.Internal_Error, "skill catalog is not configured"), req.request_id)
	params := json_object_raw(req.body, "params")
	slug := json_string(params, "slug")
	if slug == "" do slug = json_string(params, "name")
	if slug == "" do return respond_error(domain.domain_error(.Validation_Failed, "slug is required"), req.request_id)
	revision := json_int(params, "revision", 0)
	if revision < 0 do return respond_error(domain.domain_error(.Validation_Failed, "revision must be a positive integer"), req.request_id)
	detail, found, err := skill_service.get_skill(h.skills, auth, slug, i64(revision))
	if !found do return respond_error(err, req.request_id)
	publish_agent_action(h, inst, "skill_show", fmt.tprintf("opened skill %s", detail.slug))
	return respond_success_typed(detail, req.request_id, auth_ctx_server_time(req))
}
