#+private file
package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import apps "odin_test:hub/service/apps"
import card_service "odin_test:hub/service/card"
import shells "odin_test:hub/service/shell_session"

// The REST surface with real authentication: a session, an agent's instance token and another owner.

Fixture :: struct {
	wire:         ^wire_fixture,
	impl:         sqlite.App_Repo_SQLite,
	exp_impl:     sqlite.Experiment_Repo_SQLite,
	experiments:  iface.Experiment_Repository,
	repos:        iface.Repositories,
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	factory:      iface.Unit_Of_Work_Factory,
	svc:          apps.Service,
	h:            App_Handlers,
	router:       Router,
	other:        []contracts.HTTP_Header,
	sealed:       string,
	changes:      int, // announced
}

setup :: proc(t: ^testing.T, f: ^Fixture) {
	f.wire = wire_setup(t, "apps")
	f.experiments = sqlite.new_experiment_repository(&f.exp_impl, &f.wire.conn)
	f.repos.apps = sqlite.new_app_repository(&f.impl, &f.wire.conn)
	f.factory = sqlite.new_unit_of_work_factory(&f.factory_impl, &f.wire.conn, &f.repos)
	f.svc = {factory = &f.factory, clock = &f.wire.clock, ids = &f.wire.ids}
	f.svc.changed_ctx = f
	f.svc.changed = proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID) {
		f := (^Fixture)(ctx)
		if owner == f.wire.owner do f.changes += 1
	}
	f.svc.machine = {
		ctx = f,
		delete_volume = proc(ctx: rawptr, target: shells.App_Target, sealed: string) -> domain.Domain_Error {
			(^Fixture)(ctx).sealed = strings.concatenate({string(target.env_id), " ", sealed})
			return {}
		},
		grant = proc(ctx: rawptr, target: shells.App_Target, kind, sealed: string) -> domain.Domain_Error {
			(^Fixture)(ctx).sealed = strings.concatenate({kind, " ", sealed})
			return {}
		},
		input = proc(ctx: rawptr, target: shells.App_Target, run_id: domain.App_Run_ID, sealed: string) -> domain.Domain_Error {
			(^Fixture)(ctx).sealed = strings.clone(sealed)
			return {}
		},
		prepare_status = proc(ctx: rawptr, target: shells.App_Target, commit: string) -> (apps.Prepare_Status, domain.Domain_Error) {
			return {}, {}
		},
		release = proc(ctx: rawptr, target: shells.App_Target, wanted: shells.App_Release_Wanted) -> (apps.Release, domain.Domain_Error) {
			p: apps.Package
			p.processes = make([]apps.Package_Process, 1)
			p.processes[0] = {name = "web", role = "web"}
			p.scripts = make([]apps.Package_Script, 1)
			p.scripts[0] = {name = "load", role = "web", inputs = `[{"name":"title","type":"text","label":"Title"},{"name":"token","type":"secret","label":"Token"}]`}
			return {commit = "0123456789abcdef0123456789abcdef01234567", ref = "main", manifest_hash = "hash", reported = p}, {}
		},
	}
	f.h = {auth = &f.wire.auth_svc, apps = &f.svc, experiments = &f.experiments}
	f.router = new_router()
	router_add_apps(&f.router, &f.h)
	f.other = http_test_login(t, &f.wire.auth_svc, "apps_other")
	owner := string(f.wire.owner)
	seeded := sqlite.exec(&f.wire.conn, strings.concatenate({"INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at) VALUES ('prj','", owner, "','A','a','/a','t','t');"}))
	testing.expect(t, seeded)
}

teardown :: proc(f: ^Fixture) {
	apps.service_destroy(&f.svc)
	wire_teardown(f.wire)
}

enable :: proc(t: ^testing.T, f: ^Fixture, owner: string, on := true) {
	_, err := iface.experiment_set(&f.experiments, {owner_user_id = owner, key = domain.APPS_EXPERIMENT_KEY, enabled = on, updated_at = "now"})
	testing.expect_value(t, err.code, domain.Error_Code.None)
}

