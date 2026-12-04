package sqlite

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

APP_T0 :: "2026-12-01T00:00:00Z"
APP_T1 :: "2026-12-01T01:00:00Z"
APP_SHA :: "0123456789abcdef0123456789abcdef01234567"
APP_SHA2 :: "89abcdef0123456789abcdef0123456789abcdef"

App_Fixture :: struct {
	conn:         Conn,
	impl:         App_Repo_SQLite,
	repos:        iface.Repositories,
	factory_impl: SQLite_Unit_Of_Work_Factory,
	factory:      iface.Unit_Of_Work_Factory,
	uow:          iface.Unit_Of_Work,
}

// app_fixture_open gives two owners (alice, bob) a project and a bridge each, inside one open
// unit of work. Call app_fixture_close when it returns true.
app_fixture_open :: proc(t: ^testing.T, f: ^App_Fixture) -> bool {
	ok: bool
	f.conn, ok = tmpl_clone_migrated(t)
	if !ok do return false
	seeded := exec(&f.conn, `
		INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at) VALUES
			('prj_a','alice','A','a','/a','t','t'),('prj_b','bob','B','b','/b','t','t');
		INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) VALUES
			('brg_a','alice','t','t'),('brg_b','bob','t','t');`)
	if !testing.expect(t, seeded, "seed projects and bridges") {close(&f.conn); return false}
	f.repos.apps = new_app_repository(&f.impl, &f.conn)
	f.factory = new_unit_of_work_factory(&f.factory_impl, &f.conn, &f.repos)
	began: bool
	f.uow, began, _ = iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t, began, "begin") {close(&f.conn); return false}
	return true
}

app_fixture_close :: proc(f: ^App_Fixture) {
	iface.unit_of_work_rollback(&f.uow)
	close(&f.conn)
}

app_sample :: proc(id: domain.App_ID, owner: domain.User_ID, project: domain.Project_ID, slug: string) -> domain.App {
	return {
		app_id = id, owner_user_id = owner, project_id = project, slug = slug, name = "Photos",
		manifest_path = "ninjy.json", release_kind = .Branch, release_ref = "main", created_at = APP_T0, updated_at = APP_T0,
	}
}

app_env_sample :: proc(id: domain.App_Env_ID, app_id: domain.App_ID, owner: domain.User_ID, name: domain.App_Env_Name, label: string) -> domain.App_Env {
	return {
		env_id = id, app_id = app_id, owner_user_id = owner, name = name, url_label = label,
		desired_changed_by = {.User, string(owner)}, desired_changed_at = APP_T0, created_at = APP_T0,
	}
}

app_run_sample :: proc(id: domain.App_Run_ID, owner: domain.User_ID) -> domain.App_Run {
	return {
		run_id = id, app_id = "app_a", env_id = "env_a", owner_user_id = owner, version_id = "ver_a",
		source = .Published, commit_sha = APP_SHA, started_by = {.User, string(owner)}, created_at = APP_T0,
	}
}

app_version_sample :: proc(id: domain.App_Version_ID, owner: domain.User_ID, sha := APP_SHA) -> domain.App_Version {
	return {version_id = id, app_id = "app_a", owner_user_id = owner, source_ref = "main", commit_sha = sha, manifest_hash = "h", created_at = APP_T0}
}

app_process_sample :: proc(owner: domain.User_ID, bridge: domain.Bridge_ID) -> domain.App_Process {
	return {process_id = "prc_a", run_id = "run_a", owner_user_id = owner, name = "api", role = "gpu", bridge_id = bridge, status = .Running}
}

app_endpoint_sample :: proc(generation: i64, port: int) -> domain.App_Endpoint {
	return {process_id = "prc_a", run_id = "run_a", owner_user_id = "alice", service = "api", bridge_id = "brg_a", protocol = .TCP, port = port, generation = generation, updated_at = APP_T0}
}

app_volume_sample :: proc(id: domain.App_Volume_ID, owner: domain.User_ID, bridge: domain.Bridge_ID) -> domain.App_Volume {
	return {volume_id = id, env_id = "env_a", owner_user_id = owner, name = "db", bridge_id = bridge, state = .Ready, created_at = APP_T0, updated_at = APP_T0}
}

app_expect_ok :: proc(t: ^testing.T, err: domain.Domain_Error, loc := #caller_location) {
	testing.expectf(t, err.code == .None, "unexpected %v: %s", err.code, err.message, loc = loc)
}

app_expect_code :: proc(t: ^testing.T, err: domain.Domain_Error, want: domain.Error_Code, loc := #caller_location) {
	testing.expectf(t, err.code == want, "want %v, got %v: %s", want, err.code, err.message, loc = loc)
}

// app_expect_missing: "not yours" is indistinguishable from "does not exist".
app_expect_missing :: proc(t: ^testing.T, err: domain.Domain_Error, loc := #caller_location) {
	app_expect_code(t, err, .Not_Found, loc)
	testing.expect_value(t, err.message, domain.APP_NOT_FOUND_MESSAGE, loc)
}

// app_fixture_seed builds one full app for alice: prod and dev envs, version, run, process,
// endpoint, volume and binding.
app_fixture_seed :: proc(t: ^testing.T, f: ^App_Fixture) {
	r := f.repos.apps
	app_expect_ok(t, r.create(r.ctx, app_sample("app_a", "alice", "prj_a", "photos")))
	app_expect_ok(t, r.env_create(r.ctx, app_env_sample("env_a", "app_a", "alice", .Prod, "label-a")))
	app_expect_ok(t, r.env_create(r.ctx, app_env_sample("env_dev", "app_a", "alice", .Dev, "label-dev")))
	app_expect_ok(t, r.binding_set(r.ctx, {env_id = "env_a", owner_user_id = "alice", role = "gpu", bridge_id = "brg_a", updated_at = APP_T0}))
	n, err := r.version_create(r.ctx, app_version_sample("ver_a", "alice"))
	app_expect_ok(t, err)
	testing.expect_value(t, n, 1)
	app_expect_ok(t, r.run_create(r.ctx, app_run_sample("run_a", "alice")))
	app_expect_ok(t, r.process_create(r.ctx, app_process_sample("alice", "brg_a")))
	app_expect_ok(t, r.endpoint_put(r.ctx, app_endpoint_sample(1, 8080)))
	app_expect_ok(t, r.volume_create(r.ctx, app_volume_sample("vol_a", "alice", "brg_a")))
}

