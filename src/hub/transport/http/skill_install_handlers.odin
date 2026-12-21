package http

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import skill_service "odin_test:hub/service/skill"

// Skill installs and the effective set (docs/plans/skills-catalog-and-usage.md
// §2.4, §3.2, ticket T2b). Served by Skills_Handlers; every route needs user
// auth (require_auth refuses agent instance tokens).

// GET /api/v1/skill-installs?skill=&scope_kind=&scope_id= -> [Skill_Install]
list_skill_installs_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	rows, err := skill_service.list_skill_installs(h.skills, auth,
		query_value(req.query, "skill"), query_value(req.query, "scope_kind"), query_value(req.query, "scope_id"))
	if err.code != .None do return respond_error(err, req.request_id)
	data, merr := json.marshal(rows, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "failed to encode the response"), req.request_id)
	return respond_list(string(data), contracts.API_Page{limit = len(rows)}, req.request_id, auth_ctx_server_time(req))
}

// PUT /api/v1/skill-installs {slug, scope_kind, scope_id, enabled?, pinned_revision?}
// -> 201 Skill_Install when a new install was created, 200 when one was updated.
put_skill_install_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	obj, parse_err := skill_request_object(req.body)
	if parse_err.code != .None do return respond_error(parse_err, req.request_id)
	input, input_err := skill_install_input(obj)
	if input_err.code != .None do return respond_error(input_err, req.request_id)
	install, created, err := skill_service.put_skill_install(h.skills, auth, input)
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(install, req.request_id, auth_ctx_server_time(req), 201 if created else 200)
}

// DELETE /api/v1/skill-installs/<install_id> -> the deleted Skill_Install.
delete_skill_install_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	deleted, found, err := skill_service.delete_skill_install(h.skills, auth, path_part(req.path, 4))
	if !found do return respond_error(err, req.request_id)
	return respond_success_typed(deleted, req.request_id, auth_ctx_server_time(req))
}

// GET /api/v1/skill-effective?agent_id=&project_id= -> Skill_Effective.
skill_effective_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	effective, err := skill_service.get_skill_effective(h.skills, auth, query_value(req.query, "agent_id"), query_value(req.query, "project_id"))
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(effective, req.request_id, auth_ctx_server_time(req))
}

json_is_null :: proc(v: json.Value) -> bool {
	_, is_null := v.(json.Null)
	return is_null
}

// skill_install_input reads an install object (PUT body or the install of a
// create). enabled defaults to true and pinned_revision to 0; null counts as
// absent. The object must come from skill_request_object (integers parsed).
skill_install_input :: proc(obj: json.Object) -> (in_: skill_service.Skill_Install_Input, err: domain.Domain_Error) {
	strings_ := [?]struct{key: string, out: ^string}{
		{"slug", &in_.slug},
		{"scope_kind", &in_.scope_kind},
		{"scope_id", &in_.scope_id},
	}
	for f in strings_ {
		raw, found := obj[f.key]
		if !found || json_is_null(raw) do continue
		s, is_string := raw.(json.String)
		if !is_string do return in_, domain.domain_error(.Validation_Failed, strings.concatenate({f.key, " must be a string"}, context.temp_allocator))
		f.out^ = string(s)
	}
	if raw, found := obj["enabled"]; found && !json_is_null(raw) {
		b, is_bool := raw.(json.Boolean)
		if !is_bool do return in_, domain.domain_error(.Validation_Failed, "enabled must be a boolean")
		in_.enabled = bool(b)
		in_.has_enabled = true
	}
	if raw, found := obj["pinned_revision"]; found && !json_is_null(raw) {
		n, is_int := raw.(json.Integer)
		if !is_int || n < 0 do return in_, domain.domain_error(.Validation_Failed, "pinned_revision must be a non-negative integer")
		in_.pinned_revision = i64(n)
	}
	if in_.scope_kind == "" do return in_, domain.domain_error(.Validation_Failed, "scope_kind is required")
	return in_, {}
}
