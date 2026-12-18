#+build !windows
package main

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import app_manifest "odin_test:lib/app_manifest"
import local_socket "odin_test:lib/local_socket"
import vault "odin_test:lib/vault"

// App sessions: prepare, ports, environment and start rules, against real local repositories. No
// pty-host runs here, except in the opt-in live test at the end.

@(private = "file")
Fixture :: struct {
	dir, origin, project, data: string, // temp
	gate:   App_Gate,
	target: App_Target,
	head:   string,
}

@(private = "file")
unlocked :: proc() -> Vault_Status { return .Unlocked }
@(private = "file")
locked :: proc() -> Vault_Status { return .Locked }

@(private = "file")
git :: proc(t: ^testing.T, dir: string, args: ..string, loc := #caller_location) -> string {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "git", "-C", dir, "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false")
	append(&argv, ..args)
	state, out, errs, err := os.process_exec({command = argv[:]}, context.temp_allocator)
	testing.expectf(t, err == nil && state.success, "git %v: %s", args, string(errs), loc = loc)
	return strings.trim_space(string(out))
}

@(private = "file")
publish :: proc(t: ^testing.T, f: ^Fixture, processes: string, loc := #caller_location) {
	_ = os.make_directory_all(bridge_app_join(f.project, "/.ninjy/apps"))
	publish_manifest(t, f, bridge_app_join(`{"version":1,"name":"Demo","volumes":{"db":{}},"processes":{`, processes, `}}`), loc)
}

@(private = "file")
publish_manifest :: proc(t: ^testing.T, f: ^Fixture, manifest: string, loc := #caller_location) {
	testing.expect(t, os.write_entire_file(bridge_app_join(f.project, "/.ninjy/apps/demo.json"), manifest) == nil, loc = loc)
	git(t, f.project, "add", "-A", loc = loc)
	git(t, f.project, "commit", "-q", "--allow-empty", "-m", "v", loc = loc)
	git(t, f.project, "push", "-q", "--force", "origin", "HEAD:main", loc = loc)
	f.head = git(t, f.project, "rev-parse", "HEAD", loc = loc)
}

@(private = "file")
grant :: proc(t: ^testing.T, f: ^Fixture, ref := "main", loc := #caller_location) {
	op := App_Grant_Op{grant = {1, "brg_a", "app_s", "env_s", "prj_s", f.project, ".ninjy/apps/demo.json", "branch", ref}}
	testing.expect_value(t, app_grant_apply(f.data, &op), App_Grant_Error.None, loc)
}

@(private = "file")
revoke :: proc(f: ^Fixture) {
	op := App_Grant_Op{remove = true, grant = {app_id = "app_s", env_id = "env_s"}}
	_ = app_grant_apply(f.data, &op)
}

@(private = "file")
setup :: proc(t: ^testing.T, name, processes: string) -> (f: Fixture) {
	// The data directory is hostile text on purpose: volume paths hold it.
	f.dir = fmt.tprintf("%s/.cache/heimdall-tests/app-session-%s-%d", os.get_env("HOME", context.temp_allocator), name, os.get_pid())
	vcs_test_rm(f.dir)
	f.origin, f.project, f.data = bridge_app_join(f.dir, "/origin.git"), bridge_app_join(f.dir, "/project"), bridge_app_join(f.dir, "/da'ta $(touch pwned)")
	_ = os.make_directory_all(f.project)
	_ = os.make_directory_all(f.data)
	git(t, f.dir, "init", "-q", "--bare", "-b", "main", f.origin)
	git(t, f.dir, "init", "-q", "-b", "main", f.project)
	git(t, f.project, "remote", "add", "origin", f.origin)
	f.gate, f.target = {f.data, "brg_a", unlocked}, {"app_s", "env_s", "prj_s"}
	publish(t, &f, processes)
	grant(t, &f)
	return f
}

@(private = "file")
prepare :: proc(t: ^testing.T, f: ^Fixture, want := "", wanted := "", loc := #caller_location) {
	commit, err := app_prepare_now(&f.gate, f.target, wanted)
	testing.expectf(t, err.code == want, "got %q (%s %s), wanted %q", err.code, err.message, err.log_tail, want, loc = loc)
	delete(commit)
	bridge_app_error_destroy(err)
}

@(private = "file")
start :: proc(f: ^Fixture, run: string, process := "web", session := "sh_s", seq := 0) -> App_Start {
	volumes := make([]contracts.App_Volume_Wire, 2, context.temp_allocator)
	volumes[0], volumes[1] = {"db", true}, {"log", true}
	return {app_id = f.target.app_id, env_id = f.target.env_id, project_id = f.target.project_id, session_id = session, owner_user_id = "usr_s", run_id = run, process = process, commit = f.head, run_seq = seq, volumes = volumes}
}

@(private = "file")
plan_code :: proc(f: ^Fixture, m: ^Bridge_Shell_Session_Map, s: App_Start) -> string {
	s := s
	plan, code, _ := app_plan(&f.gate, m, &s)
	app_plan_destroy(&plan)
	return code
}

@(private = "file")
value :: proc(env: [][2]string, name: string) -> string {
	for pair in env do if pair[0] == name do return pair[1]
	return "<unset>"
}

@(private = "file")
map_destroy :: proc(m: ^Bridge_Shell_Session_Map) {
	for _, s in m.sessions do bridge_shell_session_free_fields(s, bridge_shell_session_map_allocator(m))
	delete(m.sessions)
}

@(private = "file")
add_session :: proc(m: ^Bridge_Shell_Session_Map, s: Bridge_Shell_Session) {
	copy := bridge_shell_session_clone(s, bridge_shell_session_map_allocator(m))
	bridge_shell_session_register(m, &copy)
}

// One grant covers the app and its scripts: preparing builds both.
@(test)
test_app_session_mixed_package :: proc(t: ^testing.T) {
	f := setup(t, "mixed", `"web":{"run":"./run","role":"web"}`)
	defer vcs_test_rm(f.dir)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	publish_manifest(t, &f, `{"version":1,"name":"Demo","volumes":{"db":{"shared":true}},
		"processes":{"web":{"run":"./run","role":"web","volumes":{"db":"DB_DIR"}}},
		"scripts":{"tidy":{"run":"./tidy","role":"web","build":"echo tidy > tidy-built.txt","needs":["web"],"volumes":{"db":"DB_DIR"}}}}`)
	prepare(t, &f)
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_mixed")), "")
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_script", "missing")), "app_unknown_process")
	built := bridge_app_join(f.data, "/apps/app_s/code/", f.head, "/tidy-built.txt")
	testing.expect(t, os.exists(built), built)

	// A failing script build fails the preparation.
	publish_manifest(t, &f, `{"version":1,"name":"Demo","scripts":{"tidy":{"run":"./tidy","role":"web","build":"exit 3"}}}`)
	prepare(t, &f, "build_failed")
}

// Only what was prepared under exactly the grant in force may start.
@(test)
test_app_session_grant_checks :: proc(t: ^testing.T) {
	f := setup(t, "grant", `"web":{"run":"./run","role":"web","port":"http","build":"echo built > built.txt"}`)
	defer vcs_test_rm(f.dir)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	s := start(&f, "run_grant")
	testing.expect_value(t, plan_code(&f, &m, s), "app_not_prepared") // a grant alone is not enough
	prepare(t, &f)
	testing.expect_value(t, plan_code(&f, &m, s), "")

	// Locked vault, and anything that is not what the grant says.
	f.gate.vault = locked
	testing.expect_value(t, plan_code(&f, &m, s), "vault_locked")
	prepare(t, &f, "vault_locked")
	testing.expect_value(t, app_prepare_begin(&f.gate, f.target, ""), "vault_locked")
	_, status_code := app_prepare_status(&f.gate, f.target, "")
	testing.expect_value(t, status_code, "vault_locked")
	f.gate.vault = unlocked
	for i in 0 ..< 4 {
		bad := s
		want := "grant_mismatch"
		switch i {
		case 0: bad.app_id = "app_other"
		case 1: bad.project_id = "prj_other"
		case 2: bad.env_id, want = "env_other", "grant_missing"
		case 3: bad.project_id, want = "", "grant_invalid" // "" never means any
		}
		testing.expect_value(t, plan_code(&f, &m, bad), want)
		testing.expect_value(t, app_prepare_begin(&f.gate, {bad.app_id, bad.env_id, bad.project_id}, ""), want)
	}
	for i in 0 ..< 4 {
		bad := s
		want := "invalid_payload"
		switch i {
		case 0: bad.session_id = "../x"
		case 1: bad.run_id = "a/b"
		case 2: bad.process, want = "nope", "app_unknown_process"
		case 3: bad.commit, want = strings.repeat("a", 40, context.temp_allocator), "app_not_prepared"
		}
		testing.expect_value(t, plan_code(&f, &m, bad), want)
	}

	// Offline is fine: a start never fetches.
	_ = os.rename(f.origin, bridge_app_join(f.dir, "/gone.git"))
	testing.expect_value(t, plan_code(&f, &m, s), "")
	_ = os.rename(bridge_app_join(f.dir, "/gone.git"), f.origin)

	// Another rule: the earlier commit is on disk, and refused. The old rule restores it.
	grant(t, &f, "side")
	testing.expect_value(t, plan_code(&f, &m, s), "app_not_prepared")
	grant(t, &f)
	testing.expect_value(t, plan_code(&f, &m, s), "")
	// An unfinished build, and removed code.
	marker := bridge_app_join(f.data, "/apps/app_s/state/code-", f.head, "/build-web")
	_ = os.remove(marker)
	testing.expect_value(t, plan_code(&f, &m, s), "app_not_prepared")
	prepare(t, &f)
	testing.expect_value(t, plan_code(&f, &m, s), "")
	_, prune_err := bridge_app_prune(f.data, "app_s", {})
	testing.expect_value(t, prune_err.code, "")
	testing.expect_value(t, plan_code(&f, &m, s), "app_not_prepared")
	prepare(t, &f, wanted = f.head)
	// Revoked.
	revoke(&f)
	testing.expect_value(t, plan_code(&f, &m, s), "grant_missing")
	prepare(t, &f, "grant_missing")
}

// The grant is checked between steps: a build that removes it is not followed by another one.
@(test)
test_app_session_prepare_stops_on_revoke :: proc(t: ^testing.T) {
	f := setup(t, "revoke", "")
	defer vcs_test_rm(f.dir)
	build := `"a":{"run":"./a","role":"web","build":"rm ../../../../app-grants/env_s.json"},"b":{"run":"./b","role":"web","build":"touch second"}`
	publish(t, &f, build)
	prepare(t, &f, "grant_missing")
	code_dir := bridge_app_join(f.data, "/apps/app_s/code/", f.head)
	testing.expect(t, os.is_dir(code_dir))
	testing.expect(t, !os.exists(bridge_app_join(code_dir, "/second")), "built after the grant was removed")
	testing.expect(t, !os.exists(bridge_app_join(f.data, "/app-prepared/env_s/", f.head)))
}