// Owner isolation: bob knows every id and still gets Not_Found everywhere.
@(test)
test_app_repo_other_owner_gets_not_found :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := f.repos.apps
	BOB :: domain.User_ID("bob")
	err: domain.Domain_Error

	// Reads.
	_, err = r.get(r.ctx, BOB, "app_a"); app_expect_missing(t, err)
	_, err = r.get_by_slug(r.ctx, BOB, "photos"); app_expect_missing(t, err)
	_, err = r.env_get(r.ctx, BOB, "env_a"); app_expect_missing(t, err)
	_, err = r.version_get(r.ctx, BOB, "ver_a"); app_expect_missing(t, err)
	_, err = r.run_get(r.ctx, BOB, "run_a"); app_expect_missing(t, err)

	// Lists.
	mine: []domain.App
	mine, err = r.list(r.ctx, BOB, "")
	app_expect_ok(t, err)
	testing.expect_value(t, len(mine), 0)
	_, err = r.list(r.ctx, BOB, "prj_a"); app_expect_missing(t, err)
	_, err = r.env_list(r.ctx, BOB, "app_a"); app_expect_missing(t, err)
	_, err = r.binding_list(r.ctx, BOB, "env_a"); app_expect_missing(t, err)
	_, err = r.version_list(r.ctx, BOB, "app_a"); app_expect_missing(t, err)
	_, err = r.run_list(r.ctx, BOB, "env_a", 0); app_expect_missing(t, err)
	_, err = r.process_list(r.ctx, BOB, "run_a"); app_expect_missing(t, err)
	_, err = r.endpoint_list(r.ctx, BOB, "run_a"); app_expect_missing(t, err)
	_, err = r.volume_list(r.ctx, BOB, "env_a"); app_expect_missing(t, err)

	// Writes.
	stolen := app_sample("app_a", BOB, "prj_b", "stolen")
	app_expect_missing(t, r.update(r.ctx, stolen))
	app_expect_missing(t, r.env_create(r.ctx, app_env_sample("env_b", "app_a", BOB, .Dev, "label-b")))
	by_label, label_err := r.env_by_label_unchecked(r.ctx, "label-a")
	app_expect_ok(t, label_err)
	testing.expect(t, by_label.env_id == "env_a" && by_label.owner_user_id == "alice")
	domain.app_env_destroy(&by_label)
	_, label_err = r.env_by_label_unchecked(r.ctx, "label-none")
	app_expect_missing(t, label_err)
	app_expect_missing(t, r.env_set_desired(r.ctx, BOB, "env_a", .Running, {.User, "bob"}, APP_T1))
	app_expect_missing(t, r.binding_set(r.ctx, {env_id = "env_a", owner_user_id = BOB, role = "gpu", bridge_id = "brg_b"}))
	app_expect_missing(t, r.binding_remove(r.ctx, BOB, "env_a", "gpu"))
	_, err = r.version_create(r.ctx, app_version_sample("ver_b", BOB)); app_expect_missing(t, err)
	app_expect_missing(t, r.run_create(r.ctx, app_run_sample("run_b", BOB)))
	app_expect_missing(t, r.run_set_commit(r.ctx, BOB, "run_a", APP_SHA2, false))
	run := app_run_sample("run_a", BOB)
	run.status = .Failed
	app_expect_missing(t, r.run_update(r.ctx, run))
	app_expect_missing(t, r.run_delete(r.ctx, BOB, "run_a"))
	app_expect_missing(t, r.run_request_stop(r.ctx, BOB, "run_a", {.User, "bob"}))
	app_expect_missing(t, r.package_put(r.ctx, {"app_a", BOB, APP_SHA, "h", "{}", APP_T0}))
	_, err = r.package_get(r.ctx, BOB, "app_a", APP_SHA); app_expect_missing(t, err)
	app_expect_missing(t, r.process_create(r.ctx, app_process_sample(BOB, "brg_b")))
	process := app_process_sample(BOB, "brg_b")
	process.status = .Failed
	app_expect_missing(t, r.process_update(r.ctx, process))
	endpoint := app_endpoint_sample(9, 9999)
	endpoint.owner_user_id = BOB
	app_expect_missing(t, r.endpoint_put(r.ctx, endpoint))
	app_expect_missing(t, r.volume_create(r.ctx, app_volume_sample("vol_b", BOB, "brg_b")))
	app_expect_missing(t, r.volume_set_state(r.ctx, BOB, "vol_a", .Deleted, APP_T1))

	// Nothing of alice's changed.
	app, app_err := r.get(r.ctx, "alice", "app_a")
	app_expect_ok(t, app_err)
	testing.expect_value(t, app.slug, "photos")
	env, env_err := r.env_get(r.ctx, "alice", "env_a")
	app_expect_ok(t, env_err)
	testing.expect_value(t, env.desired_state, domain.App_Desired_State.Stopped)
	kept, run_err := r.run_get(r.ctx, "alice", "run_a")
	app_expect_ok(t, run_err)
	testing.expect_value(t, kept.status, domain.App_Run_Status.Preparing)
	processes, _ := r.process_list(r.ctx, "alice", "run_a")
	if testing.expect_value(t, len(processes), 1) do testing.expect_value(t, processes[0].status, domain.App_Process_Status.Running)
	endpoints, _ := r.endpoint_list(r.ctx, "alice", "run_a")
	if testing.expect_value(t, len(endpoints), 1) do testing.expect_value(t, endpoints[0].port, 8080)
	bindings, _ := r.binding_list(r.ctx, "alice", "env_a")
	testing.expect_value(t, len(bindings), 1)
	volumes, _ := r.volume_list(r.ctx, "alice", "env_a")
	if testing.expect_value(t, len(volumes), 1) do testing.expect_value(t, volumes[0].state, domain.App_Volume_State.Ready)
}