send :: proc(f: ^Fixture, headers: []contracts.HTTP_Header, method, target: string, body := "") -> Response {
	path, _, query := strings.partition(target, "?")
	return router_dispatch(&f.router, {method = method, path = strings.concatenate({"/api/v1", path}), query = query, body = body, request_id = "req", remote_addr = "127.0.0.1:4444", headers = headers})
}

call :: proc(t: ^testing.T, f: ^Fixture, method, target: string, body := "", status := 200, loc := #caller_location) -> json.Object {
	response := send(f, f.wire.user_headers, method, target, body)
	testing.expectf(t, response.status == status, "%s %s: %d %s", method, target, response.status, response.body, loc = loc)
	value, _ := json.parse_string(response.body)
	object, _ := value.(json.Object)
	data, _ := object["data"].(json.Object)
	return data
}

// Every route of the API; {} in a path is the run.
ROUTES := [?][2]string {
	{"GET", "/apps"}, {"POST", "/apps"}, {"GET", "/apps/photos"}, {"PATCH", "/apps/photos"}, {"GET", "/apps/photos/deletion"}, {"DELETE", "/apps/photos"}, {"GET", "/apps/photos/versions"},
	{"PUT", "/apps/photos/envs/prod/bindings/web"}, {"DELETE", "/apps/photos/envs/prod/bindings/web"},
	{"GET", "/apps/photos/envs/prod/grants"}, {"POST", "/apps/photos/envs/prod/grants"}, {"POST", "/apps/photos/envs/prod/grants/revoke"},
	{"POST", "/apps/photos/envs/prod/check"}, {"GET", "/apps/photos/envs/prod/package"},
	{"POST", "/apps/photos/envs/prod/start"}, {"POST", "/apps/photos/envs/prod/restart"}, {"POST", "/apps/photos/envs/prod/rollback"}, {"POST", "/apps/photos/envs/prod/stop"},
	{"POST", "/apps/photos/envs/prod/scripts/load/runs"}, {"GET", "/apps/photos/envs/prod/runs"},
	{"GET", "/apps/photos/envs/prod/secrets"}, {"PUT", "/apps/photos/envs/prod/secrets/API_KEY"}, {"DELETE", "/apps/photos/envs/prod/secrets/API_KEY"},
	{"GET", "/apps/photos/envs/prod/volumes"}, {"POST", "/apps/photos/envs/prod/volumes/appvol_1/delete"},
	{"GET", "/apps/photos/envs/prod/links"}, {"POST", "/apps/photos/envs/prod/links"}, {"GET", "/apps/photos/envs/prod/links/audit"}, {"POST", "/apps/photos/envs/prod/links/applnk_1/revoke"}, {"POST", "/app-links/off"},
	{"GET", "/app-runs/{}"}, {"POST", "/app-runs/{}/stop"}, {"POST", "/app-runs/{}/inputs"}, {"GET", "/app-runs/{}/logs"},
}