@(test)
test_app_session_prepare_async :: proc(t: ^testing.T) {
	f := setup(t, "async", `"web":{"run":"run secret-command","role":"web","port":"http","expose":true,"needs":["db"],"health":{"http":"/ok"}},"db":{"run":"./db","role":"gpu","port":"tcp","build":"sleep 0.3; echo noise; exit 3"}`)
	defer vcs_test_rm(f.dir)
	// The job outlives this test's allocators by design; its target is this process's own.
	target := f.target
	target.env_id = "env_s"
	wait :: proc(t: ^testing.T, f: ^Fixture) -> App_Prepare_Status {
		for _ in 0 ..< 600 {
			status, code := app_prepare_status(&f.gate, f.target, "")
			testing.expect_value(t, code, "")
			if status.state != "running" do return status
			time.sleep(20 * time.Millisecond)
		}
		return {}
	}
	testing.expect_value(t, app_prepare_begin(&f.gate, target, "main"), "invalid_commit")
	testing.expect_value(t, app_prepare_begin(&f.gate, target, ""), "")
	testing.expect_value(t, app_prepare_begin(&f.gate, target, ""), "") // the same work
	testing.expect_value(t, app_prepare_begin(&f.gate, target, f.head), "busy")
	status := wait(t, &f)
	testing.expect_value(t, status.state, "failed")
	testing.expect_value(t, status.error, "build_failed")
	testing.expect(t, !strings.contains(status.log, "noise"), "build output leaves unsealed")

	publish(t, &f, `"web":{"run":"run secret-command","role":"web","port":"http","expose":true,"needs":["db"],"health":{"http":"/ok"}},"db":{"run":"./db","role":"gpu","port":"tcp"}`)
	testing.expect_value(t, app_prepare_begin(&f.gate, target, ""), "")
	status = wait(t, &f)
	testing.expect_value(t, status.state, "ready")
	testing.expect_value(t, status.commit, f.head)
	testing.expect(t, len(status.processes) == 2 && status.processes[0].port == "http" && status.processes[0].expose && status.processes[0].needs[0] == "db" && status.processes[1].role == "gpu")
	wire, _ := json.marshal(status, allocator = context.temp_allocator)
	testing.expect(t, !strings.contains(string(wire), "secret-command"), "a command leaves the bridge")
	// Ready is read from disk, for the grant in force.
	by_commit, _ := app_prepare_status(&f.gate, target, f.head)
	testing.expect_value(t, by_commit.state, "ready")
	grant(t, &f, "side")
	other, _ := app_prepare_status(&f.gate, target, f.head)
	testing.expect_value(t, other.state, "none")
}

@(test)
test_app_session_environment :: proc(t: ^testing.T) {
	f := setup(t, "env", `"web":{"run":"printf '%s|%s|%s' \"$PORT\" \"$DB_DIR\" \"$NINJY_SVC_MY_API_URL\"; touch \"$DB_DIR/kept\"","role":"web","port":"http","needs":["my-api","job"],"volumes":{"db":"DB_DIR"}},"my-api":{"run":"./api","role":"web","port":"tcp"},"job":{"run":"./job","role":"web"},"sec":{"run":"./sec","role":"web","secrets":["API_KEY"]}`)
	defer vcs_test_rm(f.dir)
	prepare(t, &f)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	s := start(&f, "run_env")
	plan, code, _ := app_plan(&f.gate, &m, &s)
	if !testing.expect_value(t, code, "") do return
	testing.expect_value(t, plan.cwd, bridge_app_join(f.data, "/apps/app_s/code/", f.head))
	volume := bridge_app_join(f.data, "/apps/app_s/env_s/volumes/db")
	testing.expect_value(t, value(plan.env, "DB_DIR"), volume)
	testing.expect_value(t, value(plan.env, "PORT"), bridge_app_itoa(plan.port))
	testing.expect_value(t, value(plan.env, "NINJY_SVC_MY_API_HOST"), "127.0.0.1")
	testing.expect_value(t, value(plan.env, "NINJY_SVC_JOB_PORT"), "<unset>")
	// The service gets the very port its user was told.
	api := start(&f, "run_env", "my-api", "sh_api")
	api_plan, api_code, _ := app_plan(&f.gate, &m, &api)
	testing.expect_value(t, api_code, "")
	testing.expect_value(t, value(plan.env, "NINJY_SVC_MY_API_URL"), bridge_app_join("tcp://127.0.0.1:", bridge_app_itoa(api_plan.port)))
	testing.expect(t, api_plan.port != plan.port && api_plan.port > 0)
	app_plan_destroy(&api_plan)

	// Run the request the way the pty-host does: values are data, never shell text.
	req := app_spawn_request(&plan, s.session_id)
	defer bridge_pty_host_spawn_request_delete(req)
	for arg in req.argv do testing.expect(t, !strings.contains(arg, volume))
	env := make([dynamic]string, context.temp_allocator)
	append(&env, "PATH=/usr/bin:/bin")
	for pair in req.env do append(&env, bridge_app_join(pair[0], "=", pair[1]))
	argv := make([]string, len(req.argv), context.temp_allocator)
	copy(argv, req.argv)
	state, out, _, err := os.process_exec({command = argv, env = env[:], working_dir = req.cwd}, context.temp_allocator)
	testing.expect(t, err == nil && state.success)
	testing.expect_value(t, string(out), bridge_app_join(value(req.env, "PORT"), "|", volume, "|", value(req.env, "NINJY_SVC_MY_API_URL")))
	testing.expect(t, os.exists(bridge_app_join(volume, "/kept")) && !os.exists(bridge_app_join(req.cwd, "/pwned")))

	// Secrets: none without a value, only declared names, and never in the spec.
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_env", "sec", "sh_sec")), "app_secrets_unavailable")
	gate_allowed, _ := app_allowed(&f.gate, f.target)
	opened, _ := app_open_prepared(&f.gate, &gate_allowed, f.head)
	defer bridge_app_code_destroy(&opened)
	process := &opened.manifest.processes[3]
	ref := Bridge_App_Session{app_id = "app_s", env_id = "env_s", run_id = "run_env", process = "sec", commit = f.head}
	with, _, with_code, _, _ := app_env(&m, f.data, ref, &opened.manifest, process, {{"API_KEY", "hunter2"}, {"LD_PRELOAD", "x"}})
	defer app_env_delete(with)
	testing.expect_value(t, with_code, "")
	testing.expect(t, value(with, "API_KEY") == "hunter2" && value(with, "LD_PRELOAD") == "<unset>")
	for bad in ([]string{"code", "trash", "../x"}) {
		_, bad_code := app_volume_directory(f.data, "app_s", bad, "db", true)
		testing.expect_value(t, bad_code, "app_volume_failed")
	}
}

// A look at origin: the newest commit under the grant, its names, and nothing checked out, built or run.
@(test)
test_app_release_only_looks :: proc(t: ^testing.T) {
	f := setup(t, "release", `"web":{"run":"run secret-command","role":"web","build":"touch built"}`)
	defer vcs_test_rm(f.dir)
	MANIFEST :: ".ninjy/apps/demo.json"
	want := App_Release_Wanted{"branch", "main", MANIFEST, ""}
	release, code, _ := app_release(&f.gate, f.target, want)
	testing.expect(t, code == "" && release.commit == f.head && release.ref == "main" && len(release.manifest_hash) == 64, code)
	testing.expect(t, len(release.processes) == 1 && release.processes[0].name == "web" && len(release.scripts) == 0)
	wire, _ := json.marshal(release, allocator = context.temp_allocator)
	testing.expect(t, !strings.contains(string(wire), "secret-command") && !strings.contains(string(wire), "touch"), "a command leaves the bridge")
	entries, _ := os.read_all_directory_by_path(bridge_app_join(f.data, "/apps/app_s/code"), context.temp_allocator)
	testing.expect_value(t, len(entries), 0)
	testing.expect(t, !os.exists(bridge_app_join(f.data, "/app-prepared/env_s")))
	status, _ := app_prepare_status(&f.gate, f.target, f.head)
	testing.expect_value(t, status.state, "none")

	// A new commit is seen; an older one of the branch may be named, another one not.
	first := f.head
	publish_manifest(t, &f, `{"version":1,"name":"Demo","scripts":{"load":{"run":"./load","role":"web"}}}`)
	release, code, _ = app_release(&f.gate, f.target, want)
	testing.expect(t, code == "" && release.commit == f.head && release.commit != first && len(release.scripts) == 1, code)
	named := want
	named.commit = first
	release, code, _ = app_release(&f.gate, f.target, named)
	testing.expect(t, code == "" && release.commit == first, code)
	named.commit = strings.repeat("d", 40, context.temp_allocator)
	_, code, _ = app_release(&f.gate, f.target, named)
	testing.expect_value(t, code, "commit_not_published")
	// What the Hub believes must be what was granted. Without a rule of its own it takes the granted one.
	for bad in ([]App_Release_Wanted{{"branch", "side", MANIFEST, ""}, {"tag", "main", MANIFEST, ""}, {"branch", "main", ".ninjy/apps/other.json", ""}, {"", "", "", ""}}) {
		_, code, _ = app_release(&f.gate, f.target, bad)
		testing.expect_value(t, code, "grant_mismatch")
	}
	_, code, _ = app_release(&f.gate, f.target, {"", "", MANIFEST, ""})
	testing.expect_value(t, code, "")
	publish_manifest(t, &f, `{"version":1}`)
	_, code, _ = app_release(&f.gate, f.target, want)
	testing.expect_value(t, code, "manifest_invalid")

	gate := f.gate
	gate.vault = locked
	_, code, _ = app_release(&gate, f.target, want)
	testing.expect_value(t, code, "vault_locked")
	other := f.target
	other.project_id = "prj_other"
	_, code, _ = app_release(&f.gate, other, want)
	testing.expect_value(t, code, "grant_mismatch")
	revoke(&f)
	_, code, _ = app_release(&f.gate, f.target, want)
	testing.expect_value(t, code, "grant_missing")
}

@(test)
test_app_session_ports :: proc(t: ^testing.T) {
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	one, ok_one := app_port_reserve(&m, "run_p1", "web")
	two, ok_two := app_port_reserve(&m, "run_p2", "web")
	again, _ := app_port_reserve(&m, "run_p1", "web")
	testing.expect(t, ok_one && ok_two && one != two && again == one)
	listener, err := net.listen_tcp({address = net.IP4_Loopback, port = one})
	testing.expect(t, err == nil)
	testing.expect(t, !app_port_free(one) && !app_port_wait_free(one, 60 * time.Millisecond))
	net.close(listener)
	testing.expect(t, app_port_wait_free(one, time.Second))
	// After a bridge restart the port comes from the adopted session.
	add_session(&m, {session_id = "sh_adopted", kind = .App, status = .Running, server_port = 45555, app = {run_id = "run_p3", process = "web"}})
	adopted, _ := app_port_reserve(&m, "run_p3", "web")
	testing.expect_value(t, adopted, 45555)
}

@(test)
test_app_session_start_rules :: proc(t: ^testing.T) {
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	ref := Bridge_App_Session{app_id = "app_s", env_id = "env_s", run_id = "run_r", process = "web", commit = strings.repeat("a", 40, context.temp_allocator)}
	add_session(&m, {session_id = "sh_r", owner_user_id = "usr_s", kind = .App, status = .Running, run_seq = 2, pid = 7, server_port = 4000, app = ref})
	add_session(&m, {session_id = "sh_run", owner_user_id = "usr_s", kind = .Server, status = .Running})
	base := App_Start{app_id = "app_s", env_id = "env_s", project_id = "prj_s", session_id = "sh_r", owner_user_id = "usr_s", run_id = "run_r", process = "web", commit = ref.commit, run_seq = 3}
	check :: proc(t: ^testing.T, m: ^Bridge_Shell_Session_Map, s: App_Start, want_decision: App_Start_Decision, want: string, loc := #caller_location) {
		s := s
		decision, live, code := app_start_session(m, &s)
		testing.expect_value(t, code, want, loc)
		testing.expect_value(t, decision, want_decision, loc)
		if decision == .Running do testing.expect(t, live.pid == 7 && live.port == 4000, loc = loc)
	}
	check(t, &m, base, .Restart, "")
	s := base
	s.run_seq = 2 // the same start again: the Hub did not learn the outcome
	check(t, &m, s, .Running, "")
	bridge_shell_session_update_status(&m, "sh_r", .Exited, 1, true)
	check(t, &m, s, .New, "app_run_ended") // it ran already and is never run twice
	bridge_shell_session_update_status(&m, "sh_r", .Running, 0, false)
	s.run_seq = 1 // an older one
	check(t, &m, s, .New, "app_session_mismatch")
	s = base
	s.commit = strings.repeat("b", 40, context.temp_allocator)
	check(t, &m, s, .New, "app_session_mismatch")
	s = base
	s.session_id = "sh_other" // the process is already running
	check(t, &m, s, .New, "app_already_running")
	s.process = "api"
	check(t, &m, s, .New, "")
	s.session_id = "sh_run" // another kind's session
	check(t, &m, s, .New, "app_session_mismatch")
}