// REQ-AZ-4/5 and cross-owner references: projects and bridges of another owner, slugs.
@(test)
test_app_repo_parents_and_slug :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	r := f.repos.apps

	app_expect_missing(t, r.create(r.ctx, app_sample("app_x", "alice", "prj_b", "x")))
	app_expect_missing(t, r.create(r.ctx, app_sample("app_x", "alice", "prj_none", "x")))
	app_expect_code(t, r.create(r.ctx, app_sample("app_x", "alice", "", "x")), .Validation_Failed)
	app_fixture_seed(t, &f)
	app_expect_code(t, r.create(r.ctx, app_sample("app_a2", "alice", "prj_a", "photos")), .Conflict)
	app_expect_ok(t, r.create(r.ctx, app_sample("app_b", "bob", "prj_b", "photos")))
	app_expect_ok(t, r.create(r.ctx, app_sample("app_a2", "alice", "prj_a", "other")))
	taken := app_sample("app_a2", "alice", "prj_a", "photos")
	app_expect_code(t, r.update(r.ctx, taken), .Conflict)

	// The project is fixed: an update naming another one is ignored.
	moved := app_sample("app_a2", "alice", "prj_b", "other")
	app_expect_ok(t, r.update(r.ctx, moved))
	app, _ := r.get(r.ctx, "alice", "app_a2")
	testing.expect_value(t, app.project_id, domain.Project_ID("prj_a"))

	app_expect_missing(t, r.binding_set(r.ctx, {env_id = "env_a", owner_user_id = "alice", role = "web", bridge_id = "brg_b"}))
	volume := app_volume_sample("vol_x", "alice", "brg_b")
	volume.name = "other"
	app_expect_missing(t, r.volume_create(r.ctx, volume))
	process := app_process_sample("alice", "brg_b")
	process.process_id, process.name = "prc_x", "web"
	app_expect_missing(t, r.process_create(r.ctx, process))

	// An endpoint is bound to its process's name and bridge.
	endpoint := app_endpoint_sample(2, 9000)
	endpoint.bridge_id = "brg_b"
	app_expect_missing(t, r.endpoint_put(r.ctx, endpoint))
	endpoint = app_endpoint_sample(2, 9000)
	endpoint.service = "web"
	app_expect_missing(t, r.endpoint_put(r.ctx, endpoint))

	apps, err := r.list(r.ctx, "alice", "prj_a")
	app_expect_ok(t, err)
	testing.expect_value(t, len(apps), 2)

	// The schema itself refuses a child of another owner, a wrong project and a removed parent.
	testing.expect(t, !exec(&f.conn, "INSERT INTO app_envs VALUES('env_evil','app_a2','bob','dev','l','stopped','user','bob','t','t');"))
	testing.expect(t, !exec(&f.conn, "UPDATE app_volumes SET owner_user_id='bob';"))
	testing.expect(t, !exec(&f.conn, "DELETE FROM app_envs WHERE env_id='env_a';"), "an env with data cannot be removed")
	testing.expect(t, !exec(&f.conn, "DELETE FROM apps WHERE app_id='app_a';"))
}

// REQ-AZ-3: the acting principal is stored apart from the owner.
@(test)
test_app_repo_actor_is_not_owner :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := f.repos.apps

	agent := domain.App_Actor{.Agent, "inst_1"}
	app_expect_ok(t, r.env_set_desired(r.ctx, "alice", "env_a", .Running, agent, APP_T1))
	env, _ := r.env_get(r.ctx, "alice", "env_a")
	testing.expect_value(t, env.owner_user_id, domain.User_ID("alice"))
	testing.expect_value(t, env.desired_state, domain.App_Desired_State.Running)
	testing.expect_value(t, env.desired_changed_by, agent)
	testing.expect_value(t, env.desired_changed_at, APP_T1)

	run := app_run_sample("run_agent", "alice")
	run.started_by, run.script = agent, "load" // the app itself already runs
	run.inputs_json = `{"count":3}`
	app_expect_ok(t, r.run_create(r.ctx, run))
	// A later change of desired state does not rewrite who started the run.
	app_expect_ok(t, r.env_set_desired(r.ctx, "alice", "env_a", .Stopped, {.Internal, "alice"}, APP_T1))
	run.status, run.exit_code = .Stopped, 0
	run.started_at, run.finished_at = APP_T0, APP_T1
	run.started_by = {.User, "alice"}
	app_expect_ok(t, r.run_update(r.ctx, run))
	saved, _ := r.run_get(r.ctx, "alice", "run_agent")
	testing.expect_value(t, saved.owner_user_id, domain.User_ID("alice"))
	testing.expect_value(t, saved.started_by, agent)
	testing.expect_value(t, saved.inputs_json, `{"count":3}`)
	testing.expect_value(t, saved.exit_code, Maybe(int)(0))
	testing.expect_value(t, saved.finished_at, APP_T1)

	// Trailing commas pass the Odin parser but are not JSON.
	run.run_id, run.inputs_json = "run_bad", `{"count":3,}`
	app_expect_code(t, r.run_create(r.ctx, run), .Validation_Failed)
	testing.expect(t, !exec(&f.conn, "UPDATE app_runs SET inputs_json='[]';"))
	testing.expect(t, !exec(&f.conn, "UPDATE app_runs SET inputs_json='{';"))
	run.run_id, run.inputs_json, run.started_by = "run_nobody", "{}", {}
	app_expect_code(t, r.run_create(r.ctx, run), .Validation_Failed)
	app_expect_code(t, r.env_set_desired(r.ctx, "alice", "env_a", .Running, {}, APP_T1), .Validation_Failed)
}

// The app and its scripts are runs of one env and one version, told apart by the script name.
@(test)
test_app_repo_app_and_script_runs :: proc(t: ^testing.T) {
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := f.repos.apps
	run := app_run_sample("run_script", "alice")
	run.script, run.inputs_json = "resize", `{"width":100}`
	app_expect_ok(t, r.run_create(r.ctx, run))
	saved, err := r.run_get(r.ctx, "alice", "run_script")
	defer domain.app_run_destroy(&saved)
	app_expect_ok(t, err)
	testing.expect(t, saved.script == "resize" && saved.version_id == "ver_a" && saved.env_id == "env_a" && saved.inputs_json == `{"width":100}`)
	the_app, app_err := r.run_get(r.ctx, "alice", "run_a")
	defer domain.app_run_destroy(&the_app)
	app_expect_ok(t, app_err)
	testing.expect_value(t, the_app.script, "")
	run.run_id, run.script = "run_bad", "../x"
	app_expect_code(t, r.run_create(r.ctx, run), .Validation_Failed)
}