@(test)
test_apps_api_owner_flow :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	setup(t, &f)
	defer teardown(&f)
	enable(t, &f, string(f.wire.owner))
	app := call(t, &f, "POST", "/apps", `{"project_id":"prj","name":"Photos","manifest_path":".ninjy/apps/photos.json","release":{"kind":"branch","ref":"main"}}`, 201)
	testing.expect(t, app["slug"].(json.String) == "photos" && len(app["envs"].(json.Array)) == 2)
	id := string(app["app_id"].(json.String))
	listed := call(t, &f, "GET", "/apps?project_id=prj")
	testing.expect(t, listed["count"].(json.Float) == 1)

	bound := call(t, &f, "PUT", "/apps/photos/envs/prod/bindings/web", strings.concatenate({`{"bridge_id":"`, f.wire.bridge_pin, `"}`}))
	testing.expect_value(t, len(bound["envs"].(json.Array)[0].(json.Object)["bindings"].(json.Array)), 1)
	call(t, &f, "PUT", "/apps/photos/envs/prod/bindings/web", strings.concatenate({`{"bridge_id":"`, f.wire.bridge_foreign, `"}`}), 404)
	grant_body := strings.concatenate({`{"bridge_id":"`, f.wire.bridge_pin, `","sealed":"vault:v2:grant"}`})
	grants := call(t, &f, "POST", "/apps/photos/envs/prod/grants", grant_body)
	testing.expect(t, f.sealed == "app_grant vault:v2:grant" && grants["grants"].(json.Array)[0].(json.Object)["state"].(json.String) == "granted")
	call(t, &f, "POST", "/apps/photos/envs/prod/grants/revoke", grant_body)
	testing.expect_value(t, f.sealed, "app_grant_remove vault:v2:grant")

	started := call(t, &f, "POST", "/apps/photos/envs/prod/start", "", 202)
	run := started["run"].(json.Object)
	run_id := string(run["run_id"].(json.String))
	testing.expect(t, run["status"].(json.String) == "preparing" && run["source"].(json.String) == "published" && run["started_by"].(json.Object)["kind"].(json.String) == "user")
	shown := call(t, &f, "GET", strings.concatenate({"/apps/", id}))
	shown_env := shown["envs"].(json.Array)[0].(json.Object)
	testing.expect(t, shown_env["url"].(json.String) == "")
	f.h.hosts = {suffix = "-app.example.com"}
	with_url := call(t, &f, "GET", strings.concatenate({"/apps/", id}))["envs"].(json.Array)[0].(json.Object)
	testing.expect_value(t, string(with_url["url"].(json.String)), strings.concatenate({"https://", string(shown_env["url_label"].(json.String)), "-app.example.com/"}))
	testing.expect(t, shown["newest_version"].(json.Object)["number"].(json.Float) == 1 && shown["envs"].(json.Array)[0].(json.Object)["status"].(json.String) == "preparing")
	versions := call(t, &f, "GET", "/apps/photos/versions")
	testing.expect(t, versions["versions"].(json.Array)[0].(json.Object)["newest"].(json.Boolean))
	pkg := call(t, &f, "GET", "/apps/photos/envs/prod/package")
	inputs := pkg["scripts"].(json.Array)[0].(json.Object)["inputs"].(json.Array)
	testing.expect(t, pkg["known"].(json.Boolean) && len(inputs) == 2 && inputs[1].(json.Object)["type"].(json.String) == "secret")

	script := call(t, &f, "POST", "/apps/photos/envs/prod/scripts/load/runs", `{"inputs":"{\"title\":\"hi\",\"token\":{\"secret\":true}}"}`, 202)["run"].(json.Object)
	script_id := string(script["run_id"].(json.String))
	testing.expect(t, script["script"].(json.String) == "load" && script["inputs"].(json.Object)["title"].(json.String) == "hi")
	call(t, &f, "POST", strings.concatenate({"/app-runs/", script_id, "/inputs"}), `{"sealed":"vault:v2:secret"}`)
	testing.expect_value(t, f.sealed, "vault:v2:secret")
	// A secret's value, plain input, or anything not documented is refused and not repeated.
	for body in ([]string{`{"inputs":"{\"token\":\"hunter2\"}"}`, `{"inputs":"[\"hunter2\"]"}`, `{"inputs":["hunter2"]}`, `{"inputs":{"title":"hunter2"}}`, `{"secrets":{"key":"hunter2"}}`, `[]`, `{`}) {
		response := send(&f, f.wire.user_headers, "POST", "/apps/photos/envs/prod/scripts/load/runs", body)
		testing.expect(t, response.status == 400 && !strings.contains(response.body, "hunter2"), response.body)
	}
	call(t, &f, "POST", strings.concatenate({"/app-runs/", script_id, "/inputs"}), `{"sealed":"plain"}`, 400)
	call(t, &f, "GET", strings.concatenate({"/app-runs/", script_id, "/logs"}), "", 404) // no output yet
	stopped := call(t, &f, "POST", strings.concatenate({"/app-runs/", script_id, "/stop"}))
	testing.expect_value(t, stopped["desired"].(json.String), "stopped")

	again := call(t, &f, "POST", "/apps/photos/envs/prod/restart", "{}", 202)["run"].(json.Object)
	testing.expect(t, again["run_id"].(json.String) != run_id)
	call(t, &f, "POST", "/apps/photos/envs/prod/rollback", "{}", 409)
	call(t, &f, "POST", "/apps/photos/envs/prod/rollback", `{"version":1}`, 202)
	call(t, &f, "POST", "/apps/photos/envs/prod/stop")
	testing.expect_value(t, call(t, &f, "GET", "/apps/photos/envs/prod/runs?limit=3")["count"].(json.Float), 3)
	// The address is the Hub's: no field sets it.
	call(t, &f, "PATCH", "/apps/photos", `{"url_label":"mine"}`, 400)
	call(t, &f, "PATCH", "/apps/photos", `{"release":{"kind":"tag","ref":"v*"}}`)
	call(t, &f, "GET", "/apps/photos/envs/staging/runs", "", 404)
	// No route shares an app in another way than by a secret link.
	for path in ([]string{"/apps/photos/shares", "/apps/photos/share", "/apps/photos/envs/prod/share"}) {
		testing.expect_value(t, send(&f, f.wire.user_headers, "POST", path, "{}").status, 404)
	}
}