// The other commands never start, restart or re-port an app.
@(test)
test_app_session_other_commands_refuse :: proc(t: ^testing.T) {
	app_kind, app_ok := bridge_shell_session_kind_from_str("app")
	testing.expect(t, app_ok)
	testing.expect_value(t, app_kind, Bridge_Shell_Session_Kind.App)
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	no_host := pty_host_test_install_no_host()
	defer pty_host_test_restore_socket(no_host)
	add_session(&bridge_shell_session_map, {session_id = "sh_app_other", shell_id = "sh_app_other", kind = .App, status = .Running, server_port = 4000, app = {run_id = "run_o", process = "web"}})
	defer {
		heap := bridge_shell_session_map_allocator(&bridge_shell_session_map)
		sync.mutex_lock(&bridge_shell_session_map.mu)
		_, gone := delete_key(&bridge_shell_session_map.sessions, "sh_app_other")
		sync.mutex_unlock(&bridge_shell_session_map.mu)
		bridge_shell_session_free_fields(gone, heap)
	}
	bridge_hub_handle_shell_start(nil, `{"type":"shell_start","session_id":"sh_app_new","command_id":"c1","kind":"app","cmd":"true"}`)
	testing.expect(t, !bridge_shell_session_exists(&bridge_shell_session_map, "sh_app_new"))
	bridge_hub_handle_shell_restart(nil, `{"type":"shell_restart","session_id":"sh_app_other","command_id":"c2","run_seq":9}`)
	{
		// Sealed, so the refusal below is the app rule and not the missing seal.
		f := sealed_test_open()
		defer sealed_test_close(&f)
		sealed := sealed_test_seal(sealed_test_doc("shell_set_port", "sh_app_other", `{"server_port":22}`))
		bridge_hub_handle_shell_set_port(nil, fmt.tprintf(`{{"type":"shell_set_port","session_id":"sh_app_other","command_id":"c3","sealed_op":%q}}`, sealed))
	}
	s, _ := bridge_shell_session_scalars(&bridge_shell_session_map, "sh_app_other")
	testing.expect(t, s.server_port == 4000 && s.status == .Running)
	// The wire the Hub sends: flat members.
	cmd: App_Start
	testing.expect(t, json.unmarshal_string(`{"type":"app_start","app_id":"a","env_id":"e","project_id":"p","run_id":"r","run_seq":4,"cmd":"evil"}`, &cmd, .JSON, context.temp_allocator) == nil)
	testing.expect(t, cmd.app_id == "a" && cmd.env_id == "e" && cmd.project_id == "p" && cmd.run_id == "r" && cmd.run_seq == 4)
	found, streams := false, false
	for feature in bridge_runtime_features() {
		found ||= feature == contracts.BRIDGE_FEATURE_APP_SESSION_V1
		streams ||= feature == contracts.BRIDGE_FEATURE_APP_STREAMS_V1
	}
	testing.expect(t, found && streams)
	// Remote needs arrive as a list of names and protocols.
	testing.expect(t, json.unmarshal_string(`{"type":"app_start","run_id":"r","remote_needs":[{"service":"api","protocol":"tcp"}]}`, &cmd, .JSON, context.temp_allocator) == nil)
	testing.expect(t, len(cmd.remote_needs) == 1 && cmd.remote_needs[0].service == "api" && cmd.remote_needs[0].protocol == "tcp")
}

// The spec keeps ids only, and reconcile adopts an app after a bridge restart.
@(test)
test_app_session_spec_and_reconcile :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/.cache/heimdall-tests/app-session-spec-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	vcs_test_rm(dir)
	defer vcs_test_rm(dir)
	ref := Bridge_App_Session{app_id = "app_s", env_id = "env_s", run_id = "run_x", process = "web", commit = strings.repeat("c", 40, context.temp_allocator), health = "http:/ok", volumes = "db\n", remote = "api=41234\n"}
	bridge_shell_session_save_spec(dir, {session_id = "sh_x", shell_id = "sh_x", owner_user_id = "usr_s", kind = .App, status = .Running, pid = 1, server_port = 4321, run_seq = 2, app = ref, pty_host = true})
	raw, _ := os.read_entire_file(bridge_app_join(dir, "/shell_sessions/sh_x.json"), context.temp_allocator)
	testing.expect(t, strings.contains(string(raw), `"cmd":""`) && !strings.contains(string(raw), "env\":"), string(raw))
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	// The shell reconcile leaves apps to the hosted-process core, which adopts it from the spec (a
	// session started before the ledger existed: no record, a roster row without meta).
	bridge_shell_session_reconcile(&m, {{instance_id = "sh_x", pid = 77, alive = true}}, dir)
	testing.expect(t, !bridge_shell_session_exists(&m, "sh_x"))
	sync.mutex_lock(&bridge_test_config_mutex)
	fake: Hosted_Fake_Daemon
	hosted_fake_daemon_init(&fake)
	hosted_fake_daemon_hold(&fake, "sh_x", 77, true)
	previous := hosted_fake_install(&fake)
	adopted := bridge_hosted_reconcile_apps(&m, dir)
	hosted_fake_restore(previous)
	hosted_fake_daemon_destroy(&fake)
	hosted_gate_reset()
	sync.mutex_unlock(&bridge_test_config_mutex)
	testing.expect(t, adopted)
	record, recorded := hosted_ledger_get(dir, APP_HOSTED_KIND, "sh_x")
	testing.expect(t, recorded && record.generation == 2 && record.identity.pid == 77 && record.state == .Running, fmt.tprint(record))
	s, ok := bridge_shell_session_snapshot(&m, "sh_x")
	defer bridge_shell_session_snapshot_destroy(&m, s)
	testing.expect(t, ok && s.kind == .App && s.app == ref && s.pid == 77 && s.server_port == 4321 && s.run_seq == 2 && s.status == .Running)
	frame := bridge_shell_inventory_build(&m)
	defer delete(frame)
	testing.expect(t, strings.contains(frame, `"kind":"app"`) && strings.contains(frame, `"app_run_id":"run_x"`), frame)
	// A kill is accepted like any other session's: its daemon key is known.
	key, has_key := bridge_shell_session_shell_id(&m, "sh_x")
	testing.expect(t, has_key && key == "sh_x")
	bridge_shell_session_str_delete(&m, key)
}

// ── Runs: volume rule, script inputs, status ────────────────────────────────

@(private = "file")
SCRIPTS :: `{"version":1,"name":"Demo","volumes":{"db":{},"log":{"shared":true}},
	"processes":{"web":{"run":"./run","role":"web","port":"tcp","volumes":{"db":"DB_DIR","log":"LOG_DIR"}}},
	"scripts":{
		"tidy":{"run":"./tidy","role":"web","volumes":{"db":"DB_DIR"}},
		"report":{"run":"./report","role":"web","needs":["web"],"volumes":{"log":"LOG_DIR"},"timeout":60},
		"load":{"run":"./load","role":"web","inputs":[
			{"name":"title","type":"text","label":"Title","required":true},
			{"name":"dry","type":"toggle","label":"Dry"},
			{"name":"tags","type":"multi-choice","label":"Tags","options":["a","b"]},
			{"name":"photos","type":"file","label":"Photos"},
			{"name":"token","type":"secret","label":"Token"}]}}}`

@(test)
test_app_run_volume_rule :: proc(t: ^testing.T) {
	f := setup(t, "volumes", `"web":{"run":"./run","role":"web"}`)
	defer vcs_test_rm(f.dir)
	publish_manifest(t, &f, SCRIPTS)
	prepare(t, &f)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	live :: proc(m: ^Bridge_Shell_Session_Map, run, process, volumes: string, script := false, env := "env_s") {
		add_session(m, {session_id = bridge_app_join("sh_", run, process, env), kind = .App, status = .Running, server_port = 4001, app = {app_id = "app_s", env_id = env, run_id = run, process = process, volumes = volumes, script = script}})
	}
	// Another environment and a shared volume never clash; a process's own volume does.
	live(&m, "run_d", "web", "db\nlog\n", env = "env_dev")
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_t", "tidy")), "")
	live(&m, "run_a", "web", "db\nlog\n")
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_t", "tidy")), "app_volume_in_use")
	s := start(&f, "run_rep", "report")
	testing.expect_value(t, plan_code(&f, &m, s), "app_service_not_running") // which app run is not said
	s.app_run_id = "run_a"
	plan, code, _ := app_plan(&f.gate, &m, &s)
	testing.expect(t, code == "" && value(plan.env, "NINJY_SVC_WEB_PORT") == "4001" && value(plan.env, "PORT") == "<unset>" && plan.timeout == 60 && plan.session.script, code)
	app_plan_destroy(&plan)
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_b", "web")), "app_volume_in_use") // two app runs
	// A killed process counts until its exit was seen.
	bridge_shell_session_update_status(&m, "sh_run_awebenv_s", .Killed, -1, false)
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_t", "tidy")), "app_volume_in_use")
	bridge_shell_session_update_status(&m, "sh_run_awebenv_s", .Exited, 0, true)
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_t", "tidy")), "")
	live(&m, "run_t", "tidy", "db\n", script = true)
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_b", "web")), "app_volume_in_use")
	// Two scripts: one at a time on an unshared volume, together on a shared one.
	testing.expect_value(t, plan_code(&f, &m, start(&f, "run_u", "tidy", "sh_u")), "app_volume_in_use")
	live(&m, "run_c", "web", "log\n", env = "env_s")
	live(&m, "run_v", "report", "log\n", script = true)
	second := start(&f, "run_w", "report", "sh_w")
	second.app_run_id = "run_c"
	testing.expect_value(t, plan_code(&f, &m, second), "")
}

