package http

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import auth_service "odin_test:hub/service/auth"
import domain "odin_test:hub/domain"
import skill_service "odin_test:hub/service/skill"

// Skills_Handlers serves the owner skill catalog (docs/plans/skills-catalog-and-usage.md
// §3.2): built-in skills (contracts.AGENT_SCAFFOLD_SKILLS), memory-backed skills
// and the owner's catalog skills. Every route needs user auth (session or OIDC);
// agent instance tokens are refused by require_auth. Built-in detail keeps the
// SEARCH-5 viewer's {slug, content} fields.
Skills_Handlers :: struct {
	auth:   ^auth_service.Auth_Service,
	skills: ^skill_service.Skill_Service,
}

// GET /api/v1/skills?source=&status=&installed=true&q=&cursor=&limit=
list_skills_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	limit := query_int(req.query, "limit", skill_service.SKILL_LIST_DEFAULT_LIMIT)
	page, err := skill_service.list_skills(h.skills, auth, skill_service.Skill_List_Input{
		source    = query_value(req.query, "source"),
		status    = query_value(req.query, "status"),
		installed = query_value(req.query, "installed") == "true",
		query     = query_value(req.query, "q"),
		cursor    = query_value(req.query, "cursor"),
		limit     = limit,
	})
	if err.code != .None do return respond_error(err, req.request_id)
	data, merr := json.marshal(page.rows, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "failed to encode the response"), req.request_id)
	return respond_list(string(data), contracts.API_Page{limit = len(page.rows), next_cursor = page.next_cursor, has_more = page.has_more}, req.request_id, auth_ctx_server_time(req))
}

// GET /api/v1/skills/<slug>[?revision=N] -> Skill_Detail. A built-in keeps
// {slug, content}; catalog and memory skills carry their sealed fields.
skill_detail_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	slug := path_part(req.path, 4)
	if h.skills == nil {
		// Compiled-skill lookup only (graphs without a catalog service).
		content, found := skill_content_by_slug(slug)
		if !found do return respond_error(domain.domain_error(.Not_Found, "skill not found"), req.request_id)
		return respond_success_typed(contracts.Skill_Detail{slug = slug, content = content, source = contracts.SKILL_SOURCE_WIRE[.Builtin], status = contracts.SKILL_STATUS_WIRE[.Active], installs = {}}, req.request_id, auth_ctx_server_time(req))
	}
	revision: i64 = 0
	if raw := query_value(req.query, "revision"); raw != "" {
		n, parsed := strconv.parse_i64_of_base(raw, 10)
		if !parsed || n < 1 do return respond_error(domain.domain_error(.Validation_Failed, "revision must be a positive integer"), req.request_id)
		revision = n
	}
	detail, found, err := skill_service.get_skill(h.skills, auth, slug, revision)
	if !found do return respond_error(err, req.request_id)
	return respond_success_typed(detail, req.request_id, auth_ctx_server_time(req))
}

// POST /api/v1/skills -> 201 Skill_Detail.
create_skill_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	obj, parse_err := skill_request_object(req.body)
	if parse_err.code != .None do return respond_error(parse_err, req.request_id)
	input, input_err := skill_write_input(obj)
	if input_err.code != .None do return respond_error(input_err, req.request_id)
	// Optional `install` object: create and install in one call (§3.2). The
	// install is validated before anything is created.
	detail: contracts.Skill_Detail
	created: bool
	err: domain.Domain_Error
	if raw, has_install := obj["install"]; has_install && !json_is_null(raw) {
		install_obj, is_obj := raw.(json.Object)
		if !is_obj do return respond_error(domain.domain_error(.Validation_Failed, "install must be an object"), req.request_id)
		install, install_err := skill_install_input(install_obj)
		if install_err.code != .None do return respond_error(install_err, req.request_id)
		detail, created, err = skill_service.create_skill_with_install(h.skills, auth, input, install)
	} else {
		detail, created, err = skill_service.create_skill(h.skills, auth, input)
	}
	if !created do return respond_error(err, req.request_id)
	return respond_success_typed(detail, req.request_id, auth_ctx_server_time(req), 201)
}