// One row per name for ever, the next version with every change, and only the current ciphertext.
@(test)
test_app_repo_secrets :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := f.repos.apps
	SEALED :: "vault:v2:0900000000000000:e1:QUFB"
	row := domain.App_Secret{secret_id = "sec_a", env_id = "env_a", owner_user_id = "alice", name = "API_KEY", sealed = SEALED, changed_by = {.User, "alice"}, changed_at = APP_T0}
	app_expect_ok(t, r.secret_put(r.ctx, row))
	row.secret_id, row.sealed, row.changed_by, row.changed_at = "sec_ignored", "vault:v2:0900000000000000:e2:QkJC", {.Agent, "inst_1"}, APP_T1
	app_expect_ok(t, r.secret_put(r.ctx, row))
	got, err := r.secret_get(r.ctx, "alice", "env_a", "API_KEY")
	app_expect_ok(t, err)
	testing.expect(t, got.secret_id == "sec_a" && got.version == 2 && got.sealed == row.sealed && got.changed_by == {.Agent, "inst_1"} && got.created_at == APP_T0 && got.changed_at == APP_T1 && got.source_secret_id == "")
	testing.expect_value(t, app_count(&f.conn, "SELECT count(*) FROM app_secrets WHERE sealed LIKE '%QUFB';"), 0)

	// Never anything but a complete token.
	for bad in ([]string{"hunter2", "vault:v2:x", "vault:v2:0900000000000000:e1:QUFB trailing"}) {
		plain := row
		plain.sealed = bad
		app_expect_code(t, r.secret_put(r.ctx, plain), .Validation_Failed)
	}
	testing.expect(t, !exec(&f.conn, "UPDATE app_secrets SET sealed='hunter2';"))

	// References, removal, and what a run was sent.
	ref := row
	ref.secret_id, ref.env_id, ref.source_secret_id = "sec_b", "env_dev", "sec_a"
	app_expect_ok(t, r.secret_put(r.ctx, ref))
	ref.secret_id, ref.name, ref.source_secret_id = "sec_c", "OTHER", "sec_none"
	app_expect_missing(t, r.secret_put(r.ctx, ref))
	by_id, by_id_err := r.secret_by_id(r.ctx, "alice", "sec_b")
	app_expect_ok(t, by_id_err)
	testing.expect(t, by_id.source_secret_id == "sec_a" && by_id.env_id == "env_dev")
	row.sealed = ""
	app_expect_ok(t, r.secret_put(r.ctx, row))
	got, _ = r.secret_get(r.ctx, "alice", "env_a", "API_KEY")
	testing.expect(t, got.version == 3 && got.sealed == "")
	list, list_err := r.secret_list(r.ctx, "alice", "env_a")
	app_expect_ok(t, list_err)
	testing.expect_value(t, len(list), 1)
	used := domain.App_Run_Secret{"run_a", "alice", "API_KEY", "sec_a", 2, APP_T0}
	app_expect_ok(t, r.run_secret_add(r.ctx, used))
	app_expect_ok(t, r.run_secret_add(r.ctx, used))
	used.version = 3
	app_expect_ok(t, r.run_secret_add(r.ctx, used))
	history, history_err := r.run_secret_list(r.ctx, "alice", "run_a")
	app_expect_ok(t, history_err)
	testing.expect(t, len(history) == 2 && history[0].version == 2 && history[1].version == 3 && history[0].secret_id == "sec_a")

	// Bob knows every id.
	BOB :: domain.User_ID("bob")
	_, err = r.secret_get(r.ctx, BOB, "env_a", "API_KEY"); app_expect_missing(t, err)
	_, err = r.secret_by_id(r.ctx, BOB, "sec_a"); app_expect_missing(t, err)
	_, err = r.secret_list(r.ctx, BOB, "env_a"); app_expect_missing(t, err)
	_, err = r.run_secret_list(r.ctx, BOB, "run_a"); app_expect_missing(t, err)
	row.owner_user_id, row.sealed = BOB, SEALED
	app_expect_missing(t, r.secret_put(r.ctx, row))
	used.owner_user_id = BOB
	app_expect_missing(t, r.run_secret_add(r.ctx, used))

	// A deleted run takes its record with it; secrets stay.
	run := app_run_sample("run_a", "alice")
	run.status, run.finished_at = .Stopped, APP_T1
	app_expect_ok(t, r.run_update(r.ctx, run))
	app_expect_ok(t, r.run_delete(r.ctx, "alice", "run_a"))
	testing.expect_value(t, app_count(&f.conn, "SELECT count(*) FROM app_run_secrets;"), 0)
	testing.expect_value(t, app_count(&f.conn, "SELECT count(*) FROM app_secrets;"), 2)
}