@(test)
test_app_run_inputs :: proc(t: ^testing.T) {
	f := setup(t, "inputs", `"web":{"run":"./run","role":"web"}`)
	defer vcs_test_rm(f.dir)
	publish_manifest(t, &f, SCRIPTS)
	prepare(t, &f)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	defer app_secrets_forget("run_i")
	key: [32]byte
	for &b, i in key do b = byte(i)
	kr, kr_ok := vault.keyring_from_single_key("usr_s", vault.Vault_Id{0 = 9}, 1, key[:])
	testing.expect(t, kr_ok)
	boot, now := "00112233445566778899aabbccddeeff", i64(1_900_000_000_000)
	Part :: struct {
		bridge_id, session_id, kind, boot_id, nonce, app_id, env_id, input, name, data: string,
		timestamp, offset: i64,
	}
	part := Part{"brg_a", "run_i", APP_RUN_SECRET, boot, "", "app_s", "env_s", "token", "", "hunter2", now, 0}
	send :: proc(t: ^testing.T, f: ^Fixture, kr: ^vault.Vault_Keyring, part: Part, want: string, nonce := "", run := "run_i", loc := #caller_location) {
		@(static) count: int
		count += 1
		p := part
		p.nonce = nonce if nonce != "" else fmt.tprintf("app-run-input-nonce-%d-%d", os.get_pid(), count)
		bytes, _ := json.marshal(p, allocator = context.temp_allocator)
		token, sealed := vault.seal_command(bytes, kr, context.temp_allocator)
		testing.expect(t, sealed)
		code := app_run_input(&f.gate, f.target, run, token, kr, "00112233445566778899aabbccddeeff", 1_900_000_000_000)
		testing.expect_value(t, code, want, loc)
	}

	s := start(&f, "run_i", "load")
	s.inputs = `{"title":"it's $(x)","dry":true,"tags":["a"],"photos":[{"name":"a.png","size":6}],"token":{"secret":true}}`
	testing.expect_value(t, plan_code(&f, &m, s), "inputs_missing")
	// Bound to bridge, run, kind, boot, environment; once only; under a grant.
	for field in 0 ..< 5 {
		bad := part
		switch field {
		case 0: bad.bridge_id = "brg_b"
		case 1: bad.session_id = "run_other"
		case 2: bad.boot_id = "x"
		case 3: bad.env_id = "env_other"
		case 4: bad.input = "../x"
		}
		send(t, &f, &kr, bad, "grant_wrong_target")
	}
	bad := part
	bad.kind = "app_grant"
	send(t, &f, &kr, bad, "invalid_payload")
	bad = part
	bad.timestamp -= 61_000
	send(t, &f, &kr, bad, "grant_expired")
	revoke(&f)
	send(t, &f, &kr, part, "grant_missing")
	grant(t, &f)
	nonce := fmt.tprintf("app-run-input-once-%d", os.get_pid())
	send(t, &f, &kr, part, "", nonce)
	send(t, &f, &kr, part, "grant_expired", nonce)
	testing.expect_value(t, plan_code(&f, &m, s), "inputs_missing") // the file is still missing

	file := part
	file.kind, file.input, file.name, file.data = APP_RUN_FILE, "photos", "a.png", "YWJj" // abc
	send(t, &f, &kr, file, "")
	testing.expect_value(t, plan_code(&f, &m, s), "inputs_missing") // not complete
	file.offset, file.data = 9, "ZGVm"
	send(t, &f, &kr, file, "invalid_payload") // a gap
	file.offset = 3
	send(t, &f, &kr, file, "")
	send(t, &f, &kr, file, "") // the same part again
	file.name = "../a.png"
	send(t, &f, &kr, file, "invalid_payload")

	plan, code, _ := app_plan(&f.gate, &m, &s)
	testing.expect_value(t, code, "")
	run_dir := bridge_app_join(f.data, "/apps/app_s/env_s/runs/run_i")
	testing.expect(t, value(plan.env, "INPUT_TITLE") == "it's $(x)" && value(plan.env, "INPUT_DRY") == "true" && value(plan.env, "INPUT_TAGS") == `["a"]`)
	testing.expect(t, value(plan.env, "INPUT_TOKEN") == "hunter2" && value(plan.env, "INPUT_PHOTOS") == bridge_app_join(run_dir, "/files/photos"))
	testing.expect(t, value(plan.env, "NINJY_RUN_DIR") == run_dir && value(plan.env, "NINJY_INPUTS") == bridge_app_join(run_dir, "/inputs.json"))
	testing.expect_value(t, plan.command, "./load") // inputs never reach the command
	raw, _ := os.read_entire_file(bridge_app_join(run_dir, "/inputs.json"), context.temp_allocator)
	testing.expect(t, strings.contains(string(raw), "a.png") && strings.contains(string(raw), `"dry":true`) && !strings.contains(string(raw), "hunter2") && !strings.contains(string(raw), "token"), string(raw))
	testing.expect(t, !strings.contains(fmt.tprint(plan.session), "hunter2")) // what the spec keeps
	app_plan_destroy(&plan)

	s.inputs = `{"title":"","token":{"secret":true}}`
	testing.expect_value(t, plan_code(&f, &m, s), "inputs_invalid")
	s.inputs = `{"title":"x","token":"hunter2"}`
	testing.expect_value(t, plan_code(&f, &m, s), "inputs_invalid")

	// At most once, and inputs end with the start.
	testing.expect(t, app_script_claim(f.data, &s) && !app_script_claim(f.data, &s))
	send(t, &f, &kr, part, "app_run_ended")
	s.inputs = `{"title":"x","token":{"secret":true}}`
	app_secrets_forget("run_i")
	testing.expect_value(t, plan_code(&f, &m, s), "inputs_missing")
}

@(private = "file")
Health_Server :: struct {
	listener: net.TCP_Socket,
	answer:   string,
	request:  [1024]byte,
	size:     int,
}

@(private = "file")
health_serve :: proc(data: rawptr) {
	s := (^Health_Server)(data)
	client, _, err := net.accept_tcp(s.listener)
	if err != nil do return
	defer net.close(client)
	s.size, _ = net.recv_tcp(client, s.request[:])
	_, _ = net.send_tcp(client, transmute([]byte)fmt.tprintf("HTTP/1.1 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", s.answer))
	free_all(context.temp_allocator)
}

@(test)
test_app_run_status :: proc(t: ^testing.T) {
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	listener, err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	testing.expect(t, err == nil)
	bound, _ := net.bound_endpoint(listener)
	add_session(&m, {session_id = "sh_tcp", kind = .App, status = .Running, run_seq = 3, server_port = bound.port, app = {run_id = "run_q", process = "api", health = "tcp"}})
	add_session(&m, {session_id = "sh_none", kind = .App, status = .Running, app = {run_id = "run_q", process = "job"}})
	add_session(&m, {session_id = "sh_end", kind = .App, status = .Exited, exit_code = 9, exit_code_set = true, app = {run_id = "run_q", process = "old", health = "tcp"}})
	add_session(&m, {session_id = "sh_kill", kind = .App, status = .Killed, app = {run_id = "run_q", process = "dying"}})
	add_session(&m, {session_id = "sh_else", kind = .App, status = .Running, app = {run_id = "run_z", process = "api"}})
	find :: proc(list: []App_Status_Session, process: string) -> App_Status_Session {
		for entry in list do if entry.process == process do return entry
		return {}
	}
	list := app_run_sessions(&m, "run_q")
	testing.expect_value(t, len(list), 4)
	api, old, dying := find(list, "api"), find(list, "old"), find(list, "dying")
	testing.expect(t, api.live && api.healthy && api.run_seq == 3 && api.port == bound.port)
	testing.expect(t, find(list, "job").healthy)
	testing.expect(t, !old.live && !old.healthy && old.exit_code_set && old.exit_code == 9)
	testing.expect(t, dying.live && dying.killed && !dying.healthy) // until its exit was seen
	net.close(listener)
	// A child another test forked may hold the listener for a moment.
	for _ in 0 ..< 200 {
		if app_port_free(bound.port) do break
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, !find(app_run_sessions(&m, "run_q"), "api").healthy)
	testing.expect(t, !app_health_ok("tcp", 0) && !app_health_ok("http:/x", bound.port))

	// HTTP: the path and query arrive as written, and the status decides.
	for c in ([][3]string{{"/healthz", "GET /healthz HTTP", "204 No Content"}, {"/", "GET / HTTP", "200 OK"}, {"/a/b?x=1&y=z", "GET /a/b?x=1&y=z HTTP", "302 Found"}, {"/slash/", "GET /slash HTTP", "301 Moved"}, {"/down", "GET /down HTTP", "503 Nope"}}) {
		serve: Health_Server
		serve.answer = c[2]
		serve.listener, err = net.listen_tcp({address = net.IP4_Loopback, port = 0})
		testing.expect(t, err == nil)
		bound, _ = net.bound_endpoint(serve.listener)
		worker := thread.create_and_start_with_data(&serve, health_serve)
		healthy := app_health_ok(bridge_app_join("http:", c[0]), bound.port)
		thread.destroy(worker)
		net.close(serve.listener)
		testing.expect(t, healthy == (c[2][0] != '5'), c[0])
		testing.expect(t, strings.has_prefix(string(serve.request[:serve.size]), c[1]), string(serve.request[:serve.size]))
	}
	// The manifest decides the check.
	http, tcp, none := app_manifest.Process{port = .HTTP, health = "/ok?x=1"}, app_manifest.Process{port = .TCP}, app_manifest.Process{}
	testing.expect(t, app_health_text(&http) == "http:/ok?x=1" && app_health_text(&tcp) == "tcp" && app_health_text(&none) == "")
}

// ── Data: secrets and volumes ───────────────────────────────────────────────

@(private = "file")
SECRETS_MANIFEST :: `{"version":1,"name":"Demo",
	"processes":{"web":{"run":"./run","role":"web","secrets":["API_KEY","DB_URL"]}},
	"scripts":{"job":{"run":"./job","role":"web","secrets":["API_KEY"]}}}`

@(private = "file")
test_keyring :: proc(t: ^testing.T, epoch: u32, fill: byte = 1, id: byte = 9) -> vault.Vault_Keyring {
	key: [32]byte
	for &b, i in key do b = byte(i) + fill
	kr, ok := vault.keyring_from_single_key("usr_s", vault.Vault_Id{0 = id}, epoch, key[:])
	testing.expect(t, ok)
	return kr
}

// seal_order seals an order the bridge executes (command label).
@(private = "file")
seal_order :: proc(t: ^testing.T, kr: ^vault.Vault_Keyring, document: $T) -> string {
	bytes, _ := json.marshal(document, allocator = context.temp_allocator)
	token, ok := vault.seal_command(bytes, kr, context.temp_allocator)
	testing.expect(t, ok)
	return token
}

// seal seals a stored app secret or reference, under the command label as the
// user's device and the agent's bridge do (agent_app_seal.odin).
@(private = "file")
seal :: proc(t: ^testing.T, kr: ^vault.Vault_Keyring, document: $T) -> string {
	bytes, _ := json.marshal(document, allocator = context.temp_allocator)
	token, ok := vault.seal_command(bytes, kr, context.temp_allocator)
	testing.expect(t, ok)
	return token
}

@(private = "file")
Secret :: contracts.App_Secret_Document
@(private = "file")
Reference :: contracts.App_Secret_Reference_Document
@(private = "file")
Sent :: contracts.App_Secret_Wire

