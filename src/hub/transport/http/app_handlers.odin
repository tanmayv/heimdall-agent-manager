package http

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import apps "odin_test:hub/service/apps"
import auth_service "odin_test:hub/service/auth"
import shell_session_svc "odin_test:hub/service/shell_session"
import jsonx "odin_test:lib/jsonx"

// Apps & Scripts (docs/apps-api.md): owner-only, behind the `apps` experiment. The service decides
// access (app_authorize); a handler compares no owners. Secret links are all the sharing there is.

App_Handlers :: struct {
	auth:        ^auth_service.Auth_Service,
	apps:        ^apps.Service,
	shells:      ^shell_session_svc.Shell_Session_Service, // a run's output
	experiments: ^iface.Experiment_Repository,
	hosts:       domain.App_Hosts, // empty: apps have no addresses
}

@(private = "file")
APP_RUNS_MAX :: 200

@(private = "file")
App_Call :: struct {
	h:    ^App_Handlers,
	req:  Request,
	auth: contracts.Auth_Context,
}

@(private = "file")
app_call :: proc(ctx: rawptr, req: Request) -> (c: App_Call, refused: Response, ok: bool) {
	c = {h = (^App_Handlers)(ctx), req = req}
	c.auth, ok, refused = require_auth_any(c.h.auth, req)
	if !ok do return
	ok, refused = require_experiment_enabled(c.h.experiments, c.auth.user_id, domain.APPS_EXPERIMENT_KEY, req.request_id)
	return
}

@(private = "file")
app_failed :: proc(c: ^App_Call, err: domain.Domain_Error) -> Response {
	return respond_error(err, c.req.request_id)
}

@(private = "file")
app_reply :: proc(c: ^App_Call, value: $T, status := 200) -> Response {
	return respond_success_typed(value, c.req.request_id, auth_ctx_server_time(c.req), status)
}

// app_body reads a JSON object whose members are all known; an empty body is an empty object. An unknown
// member is refused, so a misspelt one is never ignored.
@(private = "file")
app_body :: proc(c: ^App_Call, out: ^$T, names: ..string) -> (refused: Response, ok: bool) {
	if strings.trim_space(c.req.body) == "" do return {}, true
	bad := domain.domain_error(.Validation_Failed, "the body must be a JSON object with only the documented fields")
	value, parsed := jsonx.parse_body(c.req.body, context.temp_allocator)
	object, is_object := value.(json.Object)
	if !parsed || !is_object || strings.index_byte(c.req.body, 0) >= 0 do return app_failed(c, bad), false
	next: for key in object {
		for name in names do if name == key do continue next
		return app_failed(c, bad), false
	}
	if json.unmarshal_string(c.req.body, out, .JSON, context.temp_allocator) != nil do return app_failed(c, bad), false
	return {}, true
}

@(private = "file")
app_env_of :: proc(c: ^App_Call) -> (app: domain.App, env: domain.App_Env, refused: Response, ok: bool) {
	err: domain.Domain_Error
	app, env, err = apps.find_env(c.h.apps, c.auth, path_part(c.req.path, 4), path_part(c.req.path, 6))
	if err.code != .None do return app, env, app_failed(c, err), false
	return app, env, {}, true
}

// ── Wire ──

@(private = "file")
App_Wire :: struct {
	app_id, project_id, slug, name, description, state, manifest_path: string,
	deleting:       bool `json:"deleting,omitempty"`,
	release:        App_Release_Wire,
	newest_version: Maybe(App_Version_Wire),
	checked_at:     string,
	check_error:    string,
	envs:           []App_Env_Wire,
	created_at:     string,
	updated_at:     string,
}

@(private = "file")
App_Release_Wire :: struct {kind, ref: string}

@(private = "file")
App_Version_Wire :: struct {
	version_id: string,
	number:     int,
	commit, source_ref, manifest_hash, created_at: string,
	newest:     bool,
}