// Deleting runs and stopping an env leave volumes alone.
@(test)
test_app_repo_volumes_survive_runs_and_stop :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := f.repos.apps

	app_expect_code(t, r.run_delete(r.ctx, "alice", "run_a"), .Conflict)
	app_expect_ok(t, r.env_set_desired(r.ctx, "alice", "env_a", .Stopped, {.User, "alice"}, APP_T1))
	run := app_run_sample("run_a", "alice")
	run.status = .Failed
	app_expect_ok(t, r.run_update(r.ctx, run))
	app_expect_code(t, r.run_delete(r.ctx, "alice", "run_a"), .Conflict) // its processes may still be there
	run.status, run.finished_at = .Stopped, APP_T1
	app_expect_ok(t, r.run_update(r.ctx, run))
	app_expect_ok(t, r.run_delete(r.ctx, "alice", "run_a"))
	_, err := r.run_get(r.ctx, "alice", "run_a")
	app_expect_missing(t, err)
	testing.expect_value(t, app_count(&f.conn, "SELECT count(*) FROM app_processes;"), 0)
	testing.expect_value(t, app_count(&f.conn, "SELECT count(*) FROM app_endpoints;"), 0)

	archived := app_sample("app_a", "alice", "prj_a", "photos")
	archived.state = .Archived
	app_expect_ok(t, r.update(r.ctx, archived))
	volumes, list_err := r.volume_list(r.ctx, "alice", "env_a")
	app_expect_ok(t, list_err)
	if testing.expect_value(t, len(volumes), 1) {
		testing.expect_value(t, volumes[0].volume_id, domain.App_Volume_ID("vol_a"))
		testing.expect_value(t, volumes[0].state, domain.App_Volume_State.Ready)
		testing.expect_value(t, volumes[0].bridge_id, domain.Bridge_ID("brg_a"))
	}

	// Only an explicit deletion ends a volume; it keeps the row and frees the name.
	app_expect_code(t, r.volume_create(r.ctx, app_volume_sample("vol_2", "alice", "brg_a")), .Conflict)
	app_expect_ok(t, r.volume_set_state(r.ctx, "alice", "vol_a", .Deleted, APP_T1))
	app_expect_code(t, r.volume_set_state(r.ctx, "alice", "vol_a", .Ready, APP_T1), .Conflict)
	app_expect_ok(t, r.volume_create(r.ctx, app_volume_sample("vol_2", "alice", "brg_a")))
	testing.expect_value(t, app_count(&f.conn, "SELECT count(*) FROM app_volumes;"), 2)
}

app_count :: proc(conn: ^Conn, query: cstring) -> int {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil) != SQLITE_OK do return -1
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return -1
	return int(sqlite3_column_int64(stmt, 0))
}

@(test)
test_app_repo_versions_and_run_sources :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := f.repos.apps

	n, err := r.version_create(r.ctx, app_version_sample("ver_2", "alice", APP_SHA2))
	app_expect_ok(t, err)
	testing.expect_value(t, n, 2)
	versions, _ := r.version_list(r.ctx, "alice", "app_a")
	if testing.expect_value(t, len(versions), 2) do testing.expect_value(t, versions[0].number, 2)

	// Published runs: a version of this app, its exact commit, clean.
	run := app_run_sample("run_p", "alice")
	run.commit_sha = APP_SHA2
	app_expect_code(t, r.run_create(r.ctx, run), .Validation_Failed)
	run.version_id = ""
	app_expect_code(t, r.run_create(r.ctx, run), .Validation_Failed)
	run = app_run_sample("run_p", "alice")
	run.dirty = true
	app_expect_code(t, r.run_create(r.ctx, run), .Validation_Failed)
	app_expect_ok(t, r.create(r.ctx, app_sample("app_a2", "alice", "prj_a", "other")))
	other := app_version_sample("ver_other", "alice")
	other.app_id = "app_a2"
	_, err = r.version_create(r.ctx, other)
	app_expect_ok(t, err)
	run = app_run_sample("run_p", "alice")
	run.version_id = "ver_other"
	app_expect_missing(t, r.run_create(r.ctx, run))
	run = app_run_sample("run_p", "alice")
	run.app_id = "app_a2"
	app_expect_missing(t, r.run_create(r.ctx, run))

	// Dev runs: dev env only, commit resolved once.
	dev := app_run_sample("run_d", "alice")
	dev.source, dev.version_id, dev.commit_sha, dev.env_id = .Dev, "", "", "env_a"
	app_expect_code(t, r.run_create(r.ctx, dev), .Validation_Failed)
	dev.env_id = "env_dev"
	app_expect_ok(t, r.run_create(r.ctx, dev))
	app_expect_code(t, r.run_set_commit(r.ctx, "alice", "run_d", "main", false), .Validation_Failed)
	app_expect_ok(t, r.run_set_commit(r.ctx, "alice", "run_d", APP_SHA2, true))
	app_expect_code(t, r.run_set_commit(r.ctx, "alice", "run_d", APP_SHA, false), .Conflict)
	app_expect_code(t, r.run_set_commit(r.ctx, "alice", "run_a", APP_SHA2, false), .Conflict)
	saved, _ := r.run_get(r.ctx, "alice", "run_d")
	testing.expect(t, saved.dirty && saved.commit_sha == APP_SHA2 && saved.version_id == "")
	_, unset := saved.exit_code.?
	testing.expect(t, !unset, "exit code stays unset until the run ends")

	runs, _ := r.run_list(r.ctx, "alice", "env_a", 0)
	testing.expect_value(t, len(runs), 1)
	dev.run_id, dev.created_at = "run_d2", APP_T1
	app_expect_code(t, r.run_create(r.ctx, dev), .Conflict) // one app run per environment
	app_expect_ok(t, r.run_request_stop(r.ctx, "alice", "run_d", {.User, "alice"}))
	app_expect_ok(t, r.run_create(r.ctx, dev))
	runs, _ = r.run_list(r.ctx, "alice", "env_dev", 1)
	if testing.expect_value(t, len(runs), 1) do testing.expect_value(t, runs[0].run_id, domain.App_Run_ID("run_d2"))
}

// The intent to stop is separate from what the reconciler saves, and the first actor is kept.
@(test)
test_app_repo_run_intent_and_packages :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := f.repos.apps
	open, err := r.run_list_open(r.ctx, 10)
	app_expect_ok(t, err)
	testing.expect(t, len(open) == 1 && open[0].desired == .Running && open[0].stopped_by == {})
	agent := domain.App_Actor{.Agent, "inst_1"}
	app_expect_ok(t, r.run_request_stop(r.ctx, "alice", "run_a", agent))
	app_expect_ok(t, r.run_request_stop(r.ctx, "alice", "run_a", {.User, "alice"}))
	run := open[0] // read before the stop, saved after it
	run.status, run.reason, run.reason_detail = .Degraded, "unhealthy", "api"
	app_expect_ok(t, r.run_update(r.ctx, run))
	saved, _ := r.run_get(r.ctx, "alice", "run_a")
	testing.expect(t, saved.desired == .Stopped && saved.stopped_by == agent && saved.status == .Degraded && saved.reason == "unhealthy" && saved.reason_detail == "api")
	run.status, run.finished_at = .Stopped, APP_T1
	app_expect_ok(t, r.run_update(r.ctx, run))
	open, _ = r.run_list_open(r.ctx, 10)
	testing.expect_value(t, len(open), 0)

	app_expect_ok(t, r.package_put(r.ctx, {"app_a", "alice", APP_SHA, "h1", `{"processes":[]}`, APP_T0}))
	app_expect_ok(t, r.package_put(r.ctx, {"app_a", "alice", APP_SHA, "h2", `{"scripts":[]}`, APP_T1}))
	row, row_err := r.package_get(r.ctx, "alice", "app_a", APP_SHA)
	app_expect_ok(t, row_err)
	testing.expect(t, row.manifest_hash == "h2" && row.package_json == `{"scripts":[]}`)
	app_expect_code(t, r.package_put(r.ctx, {"app_a", "alice", "main", "h", "{}", APP_T0}), .Validation_Failed)
}