@(test)
test_app_secrets :: proc(t: ^testing.T) {
	f := setup(t, "secrets", `"web":{"run":"./run","role":"web"}`)
	defer vcs_test_rm(f.dir)
	publish_manifest(t, &f, SECRETS_MANIFEST)
	prepare(t, &f)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	kr := test_keyring(t, 1)
	own := Sent{name = "API_KEY", sealed = seal(t, &kr, Secret{"app_secret", "app_s", "env_s", "API_KEY", "hunter2"})}
	other := Sent{name = "DB_URL", sealed = seal(t, &kr, Secret{"app_secret", "app_s", "env_s", "DB_URL", "db $(touch pwned)\nline"})}
	plan_with :: proc(f: ^Fixture, m: ^Bridge_Shell_Session_Map, kr: ^vault.Vault_Keyring, process: string, secrets: ..Sent) -> (code, about: string) {
		s := start(f, "run_sec", process)
		s.secrets = secrets
		plan: App_Plan
		plan, code, about = app_plan(&f.gate, m, &s, kr)
		app_plan_destroy(&plan)
		return
	}

	// Both reach the environment, and nothing else: not the command, not what the spec keeps.
	s := start(&f, "run_sec")
	s.secrets = {own, other, {name = "LD_PRELOAD", sealed = own.sealed}}
	plan, code, _ := app_plan(&f.gate, &m, &s, &kr)
	testing.expect_value(t, code, "")
	testing.expect(t, value(plan.env, "API_KEY") == "hunter2" && value(plan.env, "DB_URL") == "db $(touch pwned)\nline" && value(plan.env, "LD_PRELOAD") == "<unset>")
	testing.expect(t, plan.command == "./run" && !strings.contains(fmt.tprint(plan.session), "hunter2"))
	app_plan_destroy(&plan)
	script_code, _ := plan_with(&f, &m, &kr, "job", own)
	testing.expect_value(t, script_code, "")

	check :: proc(t: ^testing.T, f: ^Fixture, m: ^Bridge_Shell_Session_Map, kr: ^vault.Vault_Keyring, want: string, secrets: ..Sent) {
		code, about := plan_with(f, m, kr, "web", ..secrets)
		testing.expect_value(t, code, want)
		testing.expect_value(t, about, "API_KEY")
	}
	check(t, &f, &m, &kr, "app_secrets_unavailable", other) // not sent
	check(t, &f, &m, nil, "vault_locked", own, other)
	// Another app, environment or name, another kind of document, plain text, and no environment value.
	for document in ([]Secret{
		{"app_secret", "app_x", "env_s", "API_KEY", "v"}, {"app_secret", "app_s", "env_x", "API_KEY", "v"}, {"app_secret", "app_s", "env_s", "DB_URL", "v"},
		{"app_build_log", "app_s", "env_s", "API_KEY", "v"}, {"app_secret", "app_s", "env_s", "API_KEY", "a\x00b"},
		{"app_secret", "app_s", "env_s", "API_KEY", strings.repeat("x", app_manifest.VALUE_MAX_BYTES + 1, context.temp_allocator)},
	}) {
		check(t, &f, &m, &kr, "secret_unreadable", {name = "API_KEY", sealed = seal(t, &kr, document)}, other)
	}
	check(t, &f, &m, &kr, "secret_unreadable", {name = "API_KEY", sealed = "hunter2"}, other)
	check(t, &f, &m, &kr, "secret_unreadable", {name = "API_KEY", sealed = other.sealed}, other) // the Hub swapped them

	// A rotated vault still opens what was sealed before; a key it does not hold is locked; another vault's is not ours.
	newer := test_keyring(t, 2, 40)
	rotated := kr
	rotated.entries[1], rotated.count, rotated.current_epoch = newer.entries[0], 2, 2
	code, _ = plan_with(&f, &m, &rotated, "web", own, other)
	testing.expect_value(t, code, "")
	check(t, &f, &m, &newer, "secret_locked", own, other)
	stranger := test_keyring(t, 1, id = 8)
	check(t, &f, &m, &stranger, "secret_unreadable", own, other)

	// Reuse: the owner's sealed reference decides, and the value must be what it names.
	theirs := seal(t, &kr, Secret{"app_secret", "app_b", "env_b", "TOKEN", "shared"})
	allow := seal(t, &kr, Reference{"app_secret_reference", "app_s", "env_s", "API_KEY", "app_b", "env_b", "TOKEN"})
	s.secrets = {{"API_KEY", theirs, allow}, other}
	plan, code, _ = app_plan(&f.gate, &m, &s, &kr)
	testing.expect(t, code == "" && value(plan.env, "API_KEY") == "shared", code)
	app_plan_destroy(&plan)
	check(t, &f, &m, &kr, "secret_unreadable", {name = "API_KEY", sealed = theirs}, other) // no reference
	check(t, &f, &m, &kr, "secret_unreadable", {"API_KEY", own.sealed, allow}, other) // not the source it names
	for bad in ([]Reference{
		{"app_secret_reference", "app_x", "env_s", "API_KEY", "app_b", "env_b", "TOKEN"}, {"app_secret_reference", "app_s", "env_x", "API_KEY", "app_b", "env_b", "TOKEN"},
		{"app_secret_reference", "app_s", "env_s", "DB_URL", "app_b", "env_b", "TOKEN"}, {"app_secret", "app_s", "env_s", "API_KEY", "app_b", "env_b", "TOKEN"},
	}) {
		check(t, &f, &m, &kr, "secret_unreadable", {"API_KEY", theirs, seal(t, &kr, bad)}, other)
	}
	// The Hub is told which, and nothing more.
	message := app_error("secret_locked", "API_KEY").message
	testing.expect(t, strings.has_prefix(message, "API_KEY: "), message)
}

@(private = "file")
volume_manifest :: proc(command: string) -> string {
	return bridge_app_join(`{"version":1,"name":"Demo","volumes":{"db":{}},"processes":{"web":{"run":"`, command, `","role":"web","volumes":{"db":"DB_DIR"}}}}`)
}

// The directory is the same over versions, restarts, rollback, pruning and a removed grant.
@(test)
test_app_volume_survives :: proc(t: ^testing.T) {
	f := setup(t, "volume-keep", `"web":{"run":"./run","role":"web"}`)
	defer vcs_test_rm(f.dir)
	publish_manifest(t, &f, volume_manifest("./v1"))
	prepare(t, &f)
	first := f.head
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	open :: proc(f: ^Fixture, create: bool, run := "run_v") -> (path, code: string) {
		m: Bridge_Shell_Session_Map
		defer map_destroy(&m)
		s := start(f, run)
		s.volumes = {{"db", create}}
		plan: App_Plan
		plan, code, _ = app_plan(&f.gate, &m, &s)
		path = strings.clone(value(plan.env, "DB_DIR"), context.temp_allocator)
		app_plan_destroy(&plan)
		return
	}
	// Used before, but not here: never an empty one, whatever the Hub leaves out.
	_, code := open(&f, false)
	testing.expect_value(t, code, "app_volume_missing")
	path: string
	path, code = open(&f, true)
	if !testing.expect_value(t, code, "") do return
	testing.expect_value(t, path, bridge_app_join(f.data, "/apps/app_s/env_s/volumes/db"))
	for at := path; strings.has_suffix(at, "/apps") == false; at = at[:strings.last_index_byte(at, '/')] {
		info, err := os.lstat(at, context.temp_allocator)
		testing.expect(t, err == nil && info.mode & {.Read_Group, .Write_Group, .Execute_Group, .Read_Other, .Write_Other, .Execute_Other} == {}, at)
	}
	kept := bridge_app_join(path, "/kept")
	_ = os.write_entire_file(kept, "data")
	same :: proc(t: ^testing.T, f: ^Fixture, run: string, loc := #caller_location) {
		path, code := open(f, false, run)
		testing.expect_value(t, code, "", loc)
		bytes, _ := os.read_entire_file(bridge_app_join(path, "/kept"), context.temp_allocator)
		testing.expect_value(t, string(bytes), "data", loc)
	}
	same(t, &f, "run_v") // restart, or another process of this bridge after a restart
	same(t, &f, "run_w") // a later run
	publish_manifest(t, &f, volume_manifest("./v2")) // a new version
	prepare(t, &f)
	same(t, &f, "run_x")
	f.head = first // rollback
	same(t, &f, "run_y")
	_, prune_err := bridge_app_prune(f.data, "app_s", {})
	testing.expect_value(t, prune_err.code, "")
	revoke(&f)
	testing.expect(t, os.exists(kept))

	// Environments are separate, and another machine has none.
	dev, dev_code := app_volume_directory(f.data, "app_s", "env_dev", "db", true)
	testing.expect(t, dev_code == "" && dev != path && !os.exists(bridge_app_join(dev, "/kept")))
	_, other_code := app_volume_directory(bridge_app_join(f.dir, "/machine-b"), "app_s", "env_s", "db", false)
	testing.expect_value(t, other_code, "app_volume_missing")
	// A link in its place is refused.
	link := bridge_app_join(f.data, "/apps/app_s/env_dev/volumes/link")
	testing.expect(t, os.symlink(path, link) == nil)
	_, link_code := app_volume_directory(f.data, "app_s", "env_dev", "link", true)
	testing.expect_value(t, link_code, "app_volume_failed")
}

@(test)
test_app_volume_delete :: proc(t: ^testing.T) {
	f := setup(t, "volume-delete", `"web":{"run":"./run","role":"web"}`)
	defer vcs_test_rm(f.dir)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	kr := test_keyring(t, 1)
	path, _ := app_volume_directory(f.data, "app_s", "env_s", "db", true)
	keep, _ := app_volume_directory(f.data, "app_s", "env_s", "keep", true)
	outside := bridge_app_join(f.dir, "/outside")
	_ = os.make_directory_all(bridge_app_join(path, "/deep/er"))
	_ = os.make_directory_all(outside)
	for file in ([]string{bridge_app_join(path, "/deep/er/row"), bridge_app_join(keep, "/row"), bridge_app_join(outside, "/row")}) do _ = os.write_entire_file(file, "x")
	_ = os.symlink(outside, bridge_app_join(path, "/link"))

	boot, now := "00112233445566778899aabbccddeeff", i64(1_900_000_000_000)
	Order :: contracts.App_Volume_Delete_Document
	order := Order{"brg_a", "env_s", contracts.APP_VOLUME_DELETE_COMMAND, boot, "", "app_s", "db", now}
	send :: proc(t: ^testing.T, f: ^Fixture, m: ^Bridge_Shell_Session_Map, kr: ^vault.Vault_Keyring, order: Order, want: string, loc := #caller_location) -> string {
		@(static) count: int
		count += 1
		o := order
		o.nonce = fmt.tprintf("app-volume-delete-nonce-%d-%d", os.get_pid(), count)
		token := seal_order(t, kr, o)
		code := app_volume_delete(&f.gate, m, "env_s", token, kr, "00112233445566778899aabbccddeeff", 1_900_000_000_000)
		testing.expect_value(t, code, want, loc)
		return token
	}
	for field in 0 ..< 4 {
		bad := order
		want := "grant_wrong_target"
		switch field {
		case 0: bad.bridge_id = "brg_b"
		case 1: bad.session_id = "env_dev"
		case 2: bad.boot_id = "x"
		case 3: bad.kind, want = APP_GRANT_OP_REMOVE, "invalid_payload"
		}
		send(t, &f, &m, &kr, bad, want)
	}
	bad := order
	bad.timestamp -= 61_000
	send(t, &f, &m, &kr, bad, "grant_expired")
	bad = order
	bad.name = "../keep"
	send(t, &f, &m, &kr, bad, "invalid_payload")
	testing.expect_value(t, app_volume_delete(&f.gate, &m, "env_s", "db", &kr, boot, now), "grant_bad_seal") // not sealed by a vault device
	testing.expect_value(t, app_volume_delete(&f.gate, &m, "env_s", "db", nil, boot, now), "vault_locked")

	// An app deletion order for db must not authorize marking a different volume deleted.
	mismatched := order
	mismatched.nonce = "app-delete-mismatched-volume"
	testing.expect_value(t, app_volume_delete(&f.gate, &m, "env_s", seal_order(t, &kr, mismatched), &kr, boot, now, "app_s", "keep"), "grant_wrong_target")
	testing.expect(t, os.exists(path) && os.exists(keep))

	// Not while a process uses it, or a start of the environment is under way.
	add_session(&m, {session_id = "sh_w", kind = .App, status = .Running, app = {app_id = "app_s", env_id = "env_s", run_id = "run_d", process = "web", volumes = "log\ndb\n"}})
	send(t, &f, &m, &kr, order, "app_volume_in_use")
	bridge_shell_session_update_status(&m, "sh_w", .Exited, 0, true)
	key := app_env_claim_key("env_s")
	testing.expect(t, app_start_claim(key))
	send(t, &f, &m, &kr, order, "busy")
	app_start_release(key)
	testing.expect(t, os.exists(bridge_app_join(path, "/deep/er/row")))

	token := send(t, &f, &m, &kr, order, "")
	testing.expect(t, !os.exists(path) && !os.exists(bridge_app_join(f.data, "/apps/app_s/env_s/deleted")))
	testing.expect(t, os.exists(bridge_app_join(keep, "/row")) && os.exists(bridge_app_join(outside, "/row")))
	testing.expect_value(t, app_volume_delete(&f.gate, &m, "env_s", token, &kr, boot, now), "grant_expired") // once
	send(t, &f, &m, &kr, order, "") // what is gone is deleted
}