@(test)
test_apps_api_refusals :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	setup(t, &f)
	defer teardown(&f)
	enable(t, &f, string(f.wire.owner))
	call(t, &f, "POST", "/apps", `{"project_id":"prj","name":"Photos","manifest_path":".ninjy/apps/photos.json","release":{"kind":"branch","ref":"main"}}`, 201)
	call(t, &f, "PUT", "/apps/photos/envs/prod/bindings/web", strings.concatenate({`{"bridge_id":"`, f.wire.bridge_pin, `"}`}))
	run_id := string(call(t, &f, "POST", "/apps/photos/envs/prod/start", "", 202)["run"].(json.Object)["run_id"].(json.String))
	other_auth, _, _ := require_auth_any(&f.wire.auth_svc, {headers = f.other, remote_addr = "127.0.0.1:4444"})
	body_for :: proc(route: [2]string) -> string {
		if route[0] == "GET" || route[0] == "DELETE" do return ""
		switch {
		case strings.has_suffix(route[1], "/grants"), strings.has_suffix(route[1], "/revoke"): return `{"bridge_id":"brg","sealed":"vault:v2:x"}`
		case strings.has_suffix(route[1], "/inputs"): return `{"sealed":"vault:v2:x"}`
		case strings.contains(route[1], "/bindings/"): return `{"bridge_id":"brg"}`
		}
		return "{}"
	}
	path_for :: proc(route: [2]string, run_id: string) -> string {
		path, _ := strings.replace_all(route[1], "{}", run_id)
		return path
	}
	// The experiment is off for another owner: every route refuses before it looks.
	for route in ROUTES {
		response := send(&f, f.other, route[0], path_for(route, run_id), body_for(route))
		testing.expectf(t, response.status == 403 && strings.contains(response.body, domain.EXPERIMENTAL_FEATURE_DISABLED_CODE), "%v: %d %s", route, response.status, response.body)
		testing.expect_value(t, send(&f, nil, route[0], path_for(route, run_id), body_for(route)).status, 401)
	}
	// And with it on, an app of someone else is not there; what is missing answers the same.
	enable(t, &f, other_auth.user_id)
	for route in ROUTES {
		if route[1] == "/apps" || route[1] == "/app-links/off" do continue // no app in the path
		missing, _ := strings.replace_all(route[1], "photos", "missing")
		theirs := send(&f, f.other, route[0], path_for(route, run_id), body_for(route))
		absent := send(&f, f.other, route[0], path_for({route[0], missing}, "apprun_missing"), body_for(route))
		testing.expectf(t, theirs.status == 404 && theirs.body == absent.body && absent.status == 404, "%v: %d %s / %s", route, theirs.status, theirs.body, absent.body)
	}
	empty := send(&f, f.other, "GET", "/apps")
	testing.expect(t, empty.status == 200 && strings.contains(empty.body, `"count":0`) && !strings.contains(empty.body, "photos"), empty.body)
	testing.expect_value(t, send(&f, f.other, "GET", "/apps?project_id=prj").status, 404)
	testing.expect_value(t, send(&f, f.other, "POST", "/apps", `{"project_id":"prj","name":"X","manifest_path":".ninjy/apps/x.json","release":{"kind":"branch","ref":"main"}}`).status, 404)

	// An agent of the owner acts for the owner, is recorded as itself, and is gated the same.
	agent := f.wire.agent_headers[:]
	shown := send(&f, agent, "GET", "/apps/photos")
	testing.expectf(t, shown.status == 200, "%d %s", shown.status, shown.body)
	stopped := send(&f, agent, "POST", strings.concatenate({"/app-runs/", run_id, "/stop"}), "{}")
	testing.expect(t, stopped.status == 200 && strings.contains(stopped.body, `"kind":"agent"`) && strings.contains(stopped.body, f.wire.instance_id), stopped.body)
	// Its bridge's credential alone is nobody.
	bridge_only := []contracts.HTTP_Header{{name = "Authorization", value = f.wire.agent_auth_value}}
	for route in ROUTES do testing.expect(t, send(&f, bridge_only, route[0], path_for(route, run_id), body_for(route)).status >= 400)
	enable(t, &f, string(f.wire.owner), false)
	for route in ROUTES {
		testing.expect_value(t, send(&f, agent, route[0], path_for(route, run_id), body_for(route)).status, 403)
		testing.expect_value(t, send(&f, f.wire.user_headers, route[0], path_for(route, run_id), body_for(route)).status, 403)
	}
}