// A late registration from an old process never replaces a newer endpoint.
@(test)
test_app_repo_endpoint_generation :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := f.repos.apps

	app_expect_ok(t, r.endpoint_put(r.ctx, app_endpoint_sample(3, 9003)))
	app_expect_code(t, r.endpoint_put(r.ctx, app_endpoint_sample(2, 9002)), .Conflict)
	app_expect_code(t, r.endpoint_put(r.ctx, app_endpoint_sample(3, 9999)), .Conflict)
	app_expect_ok(t, r.endpoint_put(r.ctx, app_endpoint_sample(3, 9003)))
	app_expect_code(t, r.endpoint_put(r.ctx, app_endpoint_sample(4, 0)), .Validation_Failed)
	endpoints, err := r.endpoint_list(r.ctx, "alice", "run_a")
	app_expect_ok(t, err)
	if testing.expect_value(t, len(endpoints), 1) {
		testing.expect_value(t, endpoints[0].port, 9003)
		testing.expect_value(t, endpoints[0].generation, i64(3))
	}

	process := app_process_sample("alice", "brg_a")
	process.status, process.restart_count, process.exit_code, process.generation, process.unhealthy_since = .Failed, 2, 137, 3, APP_T1
	app_expect_ok(t, r.process_update(r.ctx, process))
	processes, _ := r.process_list(r.ctx, "alice", "run_a")
	if testing.expect_value(t, len(processes), 1) {
		testing.expect_value(t, processes[0].restart_count, 2)
		testing.expect_value(t, processes[0].exit_code, Maybe(int)(137))
		testing.expect(t, processes[0].generation == 3 && processes[0].unhealthy_since == APP_T1)
	}
}

// The registry: Gone retracts an endpoint as of a generation, a late Ready of an older start never
// comes back, and every change raises the run's revision while a repeat does not.
@(test)
test_app_repo_registry_gone_and_revision :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f) // a ready endpoint at generation 1
	r := f.repos.apps
	revision :: proc(t: ^testing.T, r: iface.App_Repository) -> i64 {
		n, err := r.registry_revision(r.ctx, "alice", "run_a")
		app_expect_ok(t, err)
		return n
	}
	state :: proc(t: ^testing.T, r: iface.App_Repository) -> domain.App_Endpoint {
		endpoints, err := r.endpoint_list(r.ctx, "alice", "run_a")
		app_expect_ok(t, err)
		if !testing.expect_value(t, len(endpoints), 1) do return {}
		return endpoints[0]
	}
	testing.expect_value(t, revision(t, r), i64(1))
	app_expect_ok(t, r.endpoint_put(r.ctx, app_endpoint_sample(1, 8080))) // the same again
	testing.expect_value(t, revision(t, r), i64(1))

	app_expect_ok(t, r.endpoint_gone(r.ctx, "alice", "run_a", "prc_a", 1, APP_T1))
	testing.expect_value(t, revision(t, r), i64(2))
	e := state(t, r)
	testing.expect(t, e.state == .Gone && e.generation == 1 && e.updated_at == APP_T1)
	app_expect_ok(t, r.endpoint_gone(r.ctx, "alice", "run_a", "prc_a", 1, APP_T1)) // the same again
	testing.expect_value(t, revision(t, r), i64(2))

	// The same start healthy again.
	app_expect_ok(t, r.endpoint_put(r.ctx, app_endpoint_sample(1, 8080)))
	testing.expect_value(t, state(t, r).state, domain.App_Endpoint_State.Ready)
	testing.expect_value(t, revision(t, r), i64(3))

	// A restart retracts generation 1 as of generation 2; generation 1 cannot come back.
	app_expect_ok(t, r.endpoint_gone(r.ctx, "alice", "run_a", "prc_a", 2, APP_T1))
	app_expect_code(t, r.endpoint_put(r.ctx, app_endpoint_sample(1, 8080)), .Conflict)
	app_expect_code(t, r.endpoint_gone(r.ctx, "alice", "run_a", "prc_a", 1, APP_T1), .Conflict)
	e = state(t, r)
	testing.expect(t, e.state == .Gone && e.generation == 2)
	// Generation 2 comes up on another port.
	app_expect_ok(t, r.endpoint_put(r.ctx, app_endpoint_sample(2, 8081)))
	e = state(t, r)
	testing.expect(t, e.state == .Ready && e.generation == 2 && e.port == 8081)
	testing.expect_value(t, revision(t, r), i64(5))

	ready := app_endpoint_sample(3, 8082)
	ready.state = .Gone
	app_expect_code(t, r.endpoint_put(r.ctx, ready), .Validation_Failed)
	app_expect_code(t, r.endpoint_gone(r.ctx, "alice", "run_a", "prc_a", 0, APP_T1), .Validation_Failed)
	// Another owner reaches nothing, and a process without an endpoint has nothing to retract.
	app_expect_missing(t, r.endpoint_gone(r.ctx, "bob", "run_a", "prc_a", 9, APP_T1))
	_, err := r.registry_revision(r.ctx, "bob", "run_a")
	app_expect_missing(t, err)
	app_expect_ok(t, r.endpoint_gone(r.ctx, "alice", "run_a", "prc_none", 9, APP_T1))
	testing.expect_value(t, revision(t, r), i64(5))
}

