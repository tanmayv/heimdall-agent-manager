#+private file
package apps

import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import shells "odin_test:hub/service/shell_session"
import sqlite "odin_test:hub/repository/sqlite"

// Apps, versions, update detection, grants and whose they are, against a real database. The bridge is a
// published commit and a refusal; nothing sleeps.

ALICE :: contracts.Auth_Context{kind = .Session, user_id = "alice"}
AGENT :: contracts.Auth_Context{kind = .Instance_Token, user_id = "alice", agent_instance_id = "inst_a", bridge_id = "brg_a"}
BOB :: contracts.Auth_Context{kind = .Session, user_id = "bob"}

World :: struct {
	conn:         sqlite.Conn,
	impl:         sqlite.App_Repo_SQLite,
	repos:        iface.Repositories,
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	factory:      iface.Unit_Of_Work_Factory,
	clock:        platform.Clock,
	ids:          platform.ID_Generator,
	svc:          Service,
	seconds:      int,

	published:    string, // the commit the rule names
	refusal:      domain.Domain_Error, // of any look
	looks, grants: int,
	wanted:       shells.App_Release_Wanted, // of the last look
	grant_kind, grant_sealed: string,
	grant_refusal: domain.Domain_Error,
	during_look:  proc(w: ^World), // something that happens while the bridge is asked
}

sha :: proc(digit: string) -> string {
	return strings.repeat(digit, 40, context.temp_allocator)
}

ok :: proc(t: ^testing.T, err: domain.Domain_Error, loc := #caller_location) {
	testing.expectf(t, err.code == .None, "%v %s %s", err.code, err.cause, err.message, loc = loc)
}

open_world :: proc(t: ^testing.T, w: ^World) -> bool {
	opened: bool
	w.conn, opened, _ = sqlite.open(":memory:")
	if !testing.expect(t, opened) do return false
	migrated, _ := sqlite.run_migrations(&w.conn)
	seeded := migrated && sqlite.exec(&w.conn, `
		INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at) VALUES ('prj','alice','A','a','/a','t','t'),('prj_b','bob','B','b','/b','t','t');
		INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) VALUES ('brg_a','alice','t','t'),('brg_b','bob','t','t');`)
	if !testing.expect(t, seeded) do return false
	w.repos.apps = sqlite.new_app_repository(&w.impl, &w.conn)
	w.factory = sqlite.new_unit_of_work_factory(&w.factory_impl, &w.conn, &w.repos)
	w.clock = {ctx = w, now = proc(ctx: rawptr) -> string {
		start, _ := platform.parse_rfc3339_utc("2026-12-01T10:00:00Z")
		return platform.format_rfc3339_utc(time.time_add(start, time.Duration((^World)(ctx).seconds) * time.Second))
	}}
	w.ids = platform.real_id_generator()
	w.published = sha("a")
	w.svc = {factory = &w.factory, clock = &w.clock, ids = &w.ids}
	w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool { return owner == "alice" }
	w.svc.machine = {
		ctx = w,
		grant = proc(ctx: rawptr, target: shells.App_Target, kind, sealed: string) -> domain.Domain_Error {
			w := (^World)(ctx)
			w.grants += 1
			w.grant_kind, w.grant_sealed = kind, strings.clone(sealed)
			return w.grant_refusal
		},
		release = proc(ctx: rawptr, target: shells.App_Target, wanted: shells.App_Release_Wanted) -> (Release, domain.Domain_Error) {
			w := (^World)(ctx)
			w.looks += 1
			w.wanted = wanted
			if w.during_look != nil do w.during_look(w)
			if w.refusal.code != .None do return {}, w.refusal
			p: Package
			p.processes = make([]Package_Process, 1)
			p.processes[0] = {name = "web", role = "web"}
			p.scripts = make([]Package_Script, 1)
			p.scripts[0] = {name = "load", role = "web", inputs = `[{"name":"title","type":"text","label":"Title","required":true},{"name":"token","type":"secret","label":"Token"}]`}
			commit := wanted.commit if wanted.commit != "" else w.published
			return {commit = commit, ref = "main", manifest_hash = strings.concatenate({"hash-", commit[:1]}), reported = p}, {}
		},
		prepare_status = proc(ctx: rawptr, target: shells.App_Target, commit: string) -> (Prepare_Status, domain.Domain_Error) {
			return {}, (^World)(ctx).grant_refusal
		},
	}
	return true
}