@(private = "file")
App_Env_Wire :: struct {
	env_id, name, url_label, url, desired: string, // url is "" while apps have no addresses
	status:           string, // of the newest run of the app; "stopped" when it never ran
	update_available: bool,
	run:              Maybe(App_Run_Wire),
	bindings:         []App_Binding_Wire,
	granted_on:       []string,
}

@(private = "file")
App_Binding_Wire :: struct {role, bridge_id: string}

@(private = "file")
App_Actor_Wire :: struct {kind, id: string}

@(private = "file")
App_Run_Wire :: struct {
	run_id, app_id, env_id, version_id, script, source, commit, status, desired, reason, reason_detail, bridge_id: string,
	dirty:      bool,
	inputs:     json.Value,
	exit_code:  Maybe(int),
	started_by: App_Actor_Wire,
	stopped_by: Maybe(App_Actor_Wire),
	created_at, started_at, finished_at: string,
	processes:  []App_Process_Wire,
}

@(private = "file")
App_Process_Wire :: struct {
	name, role, bridge_id, session_id, status: string,
	restart_count: int,
	exit_code:     Maybe(int),
	started_at, finished_at: string,
}

@(private = "file")
app_version_wire :: proc(v: domain.App_Version, newest: bool) -> App_Version_Wire {
	return {string(v.version_id), v.number, v.commit_sha, v.source_ref, v.manifest_hash, v.created_at, newest}
}

@(private = "file")
app_actor_wire :: proc(a: domain.App_Actor) -> App_Actor_Wire {
	return {domain.APP_ACTOR_KIND_NAMES[a.kind], a.id}
}

@(private = "file")
app_run_wire :: proc(r: domain.App_Run, processes: []domain.App_Process = nil) -> (w: App_Run_Wire) {
	w = {
		run_id = string(r.run_id), app_id = string(r.app_id), env_id = string(r.env_id), version_id = string(r.version_id), script = r.script,
		source = domain.APP_RUN_SOURCE_NAMES[r.source], commit = r.commit_sha, status = domain.APP_RUN_STATUS_NAMES[r.status],
		desired = domain.APP_DESIRED_STATE_NAMES[r.desired], reason = r.reason, reason_detail = r.reason_detail, bridge_id = string(r.bridge_id),
		dirty = r.dirty, exit_code = r.exit_code, started_by = app_actor_wire(r.started_by),
		created_at = r.created_at, started_at = r.started_at, finished_at = r.finished_at,
	}
	if r.stopped_by.id != "" do w.stopped_by = app_actor_wire(r.stopped_by)
	// Stored inputs never hold a secret.
	w.inputs, _ = jsonx.parse_body(r.inputs_json if r.inputs_json != "" else "{}", context.temp_allocator)
	w.processes = make([]App_Process_Wire, len(processes), context.temp_allocator)
	for p, i in processes {
		w.processes[i] = {p.name, p.role, string(p.bridge_id), p.session_id, domain.APP_PROCESS_STATUS_NAMES[p.status], p.restart_count, p.exit_code, p.started_at, p.finished_at}
	}
	return
}