@(test)
test_apps_api_links :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	setup(t, &f)
	defer teardown(&f)
	enable(t, &f, string(f.wire.owner))
	call(t, &f, "POST", "/apps", `{"project_id":"prj","name":"Photos","manifest_path":".ninjy/apps/photos.json","release":{"kind":"branch","ref":"main"}}`, 201)
	LINKS :: "/apps/photos/envs/prod/links"
	agent := f.wire.agent_headers[:]
	call(t, &f, "POST", LINKS, "", 409) // no addresses
	f.h.hosts = {suffix = "-app.example.com"}
	made := send(&f, f.wire.user_headers, "POST", LINKS, "")
	testing.expect(t, made.status == 201 && made.sensitive, made.body)
	value, _ := json.parse_string(made.body)
	data := value.(json.Object)["data"].(json.Object)
	url := string(data["url"].(json.String))
	link := data["link"].(json.Object)
	_, _, token := strings.partition(url, "/__ninjy/link#")
	testing.expect(t, strings.has_prefix(url, "https://") && domain.app_link_token_valid(token) && link["expires_at"].(json.String) == "" && link["state"].(json.String) == "active")
	id := string(link["link_id"].(json.String))
	// Nothing else ever shows the token or its hash.
	hash := domain.app_link_token_hash(token)
	for target in ([]string{LINKS, LINKS + "/audit", "/apps", "/apps/photos"}) {
		for headers in ([][]contracts.HTTP_Header{f.wire.user_headers, agent}) {
			response := send(&f, headers, "GET", target)
			testing.expect(t, response.status == 200 && !strings.contains(response.body, token) && !strings.contains(response.body, hash) && !strings.contains(response.body, token[8:]), response.body)
		}
	}
	timed := call(t, &f, "POST", LINKS, `{"expires_in_hours":24}`, 201)
	testing.expect(t, timed["link"].(json.Object)["expires_at"].(json.String) != "")
	for body in ([]string{`{"expires_in_hours":0}`, `{"expires_in_hours":-1}`, `{"expires_in_hours":99999}`, `{"expires_in_hours":"soon"}`, `{"mode":"public"}`, `[]`}) do call(t, &f, "POST", LINKS, body, 400)
	call(t, &f, "POST", "/apps/photos/envs/dev/links", "", 400)
	// An agent asks with an action card instead.
	for route in ([][2]string{{LINKS, ""}, {strings.concatenate({LINKS, "/", id, "/revoke"}), ""}, {"/app-links/off", ""}}) {
		response := send(&f, agent, "POST", route[0], "{}")
		testing.expect(t, response.status == 403 && strings.contains(response.body, "action card"), response.body)
	}
	call(t, &f, "POST", strings.concatenate({LINKS, "/", id, "/revoke"}))
	call(t, &f, "POST", LINKS + "/applnk_none/revoke", "", 404)
	testing.expect_value(t, call(t, &f, "POST", "/app-links/off")["revoked"].(json.Float), 1)
	listed := call(t, &f, "GET", LINKS)
	testing.expect_value(t, listed["count"].(json.Float), 2)
	for item in listed["links"].(json.Array) do testing.expect(t, item.(json.Object)["state"].(json.String) == "revoked")
	testing.expect_value(t, call(t, &f, "GET", LINKS + "/audit")["count"].(json.Float), 4)
}