close_world :: proc(w: ^World) {
	service_destroy(&w.svc)
	sqlite.close(&w.conn)
}

create :: proc(t: ^testing.T, w: ^World, loc := #caller_location) -> (app: domain.App, prod, dev: domain.App_Env_ID) {
	err: domain.Domain_Error
	app, err = create_app(&w.svc, ALICE, {"prj", "Photos", "", ".ninjy/apps/photos.json", "branch", "main"})
	ok(t, err, loc)
	view, view_err := get_app(&w.svc, ALICE, "photos")
	ok(t, view_err, loc)
	for e in view.envs {
		if e.env.name == .Prod do prod = e.env.env_id
		else do dev = e.env.env_id
	}
	return
}

granted :: proc(t: ^testing.T, w: ^World, loc := #caller_location) -> (app: domain.App, prod, dev: domain.App_Env_ID) {
	app, prod, dev = create(t, w, loc)
	ok(t, put_grant(&w.svc, ALICE, prod, "brg_a", false, "vault:v2:grant"), loc)
	ok(t, put_grant(&w.svc, ALICE, dev, "brg_a", false, "vault:v2:grant"), loc)
	return
}

// ended finishes every open run, as the reconciler would.
ended :: proc(w: ^World) {
	sqlite.exec(&w.conn, "UPDATE app_runs SET finished_at='t',status='stopped',desired='stopped' WHERE finished_at='';")
	w.seconds += 1
}

commit_of :: proc(run: domain.App_Run) -> string {
	return run.commit_sha[:1] if run.commit_sha != "" else ""
}

@(test)
test_create_app :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	app, _, _ := create(t, &w)
	testing.expect(t, app.slug == "photos" && app.owner_user_id == "alice" && app.release_kind == .Branch)
	view, _ := get_app(&w.svc, AGENT, string(app.app_id))
	testing.expect_value(t, len(view.envs), 2)
	for e in view.envs {
		testing.expect_value(t, len(e.env.url_label), 8)
		for c in e.env.url_label do testing.expect(t, strings.contains_rune(domain.APP_URL_LABEL_ALPHABET, c), e.env.url_label)
	}
	testing.expect(t, view.envs[0].env.url_label != view.envs[1].env.url_label && len(domain.APP_URL_LABEL_ALPHABET) == 31)
	for c in "0o1li" do testing.expect(t, !strings.contains_rune(domain.APP_URL_LABEL_ALPHABET, c))

	bad := []Create_App {
		{"prj", "X", "", ".ninjy/apps/../x.json", "branch", "main"}, {"prj", "X", "", "x.json", "branch", "main"}, {"prj", "X", "", ".ninjy/apps/.json", "branch", "main"},
		{"prj", "X", "", ".ninjy/apps/x.json", "commit", "main"}, {"prj", "X", "", ".ninjy/apps/x.json", "branch", ""}, {"prj", "", "", ".ninjy/apps/x.json", "tag", "v*"},
	}
	for input in bad {
		_, err := create_app(&w.svc, ALICE, input)
		testing.expectf(t, err.code == .Validation_Failed, "%v: %v", input, err)
	}
	_, err := create_app(&w.svc, ALICE, {"prj", "X", "", ".ninjy/apps/photos.json", "branch", "main"})
	testing.expect_value(t, err.cause, "app_exists")
	_, err = create_app(&w.svc, ALICE, {"prj_b", "X", "", ".ninjy/apps/x.json", "branch", "main"})
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	views, list_err := list_apps(&w.svc, ALICE, "")
	ok(t, list_err)
	testing.expect_value(t, len(views), 1)
}

// The address is random, retried when taken, and never made without randomness.
@(test)
test_url_label_is_unique :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	@(static) calls: int
	calls = 0
	// Two labels of a's, so the second environment must try again; 255 is past the last whole multiple.
	w.svc.random = proc(dst: []byte) -> bool {
		calls += 1
		for &b, i in dst do b = 255 if i % 2 == 0 else byte(0 if calls <= 2 else 1)
		return true
	}
	create(t, &w)
	view, _ := get_app(&w.svc, ALICE, "photos")
	testing.expect(t, view.envs[0].env.url_label == "aaaaaaaa" && view.envs[1].env.url_label == "bbbbbbbb" && calls == 3)
	w.svc.random = proc(dst: []byte) -> bool { return true } // always a's: taken
	_, err := create_app(&w.svc, ALICE, {"prj", "X", "", ".ninjy/apps/x.json", "branch", "main"})
	testing.expect_value(t, err.code, domain.Error_Code.Internal_Error)
	w.svc.random = proc(dst: []byte) -> bool { return false }
	_, err = create_app(&w.svc, ALICE, {"prj", "X", "", ".ninjy/apps/x.json", "branch", "main"})
	testing.expect_value(t, err.code, domain.Error_Code.Internal_Error)
	views, _ := list_apps(&w.svc, ALICE, "")
	testing.expect_value(t, len(views), 1) // nothing half made
}