// Two starts of one environment never overlap, so they cannot both find a volume free.
@(test)
test_app_start_claims_the_environment :: proc(t: ^testing.T) {
	gate := App_Gate{"/nowhere", "brg_a", unlocked}
	s := App_Start{app_id = "app_s", env_id = "env_claim", project_id = "prj_s", session_id = "sh_claim", run_id = "run_claim", process = "web"}
	key := app_env_claim_key("env_claim")
	testing.expect(t, app_start_claim(key))
	_, _, code, _ := app_start_run(&gate, &s)
	testing.expect_value(t, code, "busy")
	app_start_release(key)
	_, _, code, _ = app_start_run(&gate, &s)
	testing.expect_value(t, code, "grant_missing")
	testing.expect(t, app_start_claim(key)) // a refusal lets go of it
	app_start_release(key)
}

// REQ-VOICE-1: a pty-host that survived a bridge restart may still hold an entry under a session id
// this bridge no longer knows. A daemon without REQ-VOICE-2 refuses to spawn over it ("instance
// ... already exists"), so the bridge closes it first. The fake answers like such a daemon.
@(private = "file")
Old_Pty_Host :: struct {
	mu:                      sync.Mutex,
	listener:                posix.FD,
	id:                      string, // the one id it can hold
	holds:                   bool,
	closes, spawns, refused: int,
	stop:                    bool,
}

@(private = "file")
old_pty_host_answer :: proc(d: ^Old_Pty_Host, conn: posix.FD) {
	req, ok := pty_host_read_frame(conn)
	defer delete(req)
	if !ok || len(req) == 0 do return
	out := make([dynamic]byte)
	defer delete(out)
	off := 0
	sync.mutex_guard(&d.mu)
	switch req[0] {
	case PTY_HOST_T_PING:
		append(&out, PTY_HOST_T_PONG)
	case PTY_HOST_T_CLOSE:
		id, _ := pty_host_get_str(req[1:], &off)
		defer delete(id)
		d.closes += 1
		if id == d.id && d.holds {
			d.holds = false
			append(&out, PTY_HOST_T_CLOSED)
			pty_host_put_str(&out, id)
		} else {
			append(&out, PTY_HOST_T_ERROR)
			pty_host_put_str(&out, id)
			pty_host_put_str(&out, fmt.tprintf("close: no such instance %s", id))
		}
	case PTY_HOST_T_SPAWN:
		id, _ := pty_host_get_str(req[1:], &off)
		defer delete(id)
		d.spawns += 1
		if id == d.id && d.holds {
			d.refused += 1
			append(&out, PTY_HOST_T_ERROR)
			pty_host_put_str(&out, id)
			pty_host_put_str(&out, fmt.tprintf("spawn: instance %s already exists", id))
		} else {
			if id == d.id do d.holds = true
			append(&out, PTY_HOST_T_SPAWNED)
			pty_host_put_str(&out, id)
			pty_host_put_i32(&out, 4_200_777) // not a real process; nothing here signals it
		}
	case:
		append(&out, PTY_HOST_T_ERROR)
		pty_host_put_str(&out, "")
		pty_host_put_str(&out, "unsupported by this fake")
	}
	frame := pty_host_frame(out[:])
	defer delete(frame)
	_ = pty_host_send_all(conn, frame)
}

@(private = "file")
old_pty_host_serve :: proc(th: ^thread.Thread) {
	d := (^Old_Pty_Host)(th.data)
	for {
		conn := posix.accept(d.listener, nil, nil)
		if conn < 0 do return
		sync.mutex_lock(&d.mu)
		stop := d.stop
		sync.mutex_unlock(&d.mu)
		if !stop do old_pty_host_answer(d, conn)
		posix.close(conn)
		if stop do return
	}
}

@(test)
test_app_start_closes_a_stale_pty_host_entry :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	bridge_shell_test_reset()
	defer bridge_shell_test_reset()
	f := setup(t, "stale", `"web":{"run":"exec sleep 300","role":"web"}`)
	defer vcs_test_rm(f.dir)
	// Its own environment: a start claims "volumes of <env>" process-wide, and other tests here
	// expect to claim env_s themselves.
	f.target.env_id = "env_stale"
	op := App_Grant_Op{grant = {1, "brg_a", "app_s", "env_stale", "prj_s", f.project, ".ninjy/apps/demo.json", "branch", "main"}}
	testing.expect_value(t, app_grant_apply(f.data, &op), App_Grant_Error.None)
	prepare(t, &f)
	prev := bridge_config
	bridge_config.daemon_id, bridge_config.data_dir = "brg_a", f.data
	defer bridge_config = prev
	// No event worker: it would keep dialling the fake after the test.
	saved_events := pty_host_events_started
	pty_host_events_started = true
	defer pty_host_events_started = saved_events

	path := fmt.tprintf("/tmp/ham-voice1-%d.sock", os.get_pid())
	listener, listening := local_socket.listen(path)
	if !testing.expect(t, listening, "fake pty-host listening") do return
	defer local_socket.remove_path(path)
	d := Old_Pty_Host{listener = listener, id = "sh_stale", holds = true} // the exited entry it kept
	th := thread.create(old_pty_host_serve)
	th.data = &d
	thread.start(th)
	defer {
		sync.mutex_lock(&d.mu)
		d.stop = true
		sync.mutex_unlock(&d.mu)
		if wake, ok := local_socket.dial(path); ok do local_socket.close(wake)
		thread.join(th)
		thread.destroy(th)
		local_socket.close(listener)
	}
	swap := pty_host_test_install_socket(path)
	defer pty_host_test_restore_socket(swap)

	// This bridge has no session for the id (the sweep finalized it before the restart).
	s := start(&f, "run_stale", session = "sh_stale")
	pid, _, code, _ := app_start_run(&f.gate, &s)
	testing.expect_value(t, code, "")
	testing.expect_value(t, pid, 4_200_777)
	sync.mutex_lock(&d.mu)
	testing.expect_value(t, d.closes, 1)
	testing.expect_value(t, d.spawns, 1)
	testing.expect_value(t, d.refused, 0)
	testing.expect(t, d.holds, "the new process is held")
	sync.mutex_unlock(&d.mu)
	live, found := bridge_shell_session_snapshot(&bridge_shell_session_map, "sh_stale")
	testing.expect(t, found && live.pid == 4_200_777 && live.status == .Running && live.kind == .App)
	if found do bridge_shell_session_snapshot_destroy(&bridge_shell_session_map, live)

	// Nothing held under the id: the refused close changes nothing and the start goes ahead.
	bridge_shell_test_reset()
	fresh := start(&f, "run_fresh", session = "sh_fresh")
	pid, _, code, _ = app_start_run(&f.gate, &fresh)
	testing.expect_value(t, code, "")
	testing.expect_value(t, pid, 4_200_777)
	sync.mutex_lock(&d.mu)
	testing.expect_value(t, d.closes, 2)
	testing.expect_value(t, d.spawns, 2)
	testing.expect_value(t, d.refused, 0)
	sync.mutex_unlock(&d.mu)
}

// ── Apps on the hosted-process core: the conformance kit ────────────────────

// The app adapter's harness (hosted_process_conformance_test.odin). Every step is the production path:
// a start is the gate plus app_start_run, a reconcile is bridge_hosted_reconcile_apps, and a bridge
// restart forgets the session map and closes the gate while the data directory and the daemon stay.
@(private = "file")
App_Conformance :: struct {
	f:      ^Fixture,
	fake:   ^Hosted_Fake_Daemon, // nil: a real ham-pty-host
	socket: string,
	bin:    string,
	home:   string,
	daemon: os.Process,
	pids:   [dynamic]int,
}

@(private = "file")
app_conformance_harness :: proc(c: ^App_Conformance) -> Hosted_Conformance {
	return {
		data = c,
		start = proc(h: ^Hosted_Conformance, key: string, generation: int) -> (i32, string) {
			c := (^App_Conformance)(h.data)
			if code := hosted_gate(kick = nil); code != "" do return 0, code // as bridge_hub_handle_app_start
			s := start(c.f, fmt.tprintf("run_%s", key), session = key, seq = generation)
			pid, _, code, _ := app_start_run(&c.f.gate, &s)
			if pid > 0 do append(&c.pids, pid)
			return i32(pid), code
		},
		restart_bridge = proc(h: ^Hosted_Conformance) {
			bridge_shell_test_reset()
			hosted_gate_reset()
		},
		reconcile = proc(h: ^Hosted_Conformance) -> bool {
			return bridge_hosted_reconcile_apps(&bridge_shell_session_map, (^App_Conformance)(h.data).f.data)
		},
		kill = proc(h: ^Hosted_Conformance, key: string) {
			c := (^App_Conformance)(h.data)
			if c.fake != nil {
				_ = hosted_fake_daemon_kill(c.fake, key)
				return
			}
			for _ in 0 ..< 500 { // SIGKILL, then wait until the daemon reaped it
				reply, ok := bridge_pty_host_list(c.socket)
				if !ok do return
				alive := false
				for a in reply.agents {
					if a.instance_id != key || !a.alive do continue
					alive = true
					_ = bridge_os_kill(int(a.pid))
				}
				pty_host_reply_delete(reply)
				if !alive do return
				time.sleep(10 * time.Millisecond)
			}
		},
		restart_daemon = proc(h: ^Hosted_Conformance) {
			c := (^App_Conformance)(h.data)
			if c.fake != nil {
				hosted_fake_daemon_replace(c.fake)
				return
			}
			_ = os.process_kill(c.daemon)
			_, _ = os.process_wait(c.daemon)
			app_conformance_daemon_start(c)
		},
		live_pid = proc(h: ^Hosted_Conformance, key: string) -> (i32, bool) {
			sc, known := bridge_shell_session_scalars(&bridge_shell_session_map, key)
			if !known || bridge_shell_session_status_is_terminal(sc.status) do return 0, false
			return i32(sc.pid), true
		},
		exits = proc(h: ^Hosted_Conformance, key: string) -> int { return hosted_test_exits(key) },
		keys = {"sh_hc1", "sh_hc3", "sh_hc4", "sh_hc5", "sh_hc6", "sh_hc7"},
	}
}

@(private = "file")
app_conformance_daemon_start :: proc(c: ^App_Conformance) {
	started, err := os.process_start({command = {c.bin, "daemon", "--socket", c.socket}, env = {fmt.tprintf("HOME=%s", c.home), "PATH=/usr/bin:/bin"}})
	if err != nil do return
	c.daemon = started
	for _ in 0 ..< 500 {
		if bridge_pty_host_ping(c.socket) do return
		time.sleep(10 * time.Millisecond)
	}
}