// Secrets are written and never read; a volume goes only with its name repeated and a sealed order.
@(test)
test_apps_api_data :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	setup(t, &f)
	defer teardown(&f)
	owner := string(f.wire.owner)
	enable(t, &f, owner)
	app := call(t, &f, "POST", "/apps", `{"project_id":"prj","name":"Photos","manifest_path":".ninjy/apps/photos.json","release":{"kind":"branch","ref":"main"}}`, 201)
	env_of :: proc(app: json.Object, name: string) -> string {
		for e in app["envs"].(json.Array) do if string(e.(json.Object)["name"].(json.String)) == name do return string(e.(json.Object)["env_id"].(json.String))
		return ""
	}
	prod, dev := env_of(app, "prod"), env_of(app, "dev")
	SECRETS :: "/apps/photos/envs/prod/secrets"
	SEALED :: "vault:v2:0900000000000000:e1:QUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFB"
	sealed_body := `{"sealed":"` + SEALED + `"}`
	before := f.changes
	put := send(&f, f.wire.user_headers, "PUT", SECRETS + "/API_KEY", sealed_body)
	testing.expect(t, put.status == 200 && !strings.contains(put.body, "vault:") && strings.contains(put.body, `"set":true`) && strings.contains(put.body, `"version":1`), put.body)
	testing.expect_value(t, f.changes, before + 1)
	// A value in the clear, a name no process may have, or an unknown member is refused and not repeated.
	for bad in ([][2]string{{"/API_KEY", `{"sealed":"hunter2"}`}, {"/API_KEY", `{"value":"hunter2"}`}, {"/API_KEY", `{}`}, {"/API_KEY", `["hunter2"]`}, {"/lower", sealed_body}, {"/PATH", sealed_body}}) {
		response := send(&f, f.wire.user_headers, "PUT", strings.concatenate({SECRETS, bad[0]}), bad[1])
		testing.expectf(t, response.status == 400 && !strings.contains(response.body, "hunter2"), "%v: %d %s", bad, response.status, response.body)
	}
	// Dev uses prod's by a sealed reference.
	reference := strings.concatenate({`{"sealed":"`, SEALED, `","from_env_id":"`, prod, `","from_name":"API_KEY"}`})
	used := call(t, &f, "PUT", "/apps/photos/envs/dev/secrets/API_KEY", reference)
	testing.expect_value(t, string(used["from"].(json.Object)["env_id"].(json.String)), prod)
	call(t, &f, "PUT", "/apps/photos/envs/dev/secrets/API_KEY", strings.concatenate({`{"sealed":"`, SEALED, `","from_env_id":"`, dev, `","from_name":"NONE"}`}), 404)
	call(t, &f, "PUT", "/apps/photos/envs/dev/secrets/API_KEY", strings.concatenate({`{"sealed":"`, SEALED, `","from_name":"API_KEY"}`}), 400)
	for headers in ([][]contracts.HTTP_Header{f.wire.user_headers, f.wire.agent_headers[:]}) {
		listed := send(&f, headers, "GET", SECRETS)
		testing.expect(t, listed.status == 200 && strings.contains(listed.body, `"count":1`) && !strings.contains(listed.body, "vault:") && !strings.contains(listed.body, "sealed"), listed.body)
	}
	removed := call(t, &f, "DELETE", SECRETS + "/API_KEY")
	testing.expect(t, !bool(removed["set"].(json.Boolean)) && removed["version"].(json.Float) == 2)
	call(t, &f, "DELETE", SECRETS + "/NONE", "", 404)

	seeded := sqlite.exec(&f.wire.conn, strings.concatenate({"INSERT INTO app_volumes(volume_id,env_id,owner_user_id,name,bridge_id,state,created_at,updated_at) VALUES('appvol_1','", prod, "','", owner, "','db','", f.wire.bridge_pin, "','ready','t','t');"}))
	testing.expect(t, seeded)
	VOLUMES :: "/apps/photos/envs/prod/volumes"
	listed := call(t, &f, "GET", VOLUMES)
	volume := listed["volumes"].(json.Array)[0].(json.Object)
	testing.expect(t, volume["name"].(json.String) == "db" && volume["state"].(json.String) == "ready" && string(volume["bridge_id"].(json.String)) == f.wire.bridge_pin)
	DELETE :: VOLUMES + "/appvol_1/delete"
	for body in ([]string{`{"sealed":"` + SEALED + `"}`, `{"confirm":"DB","sealed":"` + SEALED + `"}`, `{"confirm":"db"}`, `{"confirm":"db","sealed":"plain"}`, `{"confirm":"db","sealed":"` + SEALED + `","force":true}`}) do call(t, &f, "POST", DELETE, body, 400)
	call(t, &f, "POST", VOLUMES + "/appvol_none/delete", `{"confirm":"db","sealed":"` + SEALED + `"}`, 404)
	call(t, &f, "POST", "/apps/photos/envs/dev/volumes/appvol_1/delete", `{"confirm":"db","sealed":"` + SEALED + `"}`, 404)
	testing.expect_value(t, f.sealed, "")
	// Not while anything runs.
	call(t, &f, "PUT", "/apps/photos/envs/prod/bindings/web", strings.concatenate({`{"bridge_id":"`, f.wire.bridge_pin, `"}`}))
	run_id := string(call(t, &f, "POST", "/apps/photos/envs/prod/start", "", 202)["run"].(json.Object)["run_id"].(json.String))
	call(t, &f, "POST", DELETE, `{"confirm":"db","sealed":"` + SEALED + `"}`, 409)
	testing.expect_value(t, f.sealed, "")
	testing.expect(t, sqlite.exec(&f.wire.conn, strings.concatenate({"UPDATE app_runs SET status='stopped', desired='stopped', finished_at='t' WHERE run_id='", run_id, "';"})))
	before = f.changes
	gone := call(t, &f, "POST", DELETE, `{"confirm":"db","sealed":"` + SEALED + `"}`)
	testing.expect(t, gone["volumes"].(json.Array)[0].(json.Object)["state"].(json.String) == "deleted")
	testing.expect_value(t, f.sealed, strings.concatenate({prod, " ", SEALED}))
	testing.expect_value(t, f.changes, before + 1)
}