// Nobody else sees, counts, guesses or changes an app, and a machine credential is nobody.
@(test)
test_apps_are_owner_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	app, prod, _ := granted(t, &w)
	run, _, run_err := run_app(&w.svc, ALICE, {env_id = prod})
	ok(t, run_err)
	looks, grants := w.looks, w.grants
	others := []contracts.Auth_Context {
		BOB, {kind = .Instance_Token, user_id = "bob", agent_instance_id = "inst_b"},
		{kind = .Bridge_Token, user_id = "alice", bridge_id = "brg_a"}, {kind = .Enrollment_Token, user_id = "alice"},
	}
	for who in others {
		expect :: proc(t: ^testing.T, err: domain.Domain_Error, loc := #caller_location) {
			testing.expect(t, err.code == .Not_Found && err.message == domain.APP_NOT_FOUND_MESSAGE, err.message, loc = loc)
		}
		for ref in ([]string{string(app.app_id), "photos", "app_missing", "missing", ""}) {
			_, err := get_app(&w.svc, who, ref); expect(t, err)
			_, _, err = list_versions(&w.svc, who, ref); expect(t, err)
			_, err = update_app(&w.svc, who, ref, {name = "X"}); expect(t, err)
			_, _, err = find_env(&w.svc, who, ref, "prod"); expect(t, err)
		}
		for env in ([]domain.App_Env_ID{prod, "appenv_missing", ""}) {
			choice := Choice{env_id = env}
			_, _, err := run_app(&w.svc, who, choice); expect(t, err)
			_, _, err = run_app(&w.svc, who, choice, true); expect(t, err)
			_, _, err = run_script(&w.svc, who, choice, "load", "{}"); expect(t, err)
			_, err = rollback(&w.svc, who, env, 0); expect(t, err)
			_, err = check_now(&w.svc, who, env); expect(t, err)
			_, _, _, err = get_package(&w.svc, who, env); expect(t, err)
			_, err = list_runs(&w.svc, who, env, 10); expect(t, err)
			_, err = grant_status(&w.svc, who, env); expect(t, err)
			expect(t, stop_app(&w.svc, who, env))
			expect(t, bind(&w.svc, who, env, "web", "brg_b"))
			expect(t, put_grant(&w.svc, who, env, "brg_a", false, "vault:v2:x"))
			expect(t, put_grant(&w.svc, who, env, "brg_a", true, "vault:v2:x"))
		}
		for id in ([]domain.App_Run_ID{run.run_id, "apprun_missing", ""}) {
			_, _, err := get_run(&w.svc, who, id); expect(t, err)
			_, err = run_log_session(&w.svc, who, id, "web"); expect(t, err)
			expect(t, stop_run(&w.svc, who, id))
			expect(t, put_run_input(&w.svc, who, id, "vault:v2:x"))
		}
		views, err := list_apps(&w.svc, who, "")
		testing.expect(t, len(views) == 0 && (err.code == .None || err.code == .Not_Found))
		views, err = list_apps(&w.svc, who, "prj")
		testing.expect(t, len(views) == 0 && err.code == .Not_Found)
		if who.user_id == "alice" {
			_, err = create_app(&w.svc, who, {"prj", "X", "", ".ninjy/apps/x.json", "branch", "main"}); expect(t, err)
		}
	}
	testing.expect(t, w.looks == looks && w.grants == grants, "a machine was asked for someone else")
	// The same name belongs to each owner apart, and another owner's bridge is never bound.
	_, err := create_app(&w.svc, BOB, {"prj_b", "P", "", ".ninjy/apps/photos.json", "branch", "main"})
	ok(t, err)
	mine, _ := get_app(&w.svc, ALICE, "photos")
	testing.expect_value(t, mine.app.app_id, app.app_id)
	testing.expect_value(t, bind(&w.svc, ALICE, prod, "web", "brg_b").code, domain.Error_Code.Not_Found)
	// An agent acts for its owner and is recorded as itself.
	ok(t, stop_app(&w.svc, AGENT, prod))
	stopped, _, _ := get_run(&w.svc, AGENT, run.run_id)
	testing.expect(t, stopped.stopped_by == {.Agent, "inst_a"} && stopped.started_by == {.User, "alice"})
}