// Its own environment: a start claims "volumes of <env>" process-wide, and other tests claim env_s.
@(private = "file")
app_conformance_setup :: proc(t: ^testing.T, name: string) -> (f: Fixture) {
	exit_sweep_queue_init() // the exits the kit counts go to a heap-backed queue
	f = setup(t, name, `"web":{"run":"exec sleep 300","role":"web"}`)
	f.target.env_id = "env_hosted"
	op := App_Grant_Op{grant = {1, "brg_a", "app_s", "env_hosted", "prj_s", f.project, ".ninjy/apps/demo.json", "branch", "main"}}
	testing.expect_value(t, app_grant_apply(f.data, &op), App_Grant_Error.None)
	prepare(t, &f)
	return
}

@(private = "file")
app_conformance_cleanup :: proc(h: ^Hosted_Conformance, c: ^App_Conformance) {
	for key in h.keys do hosted_test_exits_drop(key)
	for pid in c.pids do bridge_shell_test_kill_pid(pid)
	delete(c.pids)
	bridge_shell_test_reset()
	hosted_gate_reset()
}

@(test)
test_app_hosted_conformance :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	bridge_shell_test_reset()
	hosted_gate_reset()
	f := app_conformance_setup(t, "hosted")
	defer vcs_test_rm(f.dir)
	prev := bridge_config
	bridge_config.daemon_id, bridge_config.data_dir = "brg_a", f.data
	defer bridge_config = prev
	saved_events := pty_host_events_started
	pty_host_events_started = true // no event worker: exits are the core's to find
	defer pty_host_events_started = saved_events
	fake: Hosted_Fake_Daemon
	hosted_fake_daemon_init(&fake)
	defer hosted_fake_daemon_destroy(&fake)
	previous := hosted_fake_install(&fake)
	defer hosted_fake_restore(previous)

	c := App_Conformance{f = &f, fake = &fake}
	h := app_conformance_harness(&c)
	defer app_conformance_cleanup(&h, &c)
	hosted_conformance_run(t, &h)

	// What the app adds to the kit: the Hub hears each run's exit under that run's number, an adopted
	// session keeps everything its spec held, and the ledger follows the processes.
	frame, found := hosted_test_exit_frame("sh_hc3")
	testing.expect(t, found && strings.contains(frame, `"run_seq":0`) && strings.contains(frame, `"exit_code":137`), frame)
	frame, found = hosted_test_exit_frame("sh_hc5")
	testing.expect(t, found && !strings.contains(frame, `"exit_code"`), frame) // lost with the old daemon: no code invented
	records := hosted_ledger_load(f.data, APP_HOSTED_KIND)
	testing.expectf(t, len(records) == 1 && records[0].key == "sh_hc6", "only the live run has a record: %v", records)
	if len(records) == 1 {
		testing.expect(t, records[0].daemon_id == fake.id && records[0].state == .Running, fmt.tprint(records[0]))
	}
	// After a restart the adopted session is the one the Hub started.
	bridge_shell_test_reset()
	testing.expect(t, bridge_hosted_reconcile_apps(&bridge_shell_session_map, f.data))
	live, ok := bridge_shell_session_snapshot(&bridge_shell_session_map, "sh_hc6")
	testing.expect(t, ok && live.kind == .App && live.app.run_id == "run_sh_hc6" && live.app.process == "web" && live.app.commit == f.head && live.owner_user_id == "usr_s" && live.status == .Running, fmt.tprint(live))
	if ok do bridge_shell_session_snapshot_destroy(&bridge_shell_session_map, live)
	// A start the core refused leaves no record and runs nothing.
	sync.mutex_lock(&fake.mu)
	fake.reachable = false
	sync.mutex_unlock(&fake.mu)
	s := start(&f, "run_sh_hc8", session = "sh_hc8")
	_, _, code, _ := app_start_run(&f.gate, &s)
	testing.expect_value(t, code, "pty_host_unreachable")
	_, recorded := hosted_ledger_get(f.data, APP_HOSTED_KIND, "sh_hc8")
	testing.expect(t, !recorded)

	// REQ-HP-7: a live entry holding the key (a duplicate start that landed first) reaches the Hub as
	// spawn_collision, which it waits out without spending a restart; a genuine spawn failure is still
	// app_start_failed, an attempt.
	sync.mutex_lock(&fake.mu)
	fake.reachable, fake.refuse_next = true, .Collide
	sync.mutex_unlock(&fake.mu)
	s = start(&f, "run_sh_hc9", session = "sh_hc9")
	_, _, code, _ = app_start_run(&f.gate, &s)
	testing.expect_value(t, code, "spawn_collision")
	testing.expect(t, !bridge_shell_session_exists(&bridge_shell_session_map, "sh_hc9"), "no session for a start that ran nothing")
	sync.mutex_lock(&fake.mu)
	fake.refuse_next = .Fail
	sync.mutex_unlock(&fake.mu)
	s = start(&f, "run_sh_hc10", session = "sh_hc10")
	_, _, code, _ = app_start_run(&f.gate, &s)
	testing.expect_value(t, code, "app_start_failed")
	_, recorded = hosted_ledger_get(f.data, APP_HOSTED_KIND, "sh_hc10")
	testing.expect(t, !recorded)
}

// A real ham-pty-host. Opt in with -define and a daemon binary in HEIMDALL_HAM_PTY_HOST_BIN.
when #config(HEIMDALL_PTY_LIVENESS_LIVE_TEST, false) {
	@(test)
	test_app_hosted_conformance_live :: proc(t: ^testing.T) {
		sync.mutex_lock(&bridge_test_config_mutex)
		defer sync.mutex_unlock(&bridge_test_config_mutex)
		bin := os.get_env("HEIMDALL_HAM_PTY_HOST_BIN", context.temp_allocator)
		if !testing.expect(t, os.exists(bin), "set HEIMDALL_HAM_PTY_HOST_BIN") do return
		bridge_shell_test_reset()
		hosted_gate_reset()
		f := app_conformance_setup(t, "hosted-live")
		defer vcs_test_rm(f.dir)
		run_dir := fmt.tprintf("/tmp/ham-hosted-live-%d", os.get_pid())
		_ = os.make_directory(run_dir, {.Read_User, .Write_User, .Execute_User})
		defer _ = os.remove_all(run_dir)
		prev := bridge_config
		bridge_config.local_endpoint_run_dir, bridge_config.daemon_id, bridge_config.data_dir = run_dir, "brg_a", f.data
		defer bridge_config = prev
		saved_events := pty_host_events_started
		pty_host_events_started = true
		defer pty_host_events_started = saved_events
		socket := pty_host_socket_path()
		defer delete(socket)
		swap := pty_host_test_install_socket(socket)
		defer pty_host_test_restore_socket(swap)
		c := App_Conformance{f = &f, socket = socket, bin = bin, home = run_dir}
		app_conformance_daemon_start(&c)
		defer { _ = os.process_kill(c.daemon); _, _ = os.process_wait(c.daemon) }
		identity, known := pty_host_query_identity(socket)
		if !testing.expect(t, known && identity.daemon_id != "", "the daemon must report its identity (REQ-HP-6)") do return
		pty_host_identity_delete(identity)
		h := app_conformance_harness(&c)
		defer app_conformance_cleanup(&h, &c)
		hosted_conformance_run(t, &h)
		for key in h.keys do _ = bridge_pty_host_close(socket, key)
	}

	// A real ham-pty-host. Opt in with -define and a daemon binary in HEIMDALL_HAM_PTY_HOST_BIN.
	@(test)
	test_app_session_live :: proc(t: ^testing.T) {
		sync.mutex_lock(&bridge_test_config_mutex)
		defer sync.mutex_unlock(&bridge_test_config_mutex)
		bin := os.get_env("HEIMDALL_HAM_PTY_HOST_BIN", context.temp_allocator)
		if !testing.expect(t, os.exists(bin), "set HEIMDALL_HAM_PTY_HOST_BIN") do return
		f := setup(t, "live", `"web":{"run":"echo \"$PORT $DB_DIR\" >> \"$DB_DIR/runs\"; exec sleep 300","role":"web","port":"http","volumes":{"db":"DB_DIR"}}`)
		defer vcs_test_rm(f.dir)
		publish_manifest(t, &f, `{"version":1,"name":"Demo","volumes":{"db":{}},
			"processes":{"web":{"run":"echo \"$PORT $DB_DIR\" >> \"$DB_DIR/runs\"; exec sleep 300","role":"web","port":"http","volumes":{"db":"DB_DIR"}},
				"once":{"run":"exit 0","role":"web"}},
			"scripts":{"job":{"run":"echo \"$INPUT_TITLE\" >> \"$NINJY_RUN_DIR/out\"; exit 3","role":"web","inputs":[{"name":"title","type":"text","label":"T"}]},
				"slow":{"run":"sleep 300","role":"web","timeout":1}}}`)
		prepare(t, &f)
		run_dir := fmt.tprintf("/tmp/ham-app-live-%d", os.get_pid())
		_ = os.make_directory(run_dir, {.Read_User, .Write_User, .Execute_User})
		defer _ = os.remove_all(run_dir)
		prev := bridge_config
		bridge_config.local_endpoint_run_dir, bridge_config.daemon_id, bridge_config.data_dir = run_dir, "brg_a", f.data
		defer bridge_config = prev
		socket := pty_host_socket_path()
		defer delete(socket)
		swap := pty_host_test_install_socket(socket)
		defer pty_host_test_restore_socket(swap)
		daemon, daemon_err := os.process_start({command = {bin, "daemon", "--socket", socket}, env = {fmt.tprintf("HOME=%s", run_dir), "PATH=/usr/bin:/bin"}})
		if !testing.expect(t, daemon_err == nil) do return
		defer { _ = os.process_kill(daemon); _, _ = os.process_wait(daemon) }
		for _ in 0 ..< 500 {
			if bridge_pty_host_ping(socket) do break
			time.sleep(10 * time.Millisecond)
		}
		runs :: proc(f: ^Fixture, want: int) -> string {
			path := bridge_app_join(f.data, "/apps/app_s/env_s/volumes/db/runs")
			for _ in 0 ..< 300 {
				text, err := os.read_entire_file(path, context.temp_allocator)
				if err == nil && strings.count(string(text), "\n") >= want do return string(text)
				time.sleep(10 * time.Millisecond)
			}
			return ""
		}
		s := start(&f, "run_live", session = "sh_live")
		pid, port, code, _ := app_start_run(&f.gate, &s)
		testing.expect(t, code == "" && pid > 0 && port > 0, code)
		testing.expect_value(t, runs(&f, 1), fmt.tprintf("%d %s/apps/app_s/env_s/volumes/db\n", port, f.data))
		again: int
		again, _, code, _ = app_start_run(&f.gate, &s)
		testing.expect(t, code == "" && again == pid, code)
		// Refused restarts leave the process alone.
		s.run_seq = 1
		f.gate.vault = locked
		_, _, code, _ = app_start_run(&f.gate, &s)
		testing.expect_value(t, code, "vault_locked")
		f.gate.vault = unlocked
		revoke(&f)
		_, _, code, _ = app_start_run(&f.gate, &s)
		testing.expect_value(t, code, "grant_missing")
		testing.expect(t, bridge_os_pid_alive(pid))
		grant(t, &f)
		pid2, port2, code2, _ := app_start_run(&f.gate, &s)
		testing.expect(t, code2 == "" && pid2 != pid && port2 == port, code2)
		testing.expect(t, strings.count(runs(&f, 2), "\n") == 2 && !bridge_os_pid_alive(pid))
		live, _ := bridge_shell_session_snapshot(&bridge_shell_session_map, "sh_live")
		testing.expect(t, live.run_seq == 1 && live.pid == pid2 && live.kind == .App && live.cmd == "")
		bridge_shell_session_snapshot_destroy(&bridge_shell_session_map, live)
		// A script: its input, its exit code, and only once.
		job := start(&f, "run_job", "job", "sh_job")
		job.inputs = `{"title":"it's $(x)"}`
		_, _, code, _ = app_start_run(&f.gate, &job)
		testing.expect_value(t, code, "")
		state: App_Status_Session
		wait_ended :: proc(run: string) -> (state: App_Status_Session) {
			for _ in 0 ..< 400 {
				list := app_run_sessions(&bridge_shell_session_map, run)
				if len(list) == 1 && !list[0].live do return list[0]
				time.sleep(25 * time.Millisecond)
			}
			return {live = true}
		}
		state = wait_ended("run_job")
		testing.expect(t, !state.live && state.exit_code_set && state.exit_code == 3, fmt.tprint(state))
		out := bridge_app_join(f.data, "/apps/app_s/env_s/runs/run_job/out")
		text, _ := os.read_entire_file(out, context.temp_allocator)
		testing.expect_value(t, string(text), "it's $(x)\n")
		_, _, code, _ = app_start_run(&f.gate, &job)
		testing.expect_value(t, code, "app_run_ended")
		// Not even when this bridge forgot the session.
		sync.mutex_lock(&bridge_shell_session_map.mu)
		_, gone := delete_key(&bridge_shell_session_map.sessions, "sh_job")
		sync.mutex_unlock(&bridge_shell_session_map.mu)
		bridge_shell_session_free_fields(gone, bridge_shell_session_map_allocator(&bridge_shell_session_map))
		_, _, code, _ = app_start_run(&f.gate, &job)
		testing.expect_value(t, code, "app_run_ended")
		// Its timeout, enforced here.
		slow := start(&f, "run_slow", "slow", "sh_slow")
		_, _, code, _ = app_start_run(&f.gate, &slow)
		testing.expect_value(t, code, "")
		state = wait_ended("run_slow")
		testing.expect(t, !state.live && state.killed, fmt.tprint(state))
		// REQ-VOICE-1: the daemon keeps an exited process's entry after this bridge forgot its session
		// (a restart); starting it again under the same id closes that entry first.
		once := start(&f, "run_once", "once", "sh_once")
		_, _, code, _ = app_start_run(&f.gate, &once)
		testing.expect_value(t, code, "")
		state = wait_ended("run_once")
		testing.expect(t, !state.live, fmt.tprint(state))
		testing.expect(t, bridge_pty_host_is_registered(socket, "sh_once"), "the daemon keeps the exited entry")
		sync.mutex_lock(&bridge_shell_session_map.mu)
		_, forgot := delete_key(&bridge_shell_session_map.sessions, "sh_once")
		sync.mutex_unlock(&bridge_shell_session_map.mu)
		bridge_shell_session_free_fields(forgot, bridge_shell_session_map_allocator(&bridge_shell_session_map))
		once_pid: int
		once_pid, _, code, _ = app_start_run(&f.gate, &once)
		testing.expect(t, code == "" && once_pid > 0, code)
		testing.expect(t, bridge_pty_host_close(socket, "sh_once"))
		testing.expect(t, bridge_pty_host_close(socket, "sh_live"))
	}
}