// The accepted card of an agent makes one link, and only the answer to the owner shows it.
@(test)
test_apps_api_link_card :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	setup(t, &f)
	defer teardown(&f)
	enable(t, &f, string(f.wire.owner))
	f.h.hosts = {suffix = "-app.example.com"}
	call(t, &f, "POST", "/apps", `{"project_id":"prj","name":"Photos","manifest_path":".ninjy/apps/photos.json","release":{"kind":"branch","ref":"main"}}`, 201)
	impl: sqlite.Card_Repo_SQLite
	cards := sqlite.new_card_repository(&impl, &f.wire.conn)
	svc := card_service.new_card_service(cards = &cards, projects = nil, uow_factory = &f.factory, clock = &f.wire.clock, ids = &f.wire.ids)
	svc.app_links = {&f.h, app_link_create_for_card}
	h := Card_Handlers{auth = &f.wire.auth_svc, cards = &svc, clock = &f.wire.clock}
	agent := contracts.Auth_Context{kind = .Instance_Token, user_id = string(f.wire.owner), agent_instance_id = f.wire.instance_id}
	make_card :: proc(t: ^testing.T, svc: ^card_service.Card_Service, agent: contracts.Auth_Context, app: string) -> string {
		ops := strings.concatenate({`[{"op":"app.link.create","label":"Create a secret link, until revoked: anyone who has it can open app `, app, `","app_id":"`, app, `"}]`})
		card, created, err := card_service.create_card(svc, agent, {title = "Link", provider = "agent", operations_json = ops})
		testing.expect(t, created, err.message)
		return string(card.card_id)
	}
	accept :: proc(f: ^Fixture, h: ^Card_Handlers, id: string) -> Response {
		return card_action_handler(h, {method = "POST", path = strings.concatenate({"/api/v1/cards/", id, "/accept"}), body = "{}", request_id = "req", remote_addr = "127.0.0.1:4444", headers = f.wire.user_headers})
	}
	id := make_card(t, &svc, agent, "photos")
	accepted := accept(&f, &h, id)
	value, parsed := json.parse_string(accepted.body)
	testing.expect(t, accepted.status == 200 && accepted.sensitive && parsed == .None, accepted.body)
	data := value.(json.Object)["data"].(json.Object)
	_, _, token := strings.partition(string(data["app_link_url"].(json.String)), "/__ninjy/link#")
	testing.expect(t, domain.app_link_token_valid(token) && data["status"].(json.String) == "accepted")
	again := accept(&f, &h, id)
	testing.expect(t, again.status == 409 && !strings.contains(again.body, token), again.body)
	stored, _, _ := iface.card_get(&cards, domain.Card_ID(id))
	testing.expect(t, !strings.contains(stored.operations_json, token) && !strings.contains(stored.details_json, token))
	// What cannot be made leaves nothing behind.
	missing := accept(&f, &h, make_card(t, &svc, agent, "missing"))
	testing.expect(t, missing.status == 404, missing.body)
	links := call(t, &f, "GET", "/apps/photos/envs/prod/links")
	testing.expect(t, links["count"].(json.Float) == 1 && links["links"].(json.Array)[0].(json.Object)["created_by"].(json.Object)["kind"].(json.String) == "user")
}