@(test)
test_versions_and_updates :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	app, prod, _ := granted(t, &w)

	// Start takes what is published now. Starting again changes nothing and looks at nothing.
	run, note, err := run_app(&w.svc, ALICE, {env_id = prod})
	ok(t, err)
	testing.expect(t, commit_of(run) == "a" && run.source == .Published && note == "" && run.bridge_id == "brg_a")
	testing.expect(t, w.wanted == {"branch", "main", ".ninjy/apps/photos.json", ""})
	w.published = sha("b")
	looks := w.looks
	again, _, again_err := run_app(&w.svc, ALICE, {env_id = prod})
	ok(t, again_err)
	testing.expect(t, again.run_id == run.run_id && w.looks == looks)
	view, _ := get_app(&w.svc, ALICE, "photos")
	testing.expect(t, !view.envs[0].update_available && view.newest.?.number == 1)

	// The timer finds the next version. The running app goes on with its own.
	check_due(&w.svc)
	testing.expect_value(t, w.looks, looks) // not due yet
	w.seconds += CHECK_EVERY_SECONDS + 1
	check_due(&w.svc)
	testing.expect_value(t, w.looks, looks + 1)
	view, _ = get_app(&w.svc, ALICE, "photos")
	testing.expect(t, view.envs[0].update_available && view.envs[0].run.?.run_id == run.run_id && view.newest.?.number == 2 && view.newest.?.commit_sha == sha("b"))
	testing.expect(t, !view.envs[1].update_available)
	// The same commit again is the same version.
	_, err = check_now(&w.svc, ALICE, prod)
	ok(t, err)
	versions, newest, list_err := list_versions(&w.svc, ALICE, "photos")
	ok(t, list_err)
	testing.expect(t, len(versions) == 2 && versions[0].version_id == newest && versions[1].commit_sha == sha("a"))

	// Restart uses it; the old run is stopped in the same step and the new one waits for it.
	w.seconds += 1
	second, _, restart_err := run_app(&w.svc, ALICE, {env_id = prod}, true)
	ok(t, restart_err)
	first, _, _ := get_run(&w.svc, ALICE, run.run_id)
	testing.expect(t, commit_of(second) == "b" && second.run_id != run.run_id && first.desired == .Stopped && second.desired == .Running)
	view, _ = get_app(&w.svc, ALICE, "photos")
	testing.expect(t, !view.envs[0].update_available && view.envs[0].env.desired_state == .Running)

	// Rollback: the version before, while the newest stays known; a plain start is the newest again.
	w.seconds += 1
	old, rollback_err := rollback(&w.svc, ALICE, prod, 0)
	ok(t, rollback_err)
	view, _ = get_app(&w.svc, ALICE, "photos")
	testing.expect(t, commit_of(old) == "a" && view.envs[0].update_available)
	_, err = rollback(&w.svc, ALICE, prod, 0)
	testing.expect_value(t, err.cause, "no_previous_version")
	_, err = rollback(&w.svc, ALICE, prod, 9)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	ended(&w)
	second, _, err = run_app(&w.svc, ALICE, {env_id = prod})
	ok(t, err)
	testing.expect_value(t, commit_of(second), "b")
	_, _, err = run_app(&w.svc, ALICE, {env_id = prod, version = 1})
	testing.expect_value(t, err.cause, "already_running")
	ended(&w)
	second, _, err = run_app(&w.svc, ALICE, {env_id = prod, version = 1})
	ok(t, err)
	testing.expect_value(t, commit_of(second), "a")
	ended(&w)

	// A branch that was moved back publishes the older version again: newest is not the highest number.
	w.published = sha("a")
	second, _, err = run_app(&w.svc, ALICE, {env_id = prod})
	ok(t, err)
	_, newest, _ = list_versions(&w.svc, ALICE, "photos")
	testing.expect(t, commit_of(second) == "a" && newest == second.version_id)
	ended(&w)
	_, _, err = run_app(&w.svc, ALICE, {env_id = prod, commit_sha = sha("b")})
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)

	// A new rule knows no version, and is the one that is asked for.
	app, err = update_app(&w.svc, ALICE, "photos", {release_kind = "tag", release_ref = "v*"})
	ok(t, err)
	testing.expect(t, app.newest_version_id == "" && app.release_kind == .Tag)
	w.refusal = {code = .Forbidden, cause = "grant_mismatch", message = "grant it again"}
	_, _, err = run_app(&w.svc, ALICE, {env_id = prod})
	testing.expect(t, err.cause == "grant_mismatch" && w.wanted.ref_kind == "tag" && w.wanted.ref == "v*")
	// What a look found under a rule that was replaced meanwhile is dropped.
	w.refusal = {}
	w.during_look = proc(w: ^World) {
		w.during_look = nil
		update_app(&w.svc, ALICE, "photos", {release_kind = "branch", release_ref = "next"})
	}
	found, _ := check_now(&w.svc, ALICE, prod)
	view, _ = get_app(&w.svc, ALICE, "photos")
	testing.expect(t, found.reason == "rule_changed" && view.newest == nil && view.app.checked_at == "")
}