// Rows own their strings: no temp allocator here, so the tracking allocator sees leaks,
// including on a row the domain cannot read.
@(test)
test_app_repo_rows_are_caller_owned :: proc(t: ^testing.T) {
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := f.repos.apps
	app, err := r.get(r.ctx, "alice", "app_a")
	app_expect_ok(t, err)
	domain.app_destroy(&app)
	envs, _ := r.env_list(r.ctx, "alice", "app_a")
	testing.expect_value(t, len(envs), 2)
	domain.app_rows_destroy(envs, domain.app_env_destroy)
	runs, _ := r.run_list(r.ctx, "alice", "env_a", 0)
	domain.app_rows_destroy(runs, domain.app_run_destroy)
	processes, _ := r.process_list(r.ctx, "alice", "run_a")
	domain.app_rows_destroy(processes, domain.app_process_destroy)
	endpoints, _ := r.endpoint_list(r.ctx, "alice", "run_a")
	domain.app_rows_destroy(endpoints, domain.app_endpoint_destroy)
	volumes, _ := r.volume_list(r.ctx, "alice", "env_a")
	domain.app_rows_destroy(volumes, domain.app_volume_destroy)
	bindings, _ := r.binding_list(r.ctx, "alice", "env_a")
	domain.app_rows_destroy(bindings, domain.app_binding_destroy)
	versions, _ := r.version_list(r.ctx, "alice", "app_a")
	domain.app_rows_destroy(versions, domain.app_version_destroy)

	testing.expect(t, exec(&f.conn, "UPDATE app_runs SET status='from-the-future';"))
	_, err = r.run_get(r.ctx, "alice", "run_a")
	app_expect_code(t, err, .Internal_Error)
}

@(test)
test_app_repo_grant_flag :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	r := f.repos.apps
	app_expect_ok(t, r.create(r.ctx, app_sample("app_a", "alice", "prj_a", "photos")))
	app_expect_ok(t, r.env_create(r.ctx, app_env_sample("env_a", "app_a", "alice", .Prod, "label-a")))
	flag := domain.App_Grant_Flag{"env_a", "brg_a", "alice", APP_T0}
	app_expect_ok(t, r.grant_set(r.ctx, flag, true))
	flag.updated_at = APP_T1
	app_expect_ok(t, r.grant_set(r.ctx, flag, true))
	rows, err := r.grant_list(r.ctx, "alice", "env_a")
	app_expect_ok(t, err)
	if testing.expect_value(t, len(rows), 1) do testing.expect_value(t, rows[0], flag)
	for bad in ([]domain.App_Grant_Flag{{"env_a", "brg_a", "bob", APP_T0}, {"env_a", "brg_b", "alice", APP_T0}, {"env_x", "brg_a", "alice", APP_T0}}) {
		app_expect_code(t, r.grant_set(r.ctx, bad, true), .Not_Found)
		app_expect_code(t, r.grant_set(r.ctx, bad, false), .Not_Found)
	}
	_, err = r.grant_list(r.ctx, "bob", "env_a")
	app_expect_code(t, err, .Not_Found)
	app_expect_ok(t, r.grant_set(r.ctx, flag, false))
	rows, err = r.grant_list(r.ctx, "alice", "env_a")
	app_expect_ok(t, err)
	testing.expect_value(t, len(rows), 0)
}

@(test)
test_app_repo_needs_a_unit_of_work :: proc(t: ^testing.T) {
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: App_Repo_SQLite
	repo := new_app_repository(&impl, &conn)
	_, err := repo.get(repo.ctx, "alice", "app_a")
	app_expect_code(t, err, .Internal_Error)
}

APP_TABLES :: [?]string{"apps", "app_envs", "app_bindings", "app_versions", "app_volumes", "app_runs", "app_processes", "app_endpoints", "app_grants", "app_secrets", "app_run_secrets", "app_links", "app_link_events"}

@(test)
test_apps_migration_fresh_and_existing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	testing.expect(t, migration_applied(&conn, "apps_001.sql"))
	for name in APP_TABLES do testing.expectf(t, sqlite_object_exists(&conn, name), "fresh database has %s", name)
	testing.expect_value(t, app_count(&conn, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name LIKE 'app\\_%share%' ESCAPE '\\';"), 0)

	old, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&old)
	migrated, err := run_migrations(&old, stop_before = "apps_001.sql")
	if !testing.expect(t, migrated, err.message) do return
	for name in APP_TABLES do testing.expect(t, !sqlite_object_exists(&old, name))
	testing.expect(t, exec(&old, "INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at) VALUES('prj_old','alice','Old','old','/o','t','t');"))
	// A crash between the schema and its ledger entry is repaired by running it again.
	testing.expect(t, exec(&old, MIGRATION_APPS_001))
	testing.expect(t, exec(&old, MIGRATION_APPS_002_GRANTS))
	testing.expect(t, exec(&old, MIGRATION_APPS_006_LINKS))
	for _ in 0 ..< 2 {
		migrated, err = run_migrations(&old)
		if !testing.expect(t, migrated, err.message) do return
	}
	testing.expect(t, migration_applied(&old, "apps_001.sql"))
	testing.expect(t, migration_applied(&old, "apps_002_grants.sql"))
	for name in APP_TABLES do testing.expectf(t, sqlite_object_exists(&old, name), "upgraded database has %s", name)
	testing.expect(t, exec(&old, "INSERT INTO apps(app_id,owner_user_id,project_id,slug,name,manifest_path,release_kind,release_ref,created_at,updated_at) VALUES('app_old','alice','prj_old','s','n','m','branch','main','t','t');"), "an existing project can own an app")
	testing.expect_value(t, app_count(&old, "SELECT count(*) FROM pragma_foreign_key_check;"), 0)
}