@(test)
test_apps_api_delete_requires_owner_and_slug :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	setup(t, &f)
	defer teardown(&f)
	enable(t, &f, string(f.wire.owner))
	other, _, _ := require_auth_any(&f.wire.auth_svc, {headers = f.other, remote_addr = "127.0.0.1:4444"})
	enable(t, &f, other.user_id)
	body := `{"project_id":"prj","name":"Photos","manifest_path":".ninjy/apps/photos.json","release":{"kind":"branch","ref":"main"}}`
	first := call(t, &f, "POST", "/apps", body, 201)
	call(t, &f, "DELETE", "/apps/photos", `{"confirm":"wrong"}`, 400)
	preview := call(t, &f, "GET", "/apps/photos/deletion")
	testing.expect(t, preview["app_id"].(json.String) == first["app_id"].(json.String))
	testing.expect_value(t, send(&f, f.other, "DELETE", "/apps/photos", `{"confirm":"photos"}`).status, 404)
	testing.expect_value(t, send(&f, f.other, "GET", "/apps/photos/deletion").status, 404)
	testing.expect_value(t, send(&f, f.wire.agent_headers[:], "DELETE", "/apps/photos", `{"confirm":"photos"}`).status, 403)
	call(t, &f, "DELETE", "/apps/photos", `{"confirm":"photos","references":[],"grants":[],"volumes":[]}`)
	call(t, &f, "GET", "/apps/photos", "", 404)
	second := call(t, &f, "POST", "/apps", body, 201)
	testing.expect(t, second["app_id"].(json.String) != first["app_id"].(json.String), "the same project and manifest can be registered again")
}