@(private = "file")
app_wire :: proc(h: ^App_Handlers, view: apps.App_View) -> (w: App_Wire) {
	a := view.app
	w = {
		app_id = string(a.app_id), project_id = string(a.project_id), slug = a.slug, name = a.name, description = a.description,
		state = domain.APP_STATE_NAMES[a.state], deleting = a.deleting, manifest_path = a.manifest_path,
		release = {domain.APP_RELEASE_KIND_NAMES[a.release_kind], a.release_ref},
		checked_at = a.checked_at, check_error = a.check_error, created_at = a.created_at, updated_at = a.updated_at,
	}
	if newest, known := view.newest.?; known do w.newest_version = app_version_wire(newest, true)
	w.envs = make([]App_Env_Wire, len(view.envs), context.temp_allocator)
	for e, i in view.envs {
		out := &w.envs[i]
		out^ = {
			env_id = string(e.env.env_id), name = domain.APP_ENV_NAMES[e.env.name], url_label = e.env.url_label,
			desired = domain.APP_DESIRED_STATE_NAMES[e.env.desired_state], status = domain.APP_RUN_STATUS_NAMES[.Stopped], update_available = e.update_available,
		}
		if origin := domain.app_origin(h.hosts, e.env.url_label); origin != "" do out.url = strings.concatenate({origin, "/"}, context.temp_allocator)
		if run, ran := e.run.?; ran {
			out.run = app_run_wire(run)
			out.status = domain.APP_RUN_STATUS_NAMES[run.status]
		}
		out.bindings = make([]App_Binding_Wire, len(e.bindings), context.temp_allocator)
		for b, j in e.bindings do out.bindings[j] = {b.role, string(b.bridge_id)}
		out.granted_on = make([]string, len(e.granted_on), context.temp_allocator)
		for g, j in e.granted_on do out.granted_on[j] = string(g.bridge_id)
	}
	return
}

// ── Apps ──

// GET /api/v1/apps[?project_id=]
apps_list_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	views, err := apps.list_apps(c.h.apps, c.auth, domain.Project_ID(query_value(req.query, "project_id")))
	if err.code != .None do return app_failed(&c, err)
	out := make([]App_Wire, len(views), context.temp_allocator)
	for view, i in views do out[i] = app_wire(c.h, view)
	return app_reply(&c, struct {apps: []App_Wire, count: int}{out, len(out)})
}

// POST /api/v1/apps
app_create_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: struct {project_id, name, description, manifest_path: string, release: App_Release_Wire}
	if refused, ok = app_body(&c, &body, "project_id", "name", "description", "manifest_path", "release"); !ok do return refused
	app, err := apps.create_app(c.h.apps, c.auth, {domain.Project_ID(body.project_id), body.name, body.description, body.manifest_path, body.release.kind, body.release.ref})
	if err.code != .None do return app_failed(&c, err)
	return app_show(&c, string(app.app_id), 201)
}

@(private = "file")
app_show :: proc(c: ^App_Call, ref: string, status := 200) -> Response {
	view, err := apps.get_app(c.h.apps, c.auth, ref)
	if err.code != .None do return app_failed(c, err)
	return app_reply(c, app_wire(c.h, view), status)
}

// GET /api/v1/apps/{app}
app_get_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	return app_show(&c, path_part(req.path, 4))
}

// PATCH /api/v1/apps/{app}
app_update_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: struct {name, description: Maybe(string), release: App_Release_Wire}
	if refused, ok = app_body(&c, &body, "name", "description", "release"); !ok do return refused
	app, err := apps.update_app(c.h.apps, c.auth, path_part(req.path, 4), {body.name, body.description, body.release.kind, body.release.ref})
	if err.code != .None do return app_failed(&c, err)
	return app_show(&c, string(app.app_id))
}

// GET /api/v1/apps/{app}/versions
app_versions_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	versions, newest, err := apps.list_versions(c.h.apps, c.auth, path_part(req.path, 4))
	if err.code != .None do return app_failed(&c, err)
	out := make([]App_Version_Wire, len(versions), context.temp_allocator)
	for v, i in versions do out[i] = app_version_wire(v, v.version_id == newest)
	return app_reply(&c, struct {versions: []App_Version_Wire, count: int}{out, len(out)})
}

// ── Environments ──

// PUT and DELETE /api/v1/apps/{app}/envs/{env}/bindings/{role}
app_binding_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: struct {bridge_id: string}
	if req.method == "PUT" {
		if refused, ok = app_body(&c, &body, "bridge_id"); !ok do return refused
		if body.bridge_id == "" do return app_failed(&c, domain.domain_error(.Validation_Failed, "bridge_id is required"))
	}
	app, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	if err := apps.bind(c.h.apps, c.auth, env.env_id, path_part(req.path, 8), domain.Bridge_ID(body.bridge_id)); err.code != .None do return app_failed(&c, err)
	return app_show(&c, string(app.app_id))
}