@(test)
test_start_when_the_machine_cannot_look :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	_, prod, _ := granted(t, &w)
	offline := domain.domain_error(.Bridge_Offline, "offline")
	// Nothing is known yet.
	w.refusal = offline
	_, _, err := run_app(&w.svc, ALICE, {env_id = prod})
	testing.expect_value(t, err.cause, REASON_BRIDGE_OFFLINE)
	w.refusal = {}
	_, err = check_now(&w.svc, ALICE, prod)
	ok(t, err)
	// The newest known version, and why.
	for refused in ([]domain.Domain_Error{offline, {code = .Vault_Locked}, {code = .Conflict, cause = "busy"}, {code = .Unprocessable_Entity, cause = "fetch_failed"}, {code = .Forbidden, cause = "grant_missing"}}) {
		w.refusal = refused
		run, note, run_err := run_app(&w.svc, ALICE, {env_id = prod})
		ok(t, run_err)
		testing.expect(t, commit_of(run) == "a" && note == error_reason(refused), note)
		view, _ := get_app(&w.svc, ALICE, "photos")
		testing.expect_value(t, view.app.check_error, note)
		ended(&w)
	}
	// The newest commit itself cannot run: an older one does not take its place, unless it is asked for.
	for cause in ([]string{"manifest_invalid", "manifest_missing", "ref_not_found", "grant_mismatch"}) {
		w.refusal = {code = .Conflict, cause = cause, message = "no"}
		_, _, err = run_app(&w.svc, ALICE, {env_id = prod})
		testing.expect_value(t, err.cause, cause)
	}
	run, _, run_err := run_app(&w.svc, ALICE, {env_id = prod, version = 1})
	ok(t, run_err)
	testing.expect_value(t, commit_of(run), "a")
	// The timer asks a machine that is away once a round, and no one whose experiment is off.
	_, err = create_app(&w.svc, ALICE, {"prj", "X", "", ".ninjy/apps/x.json", "branch", "main"})
	ok(t, err)
	_, x_prod, _ := find_env(&w.svc, ALICE, "x", "prod")
	ok(t, put_grant(&w.svc, ALICE, x_prod.env_id, "brg_a", false, "vault:v2:x"))
	_, err = create_app(&w.svc, BOB, {"prj_b", "B", "", ".ninjy/apps/b.json", "branch", "main"})
	ok(t, err)
	_, b_prod, _ := find_env(&w.svc, BOB, "b", "prod")
	ok(t, put_grant(&w.svc, BOB, b_prod.env_id, "brg_b", false, "vault:v2:x"))
	w.seconds += CHECK_EVERY_SECONDS + 1
	w.refusal, w.looks = offline, 0
	check_due(&w.svc)
	testing.expect_value(t, w.looks, 1)
	w.refusal, w.looks = {}, 0
	check_due(&w.svc) // the one that was skipped
	testing.expect_value(t, w.looks, 1)
	b, _ := get_app(&w.svc, BOB, "b")
	testing.expect_value(t, b.app.checked_at, "")
}