// A6 and A7 each added an apps_005. A database that has either, or A7's and the links, gets the rest once.
@(test)
test_apps_005_migrations_in_either_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	order := migration_order
	at :: proc(order: []string, name: string) -> int {
		for candidate, i in order do if candidate == name do return i
		return -1
	}
	newest, secrets, links := at(order[:], "apps_005_newest_version.sql"), at(order[:], "apps_005_secrets.sql"), at(order[:], "apps_006_links.sql")
	testing.expect(t, at(order[:], "apps_004_runtime.sql") < newest && newest < secrets && secrets < links)
	Applied :: struct {name, sql: string}
	databases := [?][]Applied {
		{},
		{{"apps_005_newest_version.sql", MIGRATION_APPS_005_NEWEST_VERSION}},
		{{"apps_005_secrets.sql", MIGRATION_APPS_005_SECRETS}},
		{{"apps_005_newest_version.sql", MIGRATION_APPS_005_NEWEST_VERSION}, {"apps_006_links.sql", MIGRATION_APPS_006_LINKS}},
	}
	for applied in databases {
		conn, opened, _ := open(":memory:")
		if !testing.expect(t, opened) do return
		defer close(&conn)
		migrated, err := run_migrations(&conn, stop_before = "apps_005_newest_version.sql")
		if !testing.expect(t, migrated, err.message) do return
		for a in applied {
			testing.expect(t, exec(&conn, a.sql))
			mark_migration_applied(&conn, a.name)
		}
		for _ in 0 ..< 2 {
			migrated, err = run_migrations(&conn)
			if !testing.expectf(t, migrated, "%v: %s", applied, err.message) do return
		}
		for name in ([]string{"apps_005_newest_version.sql", "apps_005_secrets.sql", "apps_006_links.sql"}) do testing.expect(t, migration_applied(&conn, name))
		for name in APP_TABLES do testing.expectf(t, sqlite_object_exists(&conn, name), "%v has %s", applied, name)
		testing.expect(t, table_column_exists(&conn, "apps", "newest_version_id"))
		testing.expect_value(t, app_count(&conn, "SELECT count(*) FROM pragma_foreign_key_check;"), 0)
	}
}

@(test)
test_app_repo_links :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: App_Fixture
	if !app_fixture_open(t, &f) do return
	defer app_fixture_close(&f)
	app_fixture_seed(t, &f)
	r := &f.repos.apps
	token := "applink_00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
	hash := domain.app_link_token_hash(token)
	link := domain.App_Link{link_id = "l1", app_id = "app_a", env_id = "env_a", owner_user_id = "alice", token_hash = hash, created_by = {.User, "alice"}, created_at = APP_T0, expires_at = APP_T1}
	app_expect_ok(t, r.link_create(r.ctx, link))
	again := link
	again.link_id = "l2"
	app_expect_code(t, r.link_create(r.ctx, again), .Conflict) // the same token
	again.token_hash = domain.app_link_token_hash("x")
	stranger := again
	stranger.owner_user_id = "bob"
	app_expect_code(t, r.link_create(r.ctx, stranger), .Not_Found)
	envs, env_err := r.env_list(r.ctx, "alice", "app_a")
	app_expect_ok(t, env_err)
	for env in envs do if env.name == .Dev {
		dev := again
		dev.env_id = env.env_id
		app_expect_code(t, r.link_create(r.ctx, dev), .Not_Found)
	}
	app_expect_ok(t, r.link_create(r.ctx, again))
	found, err := r.link_by_hash_unchecked(r.ctx, hash)
	app_expect_ok(t, err)
	testing.expect_value(t, found, link)
	_, err = r.link_by_hash_unchecked(r.ctx, token)
	app_expect_code(t, err, .Not_Found)
	// The token itself is nowhere.
	testing.expect_value(t, app_count(&f.conn, "SELECT count(*) FROM app_links WHERE token_hash LIKE 'applink%';"), 0)

	_, err = r.link_list(r.ctx, "bob", "env_a")
	app_expect_code(t, err, .Not_Found)
	changed: bool
	changed, err = r.link_revoke(r.ctx, "bob", "l1", APP_T1)
	testing.expect(t, !changed && err.code == .None)
	changed, err = r.link_revoke(r.ctx, "alice", "l1", APP_T1)
	testing.expect(t, changed && err.code == .None)
	changed, _ = r.link_revoke(r.ctx, "alice", "l1", APP_T0)
	testing.expect(t, !changed)
	mine, _ := r.link_list(r.ctx, "alice", "")
	testing.expect(t, len(mine) == 1 && mine[0].link_id == "l2")
	all, _ := r.link_list(r.ctx, "alice", "env_a")
	testing.expect_value(t, len(all), 2)

	// Visits are pruned per link; what the owner did stays.
	app_expect_ok(t, r.link_event_add(r.ctx, {"l1", "alice", .Created, "user", "alice", "", APP_T0}))
	for _ in 0 ..< APP_LINK_VISITS_KEPT + 5 do app_expect_ok(t, r.link_event_add(r.ctx, {"l1", "alice", .Opened, domain.APP_LINK_VISITOR, "", "203.0.113.7", APP_T1}))
	testing.expect_value(t, app_count(&f.conn, "SELECT count(*) FROM app_link_events;"), APP_LINK_VISITS_KEPT + 1)
	events, _ := r.link_event_list(r.ctx, "alice", "env_a", 2)
	testing.expect(t, len(events) == 2 && events[0].action == .Opened && events[0].client_ip == "203.0.113.7")
	_, err = r.link_event_list(r.ctx, "bob", "env_a", 2)
	app_expect_code(t, err, .Not_Found)
	app_expect_code(t, r.link_event_add(r.ctx, {"l1", "bob", .Opened, domain.APP_LINK_VISITOR, "", "", APP_T1}), .Conflict)
}

@(test)
test_app_delete_migration_keeps_existing_archive_distinct :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn, stop_before = "apps_008_delete.sql")
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, exec(&conn, `
		INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at)
		VALUES('prj','alice','Project','proj','/p','t','t');
		INSERT INTO apps(app_id,owner_user_id,project_id,slug,name,state,manifest_path,release_kind,release_ref,created_at,updated_at)
		VALUES('app_old','alice','prj','photos','Photos','archived','.ninjy/apps/photos.json','branch','main','t','t');
	`))
	migrated, err = run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect_value(t, app_count(&conn, "SELECT count(*) FROM apps WHERE app_id='app_old' AND state='archived' AND deleting=0;"), 1)
}