// GET and POST /api/v1/apps/{app}/envs/{env}/grants, POST .../grants/revoke
app_grants_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: struct {bridge_id, sealed: string}
	if req.method == "POST" {
		if refused, ok = app_body(&c, &body, "bridge_id", "sealed"); !ok do return refused
	}
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	if req.method == "POST" {
		if err := apps.put_grant(c.h.apps, c.auth, env.env_id, domain.Bridge_ID(body.bridge_id), path_part(req.path, 8) == "revoke", body.sealed); err.code != .None do return app_failed(&c, err)
	}
	views, err := apps.grant_status(c.h.apps, c.auth, env.env_id)
	if err.code != .None do return app_failed(&c, err)
	Grant_Wire :: struct {bridge_id, granted_at, state: string}
	out := make([]Grant_Wire, len(views), context.temp_allocator)
	for v, i in views do out[i] = {string(v.bridge_id), v.granted_at, v.state}
	return app_reply(&c, struct {grants: []Grant_Wire}{out})
}

// POST /api/v1/apps/{app}/envs/{env}/check
app_check_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	look, err := apps.check_now(c.h.apps, c.auth, env.env_id)
	if err.code != .None do return app_failed(&c, err)
	return app_reply(&c, struct {found: bool, version_id, commit, reason, message: string}{look.reason == "", string(look.version_id), look.commit_sha, look.reason, look.message})
}

// GET /api/v1/apps/{app}/envs/{env}/package[?commit=]
app_package_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	p, commit, known, err := apps.get_package(c.h.apps, c.auth, env.env_id, query_value(req.query, "commit"))
	if err.code != .None do return app_failed(&c, err)
	Script_Wire :: struct {
		name, role:      string,
		needs, secrets, volumes: []string,
		inputs:          json.Value, // the manifest's list
		timeout_seconds: int,
		stops_app:       bool,
	}
	scripts := make([]Script_Wire, len(p.scripts), context.temp_allocator)
	for s, i in p.scripts {
		scripts[i] = {s.name, s.role, s.needs, s.secrets, s.volumes, nil, s.timeout_seconds, s.stops_app}
		scripts[i].inputs, _ = jsonx.parse_body(s.inputs if s.inputs != "" else "[]", context.temp_allocator)
	}
	return app_reply(&c, struct {known: bool, commit: string, processes: []apps.Package_Process, scripts: []Script_Wire}{known, commit, p.processes, scripts})
}

@(private = "file")
app_started :: proc(c: ^App_Call, run: domain.App_Run, note: string, err: domain.Domain_Error) -> Response {
	if err.code != .None do return app_failed(c, err)
	return app_reply(c, struct {run: App_Run_Wire, note: string}{app_run_wire(run), note}, 202)
}

// POST /api/v1/apps/{app}/envs/{env}/start and .../restart
app_start_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: struct {version: int, commit: string}
	if refused, ok = app_body(&c, &body, "version", "commit"); !ok do return refused
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	run, note, err := apps.run_app(c.h.apps, c.auth, {env.env_id, body.version, body.commit}, path_part(req.path, 7) == "restart")
	return app_started(&c, run, note, err)
}

// POST /api/v1/apps/{app}/envs/{env}/rollback
app_rollback_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: struct {version: int}
	if refused, ok = app_body(&c, &body, "version"); !ok do return refused
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	run, err := apps.rollback(c.h.apps, c.auth, env.env_id, body.version)
	return app_started(&c, run, "", err)
}

// POST /api/v1/apps/{app}/envs/{env}/stop
app_stop_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	app, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	if err := apps.stop_app(c.h.apps, c.auth, env.env_id); err.code != .None do return app_failed(&c, err)
	return app_show(&c, string(app.app_id))
}