@(test)
test_dev_and_scripts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	_, prod, dev := granted(t, &w)
	// Dev has its own grant and rule, makes no version, and runs the commit that was found or asked for.
	run, _, err := run_app(&w.svc, ALICE, {env_id = dev})
	ok(t, err)
	testing.expect(t, run.source == .Dev && commit_of(run) == "a" && run.version_id == "" && w.wanted.ref_kind == "" && w.wanted.ref == "")
	ended(&w)
	run, _, err = run_app(&w.svc, ALICE, {env_id = dev, commit_sha = sha("c")})
	ok(t, err)
	testing.expect_value(t, commit_of(run), "c")
	ended(&w)
	w.refusal = domain.domain_error(.Bridge_Offline, "offline")
	note: string
	run, note, err = run_app(&w.svc, ALICE, {env_id = dev})
	ok(t, err)
	testing.expect(t, run.commit_sha == "" && note == REASON_BRIDGE_OFFLINE)
	ended(&w)
	w.refusal = {}
	versions, _, _ := list_versions(&w.svc, ALICE, "photos")
	testing.expect_value(t, len(versions), 0)
	for choice in ([]Choice{{env_id = dev, version = 1}, {env_id = dev, commit_sha = "main"}}) {
		_, _, err = run_app(&w.svc, ALICE, choice)
		testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	}

	// A script needs no app run before it: its package is known from the look.
	_, _, known, package_err := get_package(&w.svc, ALICE, prod)
	ok(t, package_err)
	testing.expect(t, !known)
	run, _, err = run_script(&w.svc, ALICE, {env_id = prod}, "load", `{"title":"hi","token":{"secret":true}}`)
	ok(t, err)
	testing.expect(t, run.script == "load" && commit_of(run) == "a" && run.inputs_json == `{"title":"hi","token":{"secret":true}}`)
	p, commit, now_known, _ := get_package(&w.svc, ALICE, prod)
	testing.expect(t, now_known && commit == sha("a") && len(p.scripts) == 1)
	for inputs in ([]string{`{"title":"hi","token":"hunter2"}`, `{"title":"hi","other":"x"}`, `{}`}) {
		_, _, err = run_script(&w.svc, ALICE, {env_id = prod}, "load", inputs)
		testing.expect(t, err.cause == "inputs_invalid" && !strings.contains(err.message, "hunter2"), err.message)
	}
	_, _, err = run_script(&w.svc, ALICE, {env_id = prod}, "nope", "{}")
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	// Beside a running app it uses that app's version, whatever is published now.
	_, _, err = run_app(&w.svc, ALICE, {env_id = prod})
	ok(t, err)
	w.published = sha("b")
	looks := w.looks
	run, _, err = run_script(&w.svc, ALICE, {env_id = prod}, "load", `{"title":"hi"}`)
	ok(t, err)
	testing.expect(t, commit_of(run) == "a" && w.looks == looks)
	runs, _ := list_runs(&w.svc, ALICE, prod, 10)
	testing.expect_value(t, len(runs), 3)
}

@(test)
test_grants_are_relayed_unread :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	_, prod, _ := create(t, &w)
	for sealed in ([]string{"", "plain", strings.concatenate({"vault:", strings.repeat("x", SEALED_GRANT_MAX_BYTES)})}) {
		testing.expect_value(t, put_grant(&w.svc, ALICE, prod, "brg_a", false, sealed).code, domain.Error_Code.Validation_Failed)
	}
	testing.expect_value(t, w.grants, 0)
	// The flag follows the bridge's answer.
	w.grant_refusal = {code = .Forbidden, cause = "grant_expired", message = "x"}
	testing.expect_value(t, put_grant(&w.svc, ALICE, prod, "brg_a", false, "vault:v2:x").cause, "grant_expired")
	views, err := grant_status(&w.svc, ALICE, prod)
	ok(t, err)
	testing.expect_value(t, len(views), 0)
	w.grant_refusal = {}
	ok(t, put_grant(&w.svc, ALICE, prod, "brg_a", false, "vault:v2:x"))
	testing.expect(t, w.grant_kind == "app_grant" && w.grant_sealed == "vault:v2:x")
	views, _ = grant_status(&w.svc, ALICE, prod)
	testing.expect(t, len(views) == 1 && views[0].bridge_id == "brg_a" && views[0].state == "granted")
	// The bridge's own answer is shown, not the flag.
	w.grant_refusal = {code = .Forbidden, cause = "grant_missing", message = "x"}
	views, _ = grant_status(&w.svc, ALICE, prod)
	testing.expect(t, len(views) == 1 && views[0].state == "grant_missing")
	// A removal that the bridge did not confirm keeps the flag.
	w.grant_refusal = domain.domain_error(.Bridge_Offline, "offline")
	testing.expect_value(t, put_grant(&w.svc, ALICE, prod, "brg_a", true, "vault:v2:x").code, domain.Error_Code.Bridge_Offline)
	views, _ = grant_status(&w.svc, ALICE, prod)
	testing.expect(t, len(views) == 1 && views[0].state == REASON_BRIDGE_OFFLINE)
	w.grant_refusal = {}
	ok(t, put_grant(&w.svc, ALICE, prod, "brg_a", true, "vault:v2:x"))
	ok(t, bind(&w.svc, ALICE, prod, "web", "brg_a"))
	views, _ = grant_status(&w.svc, ALICE, prod)
	testing.expect(t, w.grant_kind == "app_grant_remove" && len(views) == 1 && !views[0].flagged)
	ok(t, bind(&w.svc, ALICE, prod, "web", ""))
	views, _ = grant_status(&w.svc, ALICE, prod)
	testing.expect_value(t, len(views), 0)
}