// A need on another machine gets a loopback listener in NINJY_SVC_*; one on this machine keeps the
// service's own port, exactly as before. The listener is recorded in the session for a restart.
@(test)
test_app_session_remote_need_listener :: proc(t: ^testing.T) {
	f := setup(t, "remote", `"web":{"run":"./web","role":"web","port":"http","needs":["my-api","job"]},"my-api":{"run":"./api","role":"gpu","port":"tcp"},"job":{"run":"./job","role":"web"}`)
	defer vcs_test_rm(f.dir)
	prepare(t, &f)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	sync.mutex_guard(&app_registry_test_mutex) // its prune with no grace forgets other tests' runs

	// Same machine: the service's reserved port, no listener.
	local := start(&f, "run_remote_local")
	plan, code, _ := app_plan(&f.gate, &m, &local)
	if !testing.expect_value(t, code, "") do return
	own, _ := app_port_reserve(&m, "run_remote_local", "my-api")
	testing.expect_value(t, value(plan.env, "NINJY_SVC_MY_API_PORT"), bridge_app_itoa(own))
	testing.expect(t, plan.session.remote == "" && app_remote_listener_port("run_remote_local", "my-api") == 0)
	app_plan_destroy(&plan)

	// Another machine: a listener, the same one for every start of the run. A name that is no need,
	// or a need without a port, gets none.
	remote := start(&f, "run_remote")
	remote.remote_needs = {{"my-api", "tcp"}, {"job", "tcp"}, {"other", "tcp"}}
	plan, code, _ = app_plan(&f.gate, &m, &remote)
	if !testing.expect_value(t, code, "") do return
	port := app_remote_listener_port("run_remote", "my-api")
	testing.expect(t, port > 0 && app_remote_listener_port("run_remote", "job") == 0 && app_remote_listener_port("run_remote", "other") == 0)
	testing.expect_value(t, value(plan.env, "NINJY_SVC_MY_API_HOST"), "127.0.0.1")
	testing.expect_value(t, value(plan.env, "NINJY_SVC_MY_API_PORT"), bridge_app_itoa(port))
	testing.expect_value(t, value(plan.env, "NINJY_SVC_MY_API_URL"), bridge_app_join("tcp://127.0.0.1:", bridge_app_itoa(port)))
	testing.expect_value(t, plan.session.remote, bridge_app_join("my-api=", bridge_app_itoa(port), "\n"))
	app_plan_destroy(&plan)
	again, _, _ := app_plan(&f.gate, &m, &remote)
	testing.expect_value(t, value(again.env, "NINJY_SVC_MY_API_PORT"), bridge_app_itoa(port))
	app_plan_destroy(&again)

	// A connection becomes a stream (app_streams.odin); with no ready service in this bridge's
	// snapshot it is reset at once.
	client, dial_err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, port})
	if testing.expect(t, dial_err == nil) {
		_ = net.set_option(client, .Receive_Timeout, 5 * time.Second)
		buf: [16]byte
		n, recv_err := net.recv_tcp(client, buf[:])
		testing.expectf(t, n == 0 && recv_err != nil && recv_err != .Timeout, "the connection was not reset: %d %v", n, recv_err)
		net.close(client)
	}
	app_remote_listeners_prune(&m, 0) // no live session in this map
	testing.expect_value(t, app_remote_listener_port("run_remote", "my-api"), 0)
}

// A script that needs a process on another machine reaches it through the app's run: its listener,
// its registry and its streams are the app run's, and its session keeps them while it lives.
@(test)
test_app_script_remote_need_listener :: proc(t: ^testing.T) {
	f := setup(t, "script-remote", `"web":{"run":"./run","role":"web","port":"http"}`)
	defer vcs_test_rm(f.dir)
	publish_manifest(t, &f, SCRIPTS)
	prepare(t, &f)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	sync.mutex_guard(&app_registry_test_mutex) // its prune with no grace forgets other tests' runs

	s := start(&f, "run_script_remote", "report")
	s.remote_needs = {{"web", "http"}}
	testing.expect_value(t, plan_code(&f, &m, s), "app_service_not_running") // which app run is not said
	s.app_run_id = "run_app_remote"
	plan, code, _ := app_plan(&f.gate, &m, &s)
	if !testing.expect_value(t, code, "") do return
	port := app_remote_listener_port("run_app_remote", "web")
	testing.expect(t, port > 0 && app_remote_listener_port("run_script_remote", "web") == 0)
	testing.expect_value(t, value(plan.env, "NINJY_SVC_WEB_URL"), bridge_app_join("tcp://127.0.0.1:", bridge_app_itoa(port)))
	testing.expect(t, plan.session.script && plan.session.app_run == "run_app_remote" && plan.session.remote == bridge_app_join("web=", bridge_app_itoa(port), "\n"))

	// Its live session keeps the app run's listener, and the Hub hears the app run's registry revision.
	session := bridge_app_session_clone(plan.session, context.temp_allocator)
	app_plan_destroy(&plan)
	add_session(&m, {session_id = "sh_script_remote", kind = .App, status = .Running, app = session})
	testing.expect_value(t, app_registry_run(&m, "run_script_remote"), "run_app_remote")
	testing.expect_value(t, app_registry_run(&m, "run_other"), "run_other")
	app_remote_listeners_prune(&m, 0)
	testing.expect_value(t, app_remote_listener_port("run_app_remote", "web"), port)

	// A restarted bridge opens it again, under the app run, on the same port.
	bridge_shell_session_update_status(&m, "sh_script_remote", .Exited, 0, true)
	app_remote_listeners_prune(&m, 0)
	testing.expect_value(t, app_remote_listener_port("run_app_remote", "web"), 0)
	for _ in 0 ..< 100 { // its accept thread closes the socket
		socket, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, port})
		if err != nil do break
		net.close(socket)
		time.sleep(20 * time.Millisecond)
	}
	sess := m.sessions["sh_script_remote"]
	sess.status = .Running
	m.sessions["sh_script_remote"] = sess
	app_remote_listeners_restore(&m, "run_script_remote")
	testing.expect_value(t, app_remote_listener_port("run_app_remote", "web"), port)
	bridge_shell_session_update_status(&m, "sh_script_remote", .Exited, 0, true)
	app_remote_listeners_prune(&m, 0)
	testing.expect_value(t, app_remote_listener_port("run_app_remote", "web"), 0)
}

@(test)
test_app_purge_log_keeps_other_output_and_refuses_live_sessions :: proc(t: ^testing.T) {
	f := setup(t, "purge-log", `"web":{"run":"./run","role":"web"}`)
	defer vcs_test_rm(f.dir)
	m: Bridge_Shell_Session_Map
	defer map_destroy(&m)
	body := App_Purge_Log_Wire{app_id = "app_s", env_id = "env_s", session_id = "sh_a"}
	add_session(&m, {session_id = "sh_a", kind = .App, status = .Running, app = {app_id = "app_s", env_id = "env_s"}})
	log := bridge_app_join(f.dir, "/sh_a.out")
	other := bridge_app_join(f.dir, "/sh_b.out")
	tomb := bridge_app_join(f.dir, "/sh_a.out.reclaimed")
	for path in ([]string{log, other, tomb}) do testing.expect(t, os.write_entire_file(path, "a") == nil)
	testing.expect_value(t, app_purge_log(&m, f.dir, body), "app_volume_in_use")
	testing.expect(t, os.exists(log))
	bridge_shell_session_update_status(&m, "sh_a", .Exited, 0, true)
	wrong := body
	wrong.app_id = "app_other"
	testing.expect_value(t, app_purge_log(&m, f.dir, wrong), "app_session_mismatch")
	spec := bridge_app_join(f.dir, "/sh_a.json")
	testing.expect(t, os.write_entire_file(spec, "{}") == nil)
	testing.expect_value(t, app_purge_log(&m, f.dir, body), "app_volume_in_use")
	testing.expect(t, os.remove(spec) == nil)
	testing.expect_value(t, app_purge_log(&m, f.dir, body), "")
	testing.expect_value(t, app_purge_log(&m, f.dir, body), "") // lost acknowledgement
	testing.expect(t, !os.exists(log) && !os.exists(tomb) && os.exists(other))
}