// POST /api/v1/apps/{app}/envs/{env}/scripts/{script}/runs
app_script_run_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	// inputs is JSON text: the service checks exactly what was sent, and an input may be named "token",
	// which authentication refuses as a member of a body.
	body: struct {inputs: string, version: int, commit: string}
	if refused, ok = app_body(&c, &body, "inputs", "version", "commit"); !ok do return refused
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	run, note, err := apps.run_script(c.h.apps, c.auth, {env.env_id, body.version, body.commit}, path_part(req.path, 8), body.inputs if body.inputs != "" else "{}")
	return app_started(&c, run, note, err)
}

// GET /api/v1/apps/{app}/envs/{env}/runs[?limit=]
app_runs_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	runs, err := apps.list_runs(c.h.apps, c.auth, env.env_id, clamp(query_int(req.query, "limit", 50), 1, APP_RUNS_MAX))
	if err.code != .None do return app_failed(&c, err)
	out := make([]App_Run_Wire, len(runs), context.temp_allocator)
	for run, i in runs do out[i] = app_run_wire(run)
	return app_reply(&c, struct {runs: []App_Run_Wire, count: int}{out, len(out)})
}

// ── Secrets and volumes (docs/app-data.md) ──

@(private = "file")
App_Secret_Source_Wire :: struct {app_id, env_id, name: string}

@(private = "file")
App_Secret_Info_Wire :: struct {
	name:       string,
	version:    int,
	set:        bool,
	from:       Maybe(App_Secret_Source_Wire),
	changed_by: App_Actor_Wire,
	changed_at: string,
}

// No value and no ciphertext: a secret is written, never read.
@(private = "file")
app_secret_wire :: proc(info: apps.Secret_Info) -> (w: App_Secret_Info_Wire) {
	w = {name = info.name, version = info.version, set = info.set, changed_by = app_actor_wire(info.changed_by), changed_at = info.changed_at}
	if info.from_env_id != "" do w.from = App_Secret_Source_Wire{string(info.from_app_id), string(info.from_env_id), info.from_name}
	return
}

// GET /api/v1/apps/{app}/envs/{env}/secrets
app_secrets_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	list, err := apps.list_secrets(c.h.apps, c.auth, env.env_id)
	if err.code != .None do return app_failed(&c, err)
	out := make([]App_Secret_Info_Wire, len(list), context.temp_allocator)
	for info, i in list do out[i] = app_secret_wire(info)
	return app_reply(&c, struct {secrets: []App_Secret_Info_Wire, count: int}{out, len(out)})
}

// PUT and DELETE /api/v1/apps/{app}/envs/{env}/secrets/{name}
app_secret_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: struct {sealed, from_env_id, from_name: string}
	if req.method == "PUT" {
		if refused, ok = app_body(&c, &body, "sealed", "from_env_id", "from_name"); !ok do return refused
	}
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	name := path_part(req.path, 8)
	info: apps.Secret_Info
	err: domain.Domain_Error
	switch {
	case req.method == "DELETE":
		info, err = apps.remove_secret(c.h.apps, c.auth, env.env_id, name)
	case body.from_env_id != "" || body.from_name != "":
		info, err = apps.put_secret_reference(c.h.apps, c.auth, env.env_id, name, domain.App_Env_ID(body.from_env_id), body.from_name, body.sealed)
	case:
		info, err = apps.put_secret(c.h.apps, c.auth, env.env_id, name, body.sealed)
	}
	if err.code != .None do return app_failed(&c, err)
	return app_reply(&c, app_secret_wire(info))
}

// GET /api/v1/apps/{app}/envs/{env}/volumes
app_volumes_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	return app_volumes_show(&c, env.env_id)
}