// PATCH /api/v1/skills/<slug> {expected_revision, title?, description?, body?, files?}
patch_skill_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	obj, parse_err := skill_request_object(req.body)
	if parse_err.code != .None do return respond_error(parse_err, req.request_id)
	for key in ([]string{"slug", "source"}) {
		if _, present := obj[key]; present do return respond_error(domain.domain_error(.Validation_Failed, "a skill's name and source cannot change"), req.request_id)
	}
	input, input_err := skill_write_input(obj)
	if input_err.code != .None do return respond_error(input_err, req.request_id)
	detail, updated, err := skill_service.update_skill(h.skills, auth, path_part(req.path, 4), input)
	if !updated do return respond_error(err, req.request_id)
	return respond_success_typed(detail, req.request_id, auth_ctx_server_time(req))
}

// POST /api/v1/skills/<slug>/archive
archive_skill_handler :: proc(ctx: rawptr, req: Request) -> Response {
	return skill_status_handler(ctx, req, .Archived)
}

// POST /api/v1/skills/<slug>/restore
restore_skill_handler :: proc(ctx: rawptr, req: Request) -> Response {
	return skill_status_handler(ctx, req, .Active)
}

@(private = "file")
skill_status_handler :: proc(ctx: rawptr, req: Request, status: contracts.Skill_Status) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	detail, done, err := skill_service.set_skill_status(h.skills, auth, path_part(req.path, 4), status)
	if !done do return respond_error(err, req.request_id)
	return respond_success_typed(detail, req.request_id, auth_ctx_server_time(req))
}

// GET /api/v1/skills/<slug>/revisions -> [Skill_Revision_Summary], newest first.
list_skill_revisions_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Skills_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	revs, err := skill_service.list_skill_revisions(h.skills, auth, path_part(req.path, 4))
	if err.code != .None do return respond_error(err, req.request_id)
	data, merr := json.marshal(revs, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "failed to encode the response"), req.request_id)
	return respond_list(string(data), contracts.API_Page{limit = len(revs)}, req.request_id, auth_ctx_server_time(req))
}

// skill_request_object parses a request body as one JSON object, with integers
// kept as json.Integer so expected_revision is validated exactly.
skill_request_object :: proc(body: string) -> (json.Object, domain.Domain_Error) {
	parsed, perr := json.parse_string(body, allocator = context.temp_allocator, parse_integers = true)
	if perr != nil do return nil, domain.domain_error(.Validation_Failed, "request body must be a JSON object")
	obj, is_obj := parsed.(json.Object)
	if !is_obj do return nil, domain.domain_error(.Validation_Failed, "request body must be a JSON object")
	return obj, {}
}

@(private = "file")
skill_write_input :: proc(obj: json.Object) -> (in_: skill_service.Skill_Write_Input, err: domain.Domain_Error) {
	read :: proc(obj: json.Object, key: string, out: ^string) -> (present: bool, err: domain.Domain_Error) {
		raw, found := obj[key]
		if !found do return false, {}
		if _, is_null := raw.(json.Null); is_null do return false, {}
		s, is_string := raw.(json.String)
		if !is_string do return false, domain.domain_error(.Validation_Failed, strings.concatenate({key, " must be a string"}, context.temp_allocator))
		out^ = string(s)
		return true, {}
	}
	fields := [?]struct{key: string, out: ^string, has: ^bool}{
		{"slug", &in_.slug, nil},
		{"source", &in_.source, nil},
		{"title", &in_.title, &in_.has_title},
		{"description", &in_.description, &in_.has_description},
		{"body", &in_.body, &in_.has_body},
		{"files", &in_.files, &in_.has_files},
	}
	for f in fields {
		present, read_err := read(obj, f.key, f.out)
		if read_err.code != .None do return in_, read_err
		if f.has != nil do f.has^ = present
	}
	if raw, found := obj["expected_revision"]; found {
		n, is_int := raw.(json.Integer)
		if !is_int || n < 1 do return in_, domain.domain_error(.Validation_Failed, "expected_revision must be a positive integer")
		in_.expected_revision = i64(n)
		in_.has_expected_revision = true
	}
	return in_, {}
}

// skill_content_by_slug is the pure lookup over the compiled-in skill set.
skill_content_by_slug :: proc(slug: string) -> (string, bool) {
	for skill in contracts.AGENT_SCAFFOLD_SKILLS {
		if skill.slug == slug do return skill.content, true
	}
	return "", false
}