// An AI connection (MCP) acts for its owner and is recorded as itself; it runs scripts with plain
// inputs only, and a refused start names the missing secrets (never a value) in its details.
@(test)
test_mcp_actor_plain_scripts_and_missing_secrets :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	_, prod, _ := granted(t, &w)
	MCP :: contracts.Auth_Context{kind = .Internal_User, user_id = "alice", mcp_grant_id = "mcpgrant_1"}
	INTERNAL :: contracts.Auth_Context{kind = .Internal_User, user_id = "alice"}
	actor, _ := app_actor(INTERNAL)
	testing.expect(t, actor == {.Internal, "alice"})

	run, _, err := run_script(&w.svc, MCP, {env_id = prod}, "load", `{"title":"hi"}`, plain_only = true)
	ok(t, err)
	testing.expect(t, run.started_by == {.Mcp, "mcpgrant_1"} && run.inputs_json == `{"title":"hi"}`)
	// A secret input named, even as a placeholder, is refused before anything is recorded.
	runs_before, _ := list_runs(&w.svc, ALICE, prod, 10)
	_, _, err = run_script(&w.svc, MCP, {env_id = prod}, "load", `{"title":"hi","token":{"secret":true}}`, plain_only = true)
	testing.expect(t, err.code == .Conflict && err.cause == REASON_INPUTS_NEED_UI, err.cause)
	runs_after, _ := list_runs(&w.svc, ALICE, prod, 10)
	testing.expect_value(t, len(runs_after), len(runs_before))
	// The UI path (not plain_only) still takes it, to be followed by put_run_input.
	_, _, err = run_script(&w.svc, ALICE, {env_id = prod}, "load", `{"title":"hi","token":{"secret":true}}`)
	ok(t, err)
	ended(&w)

	app_run, _, start_err := run_app(&w.svc, MCP, {env_id = prod})
	ok(t, start_err)
	testing.expect(t, app_run.started_by == {.Mcp, "mcpgrant_1"})
	ok(t, stop_app(&w.svc, MCP, prod))
	stopped, _, _ := get_run(&w.svc, ALICE, app_run.run_id)
	testing.expect(t, stopped.stopped_by == {.Mcp, "mcpgrant_1"})
	view, _ := get_app(&w.svc, ALICE, "photos")
	for e in view.envs do if e.env.env_id == prod {
		testing.expect(t, e.env.desired_state == .Stopped && e.env.desired_changed_by == {.Mcp, "mcpgrant_1"})
	}
	ended(&w)

	// The package now declares secrets that have no value: the names come back, in the details too.
	if !testing.expect(t, sqlite.exec(&w.conn, `UPDATE app_packages SET package_json=json_set(package_json,'$.processes[0].secrets',json('["API_KEY","DB_URL"]'));`)) do return
	_, _, err = run_app(&w.svc, MCP, {env_id = prod, version = 1})
	testing.expect(t, err.code == .Conflict && err.cause == REASON_SECRET_MISSING, err.cause)
	testing.expect_value(t, err.details_json, `{"secrets":["API_KEY","DB_URL"]}`)
}