@(private = "file")
app_volumes_show :: proc(c: ^App_Call, env_id: domain.App_Env_ID) -> Response {
	volumes, err := apps.list_volumes(c.h.apps, c.auth, env_id)
	if err.code != .None do return app_failed(c, err)
	Volume_Wire :: struct {volume_id, env_id, name, bridge_id, state, created_at, updated_at: string}
	out := make([]Volume_Wire, len(volumes), context.temp_allocator)
	for v, i in volumes do out[i] = {string(v.volume_id), string(v.env_id), v.name, string(v.bridge_id), domain.APP_VOLUME_STATE_NAMES[v.state], v.created_at, v.updated_at}
	return app_reply(c, struct {volumes: []Volume_Wire, count: int}{out, len(out)})
}

// POST /api/v1/apps/{app}/envs/{env}/volumes/{volume}/delete {confirm, sealed}
app_volume_delete_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: struct {confirm, sealed: string}
	if refused, ok = app_body(&c, &body, "confirm", "sealed"); !ok do return refused
	_, env, env_refused, found := app_env_of(&c)
	if !found do return env_refused
	if err := apps.delete_volume(c.h.apps, c.auth, env.env_id, domain.App_Volume_ID(path_part(req.path, 8)), body.confirm, body.sealed); err.code != .None do return app_failed(&c, err)
	return app_volumes_show(&c, env.env_id)
}

// ── Secret links (docs/app-links.md) ──

@(private = "file")
App_Link_Wire :: struct {
	link_id, env_id, state: string,
	created_by: App_Actor_Wire,
	created_at, expires_at, revoked_at, last_opened_at: string, // expires_at "" is until revoked
}

@(private = "file")
app_link_wire :: proc(l: domain.App_Link, state: domain.App_Link_State) -> App_Link_Wire {
	return {string(l.link_id), string(l.env_id), domain.APP_LINK_STATE_NAMES[state], app_actor_wire(l.created_by), l.created_at, l.expires_at, l.revoked_at, l.last_opened_at}
}

// app_link_url is the only place a token leaves the Hub, once.
app_link_url :: proc(hosts: domain.App_Hosts, label, token: string) -> string {
	return strings.concatenate({domain.app_origin(hosts, label), APP_LINK_PATH, "#", token}, context.temp_allocator)
}

APP_LINK_NO_HOSTS_MESSAGE :: "apps have no addresses on this Hub, so there is nothing to link to"

// GET and POST /api/v1/apps/{app}/envs/{env}/links
app_links_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	ref, env := path_part(req.path, 4), path_part(req.path, 6)
	if req.method == "GET" {
		views, err := apps.list_links(c.h.apps, c.auth, ref, env)
		if err.code != .None do return app_failed(&c, err)
		out := make([]App_Link_Wire, len(views), context.temp_allocator)
		for v, i in views do out[i] = app_link_wire(v.link, v.state)
		return app_reply(&c, struct {links: []App_Link_Wire, count: int}{out, len(out)})
	}
	body: struct {expires_in_hours: Maybe(int)}
	if refused, ok = app_body(&c, &body, "expires_in_hours"); !ok do return refused
	hours, given := body.expires_in_hours.?
	if given && hours == 0 do hours = -1 // only leaving it out means until revoked
	// Who may not make one learns only that.
	if c.h.hosts.suffix == "" {
		if err := apps.may_share(c.h.apps, c.auth, ref); err.code != .None do return app_failed(&c, err)
		return app_failed(&c, domain.domain_error(.Conflict, APP_LINK_NO_HOSTS_MESSAGE))
	}
	link, label, token, err := apps.create_link(c.h.apps, c.auth, ref, env, hours)
	if err.code != .None do return app_failed(&c, err)
	resp := app_reply(&c, struct {link: App_Link_Wire, url: string}{app_link_wire(link, .Active), app_link_url(c.h.hosts, label, token)}, 201)
	resp.sensitive = true
	return resp
}

// GET /api/v1/apps/{app}/envs/{env}/links/audit
app_link_audit_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	events, err := apps.link_audit(c.h.apps, c.auth, path_part(req.path, 4), path_part(req.path, 6))
	if err.code != .None do return app_failed(&c, err)
	Event_Wire :: struct {link_id, action: string, actor: App_Actor_Wire, client_ip, at: string}
	out := make([]Event_Wire, len(events), context.temp_allocator)
	for e, i in events do out[i] = {string(e.link_id), domain.APP_LINK_ACTION_NAMES[e.action], {e.actor_kind, e.actor_id}, e.client_ip, e.at}
	return app_reply(&c, struct {events: []Event_Wire, count: int}{out, len(out)})
}

// POST /api/v1/apps/{app}/envs/{env}/links/{link}/revoke
app_link_revoke_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	if err := apps.revoke_link(c.h.apps, c.auth, path_part(req.path, 4), path_part(req.path, 6), domain.App_Link_ID(path_part(req.path, 8))); err.code != .None do return app_failed(&c, err)
	return app_reply(&c, struct {revoked: bool}{true})
}

// POST /api/v1/app-links/off
app_links_off_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	count, err := apps.turn_off_links(c.h.apps, c.auth)
	if err.code != .None do return app_failed(&c, err)
	return app_reply(&c, struct {revoked: int}{count})
}

// ── Runs ──

// GET /api/v1/app-runs/{run}
app_run_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	return app_run_show(&c)
}

@(private = "file")
app_run_show :: proc(c: ^App_Call) -> Response {
	run, processes, err := apps.get_run(c.h.apps, c.auth, domain.App_Run_ID(path_part(c.req.path, 4)))
	if err.code != .None do return app_failed(c, err)
	return app_reply(c, app_run_wire(run, processes))
}

// POST /api/v1/app-runs/{run}/stop
app_run_stop_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	if err := apps.stop_run(c.h.apps, c.auth, domain.App_Run_ID(path_part(req.path, 4))); err.code != .None do return app_failed(&c, err)
	return app_run_show(&c)
}

// POST /api/v1/app-runs/{run}/inputs {sealed}
app_run_input_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: struct {sealed: string}
	if refused, ok = app_body(&c, &body, "sealed"); !ok do return refused
	if err := apps.put_run_input(c.h.apps, c.auth, domain.App_Run_ID(path_part(req.path, 4)), body.sealed); err.code != .None do return app_failed(&c, err)
	return app_reply(&c, struct {accepted: bool}{true})
}

// GET /api/v1/app-runs/{run}/logs[?process=&offset=&limit=&grep=]
app_run_logs_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	session_id, err := apps.run_log_session(c.h.apps, c.auth, domain.App_Run_ID(path_part(req.path, 4)), query_value(req.query, "process"))
	if err.code != .None do return app_failed(&c, err)
	result, got, log_err := shell_session_svc.shell_session_get_log(c.h.shells, c.auth, session_id, query_int(req.query, "offset", 0), query_int(req.query, "limit", 100), query_value(req.query, "grep"))
	if !got do return app_failed(&c, log_err)
	defer delete(result.lines_raw)
	lines := jsonx.decode_string_array(result.lines_raw, context.temp_allocator)
	return app_reply(&c, struct {session_id: string, lines: []string, truncated: bool, total_lines: int}{session_id, lines[:], result.truncated, result.total_lines})
}

// GET /api/v1/apps/{app}/deletion lists what the confirmation covers.
app_delete_preview_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	plan, err := apps.preview_delete(c.h.apps, c.auth, path_part(req.path, 4))
	if err.code != .None do return app_failed(&c, err)
	return app_reply(&c, plan)
}

// DELETE /api/v1/apps/{app} accepts confirmation and owner-sealed machine orders.
app_delete_handler :: proc(ctx: rawptr, req: Request) -> Response {
	c, refused, ok := app_call(ctx, req)
	if !ok do return refused
	body: apps.App_Delete_Input
	if refused, ok = app_body(&c, &body, "confirm", "references", "grants", "volumes"); !ok do return refused
	if err := apps.delete_app(c.h.apps, c.auth, path_part(req.path, 4), body); err.code != .None do return app_failed(&c, err)
	return app_reply(&c, struct {deleted: bool}{true})
}

router_add_apps :: proc(router: ^Router, h: ^App_Handlers) {
	ENV :: "/api/v1/apps/*/envs/*"
	router_add(router, "GET", "/api/v1/apps", h, apps_list_handler)
	router_add(router, "POST", "/api/v1/apps", h, app_create_handler)
	router_add(router, "GET", "/api/v1/apps/*", h, app_get_handler)
	router_add(router, "PATCH", "/api/v1/apps/*", h, app_update_handler)
	router_add(router, "GET", "/api/v1/apps/*/deletion", h, app_delete_preview_handler)
	router_add(router, "DELETE", "/api/v1/apps/*", h, app_delete_handler)
	router_add(router, "GET", "/api/v1/apps/*/versions", h, app_versions_handler)
	router_add(router, "PUT", ENV + "/bindings/*", h, app_binding_handler)
	router_add(router, "DELETE", ENV + "/bindings/*", h, app_binding_handler)
	router_add(router, "GET", ENV + "/grants", h, app_grants_handler)
	router_add(router, "POST", ENV + "/grants", h, app_grants_handler)
	router_add(router, "POST", ENV + "/grants/revoke", h, app_grants_handler)
	router_add(router, "POST", ENV + "/check", h, app_check_handler)
	router_add(router, "GET", ENV + "/package", h, app_package_handler)
	router_add(router, "POST", ENV + "/start", h, app_start_handler)
	router_add(router, "POST", ENV + "/restart", h, app_start_handler)
	router_add(router, "POST", ENV + "/rollback", h, app_rollback_handler)
	router_add(router, "POST", ENV + "/stop", h, app_stop_handler)
	router_add(router, "POST", ENV + "/scripts/*/runs", h, app_script_run_handler)
	router_add(router, "GET", ENV + "/runs", h, app_runs_handler)
	router_add(router, "GET", ENV + "/secrets", h, app_secrets_handler)
	router_add(router, "PUT", ENV + "/secrets/*", h, app_secret_handler)
	router_add(router, "DELETE", ENV + "/secrets/*", h, app_secret_handler)
	router_add(router, "GET", ENV + "/volumes", h, app_volumes_handler)
	router_add(router, "POST", ENV + "/volumes/*/delete", h, app_volume_delete_handler)
	router_add(router, "GET", ENV + "/links", h, app_links_handler)
	router_add(router, "POST", ENV + "/links", h, app_links_handler)
	router_add(router, "GET", ENV + "/links/audit", h, app_link_audit_handler)
	router_add(router, "POST", ENV + "/links/*/revoke", h, app_link_revoke_handler)
	router_add(router, "POST", "/api/v1/app-links/off", h, app_links_off_handler)
	router_add(router, "GET", "/api/v1/app-runs/*", h, app_run_handler)
	router_add(router, "POST", "/api/v1/app-runs/*/stop", h, app_run_stop_handler)
	router_add(router, "POST", "/api/v1/app-runs/*/inputs", h, app_run_input_handler)
	router_add(router, "GET", "/api/v1/app-runs/*/logs", h, app_run_logs_handler)
}

// app_link_create_for_card makes the link of an accepted app.link.create card, as the person who accepted.
app_link_create_for_card :: proc(ctx: rawptr, auth: contracts.Auth_Context, ref: string, hours: int) -> (url: string, err: domain.Domain_Error) {
	h := (^App_Handlers)(ctx)
	if gate := experiment_gate_error(h.experiments, auth.user_id, domain.APPS_EXPERIMENT_KEY); gate.code != .None do return "", gate
	if h.hosts.suffix == "" do return "", domain.domain_error(.Conflict, APP_LINK_NO_HOSTS_MESSAGE)
	_, label, token, create_err := apps.create_link(h.apps, auth, ref, domain.APP_ENV_NAMES[.Prod], hours)
	if create_err.code != .None do return "", create_err
	return app_link_url(h.hosts, label, token), {}
}
