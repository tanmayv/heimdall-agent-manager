#+private file
package shell_session

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import project_service "odin_test:hub/service/project"

// App sessions at the Hub: who may start them, what is sent, and what never reaps them.

Fixture :: struct {
	svc:     Shell_Session_Service,
	repo:    iface.Shell_Session_Repository,
	bridges: iface.Bridge_Repository,
	ids:     platform.ID_Generator,
	clock:   platform.Clock,
	row:     domain.Shell_Session, // the one stored row
	live:    int,
	bridge:  domain.Bridge,
	reply:   string,
	body:    string, // last command
	sent:    int,
}

COMMIT :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

// Everything the fakes hold lives in the test's temp allocator.
make_fixture :: proc(f: ^Fixture) {
	f.repo = {
		ctx = f,
		upsert = proc(ctx: rawptr, s: domain.Shell_Session) -> (bool, domain.Domain_Error) {
			(^Fixture)(ctx).row = s
			return true, {}
		},
		get = proc(ctx: rawptr, owner, id: string) -> (domain.Shell_Session, bool, domain.Domain_Error) {
			row := (^Fixture)(ctx).row
			return row, row.session_id == id && row.owner_user_id == owner, {}
		},
		get_by_id = proc(ctx: rawptr, bridge, id: string) -> (domain.Shell_Session, bool, domain.Domain_Error) {
			row := (^Fixture)(ctx).row
			return row, row.session_id == id && row.bridge_id == bridge, {}
		},
		count_live = proc(ctx: rawptr, owner, kind, column, value: string) -> (int, domain.Domain_Error) {
			f := (^Fixture)(ctx)
			return f.live if kind == "app" && column == "app_run_id" && value == "run_1" else -1, {}
		},
		set_kill_requested = proc(ctx: rawptr, owner, id, at: string) -> (bool, domain.Domain_Error) {
			(^Fixture)(ctx).row.kill_requested_at = at
			return true, {}
		},
		// As if a listing returned the app session: the reapers must refuse it themselves.
		list_by_chain = proc(ctx: rawptr, owner, chain, status, cursor: string, limit: int) -> ([dynamic]domain.Shell_Session, string, domain.Domain_Error) {
			return listed(ctx), "", {}
		},
		list_live_by_kind = proc(ctx: rawptr, kind: string, limit: int) -> ([dynamic]domain.Shell_Session, domain.Domain_Error) {
			return listed(ctx), {}
		},
	}
	f.bridges = {ctx = f, get_bridge = proc(ctx: rawptr, id: string) -> (domain.Bridge, bool, domain.Domain_Error) {
		return (^Fixture)(ctx).bridge, id == "brg_1", {}
	}}
	f.bridge = {bridge_id = "brg_1", owner_user_id = "usr_1", capabilities_json = `{"features":["app_session_v1"]}`}
	f.reply = `{"ok":true,"pid":42,"server_port":45001}`
	f.ids = platform.real_id_generator()
	f.clock = {now = proc(ctx: rawptr) -> string { return "2026-12-01T10:00:00Z" }}
	f.svc = new_shell_session_service(repo = &f.repo, ids = &f.ids, clock = &f.clock, bridge_command_sink = {
		ctx = f,
		send_runtime_command = proc(ctx: rawptr, c: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
			f := (^Fixture)(ctx)
			f.body, f.sent = strings.clone(c.body_json, context.temp_allocator), f.sent + 1
			return true, {}
		},
		send_runtime_command_wait = proc(ctx: rawptr, c: project_service.Runtime_Command, timeout: int) -> (string, bool, domain.Domain_Error) {
			f := (^Fixture)(ctx)
			f.body, f.sent = strings.clone(c.body_json, context.temp_allocator), f.sent + 1
			return strings.clone(f.reply), true, {}
		},
	})
	f.svc.bridges = &f.bridges
}

// The fakes hand out literals and the fixture's own strings, so nothing may free them.
listed :: proc(ctx: rawptr) -> [dynamic]domain.Shell_Session {
	row := (^Fixture)(ctx).row
	list := make([dynamic]domain.Shell_Session, context.temp_allocator)
	append(&list, row)
	return list
}

start_input :: proc() -> App_Process_Start {
	return {session_id = "sh_1", owner_user_id = "usr_1", bridge_id = "brg_1", app_id = "app_1", env_id = "env_1", project_id = "prj_1", run_id = "run_1", process = "web", commit_sha = COMMIT}
}

@(test)
test_app_session_is_not_startable_by_a_caller :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	make_fixture(&f)
	defer shell_session_service_free(&f.svc)
	callers := []contracts.Auth_Context{
		{kind = .Session, user_id = "usr_1"}, {kind = .OIDC, user_id = "usr_1"}, {kind = .Internal_User, user_id = "usr_1"},
		{kind = .Instance_Token, user_id = "usr_1", agent_instance_id = "inst_1"},
	}
	for auth in callers {
		_, ok, err := shell_session_create(&f.svc, auth, {bridge_id = "brg_1", kind = "app", cmd = "sh", enc_spec = "vault:v2:x"})
		testing.expect(t, !ok && err.code == .Forbidden && strings.contains(err.message, "the apps service"), err.message)
		f.row = {session_id = "sh_1", owner_user_id = "usr_1", bridge_id = "brg_1", kind = "app", app_run_id = "run_1", status = "running"}
		_, ok, err = shell_session_restart(&f.svc, auth, "sh_1")
		testing.expect(t, !ok && err.code == .Forbidden)
		_, ok, err = shell_session_set_port(&f.svc, auth, "sh_1", 22)
		testing.expect(t, !ok && err.code == .Conflict)
	}
	testing.expect_value(t, f.sent, 0)
	for kind in domain.Shell_Session_Kind {
		testing.expect_value(t, domain.shell_session_kind_may_start(kind, .Hub), kind == .App)
	}
	// Scope: its run and bridge, and nothing of the other kinds.
	s := domain.Shell_Session{kind = "app", bridge_id = "brg_1", app_run_id = "run_1"}
	_, _, scoped := domain.shell_session_validate_scope(s)
	testing.expect(t, scoped)
	for i in 0 ..< 5 {
		bad := s
		switch i {
		case 0: bad.app_run_id = ""
		case 1: bad.bridge_id = ""
		case 2: bad.chain_id = "chain"
		case 3: bad.agent_instance_id = "inst"
		case 4: bad.kind = "shell" // only an app has a run
		}
		_, _, scoped = domain.shell_session_validate_scope(bad)
		testing.expect(t, !scoped)
	}
}

@(test)
test_app_session_start_sends_ids_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	make_fixture(&f)
	defer shell_session_service_free(&f.svc)
	s, ok, err := shell_session_start_app(&f.svc, start_input())
	testing.expect(t, ok, err.message)
	testing.expect(t, s.status == "running" && s.pid == 42 && s.server_port == 45001 && s.app_run_id == "run_1" && s.kind == "app" && s.cmd == "" && s.cwd == "")
	testing.expect_value(t, f.row.server_port, 45001)
	value, parse_err := json.parse_string(f.body, .JSON, true)
	object, is_object := value.(json.Object)
	testing.expect(t, parse_err == nil && is_object)
	allowed := []string{"type", "command_id", "session_id", "owner_user_id", "started_at", "app_id", "env_id", "project_id", "run_id", "process", "commit", "run_seq", "app_run_id", "inputs", "secrets", "volumes"}
	testing.expect_value(t, len(object), len(allowed))
	for name in allowed do testing.expect(t, name in object, name)
	testing.expect(t, object["type"].(json.String) == "app_start" && object["commit"].(json.String) == COMMIT)

	// Again as the next run number: the same session, adopted only on success.
	next := start_input()
	next.run_seq = 1
	next.secrets, next.volumes = {{"API_KEY", "vault:v2:sealed", ""}}, {{"db", true}}
	f.reply = `{"ok":false,"error":{"code":"vault_locked","class":"fatal","cause":"vault_locked","message":"x"}}`
	_, ok, err = shell_session_start_app(&f.svc, next)
	testing.expect(t, !ok && err.code == .Vault_Locked && f.row.run_seq == 0)
	f.reply = `{"ok":true,"pid":43,"server_port":45001}`
	s, ok, err = shell_session_start_app(&f.svc, next)
	testing.expect(t, ok && s.run_seq == 1 && s.pid == 43 && f.row.run_seq == 1 && strings.contains(f.body, `"run_seq":1`), err.message)
	testing.expect(t, strings.contains(f.body, `"secrets":[{"name":"API_KEY","sealed":"vault:v2:sealed","reference":""}],"volumes":[{"name":"db","create":true}]`), f.body)
	testing.expect(t, !strings.contains(fmt.tprint(f.row), "vault:")) // not part of the session
	other := next
	other.run_id = "run_2"
	_, ok, err = shell_session_start_app(&f.svc, other)
	testing.expect(t, !ok && err.code == .Not_Found)

	// A refusal carries its reason and leaves no session behind.
	f.row = {}
	f.reply = `{"ok":false,"error":{"code":"forbidden","class":"fatal","cause":"grant_missing","message":"x"}}`
	_, ok, err = shell_session_start_app(&f.svc, start_input())
	testing.expect(t, !ok && err.code == .Forbidden && err.cause == "grant_missing" && f.row.session_id == "")
	// The cap counts the run's live sessions.
	f.live, f.sent = domain.SHELL_SESSION_MAX_LIVE_APPS_PER_RUN, 0
	_, ok, err = shell_session_start_app(&f.svc, start_input())
	testing.expect(t, !ok && err.code == .Conflict && f.sent == 0)
}

@(test)
test_app_session_old_or_foreign_bridge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	make_fixture(&f)
	defer shell_session_service_free(&f.svc)
	check :: proc(t: ^testing.T, f: ^Fixture, want: domain.Error_Code, loc := #caller_location) {
		_, _, err := shell_session_start_app(&f.svc, start_input())
		testing.expect_value(t, err.code, want, loc)
		_, err = app_run_state(&f.svc, start_input().target, "run_1", nil)
		testing.expect_value(t, err.code, want, loc)
		testing.expect_value(t, app_run_input(&f.svc, start_input().target, "run_1", "vault:v2:x").code, want, loc)
		testing.expect_value(t, app_volume_delete(&f.svc, start_input().target, "vault:v2:x").code, want, loc)
		_, err = app_prepare(&f.svc, start_input().target)
		testing.expect_value(t, err.code, want, loc)
		_, err = app_prepare_status(&f.svc, start_input().target)
		testing.expect_value(t, err.code, want, loc)
		_, err = app_release(&f.svc, start_input().target, {})
		testing.expect_value(t, err.code, want, loc)
		testing.expect_value(t, app_grant_op(&f.svc, start_input().target, "app_grant", "vault:v2:x").code, want, loc)
		testing.expect(t, f.sent == 0 && f.row.session_id == "", "something was sent or stored", loc = loc)
	}
	f.bridge.capabilities_json = `{"features":["start_agent_v1"]}`
	check(t, &f, .Unprocessable_Entity)
	f.bridge.capabilities_json = ""
	check(t, &f, .Unprocessable_Entity)
	f.bridge.capabilities_json, f.bridge.owner_user_id = `{"features":["app_session_v1"]}`, "usr_2"
	check(t, &f, .Not_Found)
	f.bridge.owner_user_id, f.bridge.revoked_at = "usr_1", "2026-12-01T00:00:00Z"
	check(t, &f, .Not_Found)
	f.bridge.revoked_at = ""

	reply, err := app_prepare(&f.svc, start_input().target, COMMIT)
	testing.expect(t, err.code == .None && reply != "" && strings.contains(f.body, `"type":"app_prepare"`) && strings.contains(f.body, COMMIT))
	delete(reply)
	reply, err = app_release(&f.svc, start_input().target, {"branch", "main", "m", ""})
	testing.expect(t, err.code == .None && strings.contains(f.body, `"type":"app_release"`) && strings.contains(f.body, `"ref":"main"`))
	delete(reply)
	_, err = app_release(&f.svc, start_input().target, {commit = "main"})
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	testing.expect_value(t, app_grant_op(&f.svc, start_input().target, "app_grant", "vault:v2:x").code, domain.Error_Code.None)
	testing.expect(t, strings.contains(f.body, `"type":"app_grant_op"`) && strings.contains(f.body, `"sealed":"vault:v2:x"`) && strings.contains(f.body, `"env_id":"env_1"`))
	f.reply = `{"ok":false,"error":{"code":"forbidden","class":"fatal","cause":"grant_expired","message":"x"}}`
	testing.expect_value(t, app_grant_op(&f.svc, start_input().target, "app_grant", "vault:v2:x").cause, "grant_expired")
	_, err = app_prepare(&f.svc, start_input().target, "main")
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
}

@(test)
test_app_session_is_never_reaped :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	make_fixture(&f)
	defer shell_session_service_free(&f.svc)
	// Old, live, and (wrongly) listed for a chain.
	f.row = {session_id = "sh_1", owner_user_id = "usr_1", bridge_id = "brg_1", kind = "app", app_run_id = "run_1", chain_id = "chain_1", status = "running", started_at = "2020-01-01T00:00:00Z"}
	now, _ := platform.rfc3339_to_unix_ms("2026-12-01T10:00:00Z")
	testing.expect_value(t, shell_session_reap_aged_servers(&f.svc, now, 24 * 60 * 60 * 1000), 0)
	testing.expect_value(t, shell_session_reap_chain_servers(&f.svc, "usr_1", "chain_1"), 0)
	testing.expect(t, f.row.kill_requested_at == "" && f.sent == 0)
	// The owner can still stop it.
	_, ok, err := shell_session_kill(&f.svc, {kind = .Session, user_id = "usr_1"}, "sh_1")
	testing.expect(t, ok && f.row.kill_requested_at != "" && strings.contains(f.body, "shell_kill"), err.message)
	// A pending kill is not undone by a restart.
	f.row.chain_id = ""
	f.row.label = "web"
	next := start_input()
	next.run_seq = 1
	next.secrets, next.volumes = {{"API_KEY", "vault:v2:sealed", ""}}, {{"db", true}}
	_, restarted, restart_err := shell_session_start_app(&f.svc, next)
	testing.expect(t, !restarted && restart_err.code == .Conflict)
}

// What the bridge reports decides. A session it no longer runs is closed, with the exit code only if
// somebody saw it.
@(test)
test_app_run_state :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	make_fixture(&f)
	defer shell_session_service_free(&f.svc)
	want := []App_Session_State{{session_id = "sh_1", process = "web", run_seq = 1}}
	row := domain.Shell_Session{session_id = "sh_1", owner_user_id = "usr_1", bridge_id = "brg_1", kind = "app", app_run_id = "run_1", label = "web", status = "running", run_seq = 1}
	ask :: proc(t: ^testing.T, f: ^Fixture, want: []App_Session_State, loc := #caller_location) -> App_Run_State {
		state, err := app_run_state(&f.svc, start_input().target, "run_1", want)
		testing.expect(t, err.code == .None, err.message, loc = loc)
		return state
	}
	f.row = row
	f.reply = `{"ok":true,"grant":"vault_locked","sessions":[{"session_id":"sh_1","process":"web","run_seq":1,"port":45001,"live":true,"healthy":true,"killed":false,"exit_code_set":false,"exit_code":0}]}`
	state := ask(t, &f, want)
	testing.expect(t, state.grant == "vault_locked" && len(state.sessions) == 1 && state.sessions[0].live && state.sessions[0].port == 45001 && f.row.status == "running")

	f.reply = `{"ok":true,"grant":"","sessions":[{"session_id":"sh_1","process":"web","run_seq":1,"live":false,"exit_code_set":true,"exit_code":7}]}`
	state = ask(t, &f, want)
	testing.expect(t, f.row.status == "exited" && f.row.exit_code == 7 && state.sessions[0].exit_code == 7)

	// The bridge forgot it; the Hub saw the exit.
	f.reply = `{"ok":true,"grant":"","sessions":[]}`
	state = ask(t, &f, want)
	testing.expect(t, len(state.sessions) == 1 && !state.sessions[0].live && state.sessions[0].exit_code_set && state.sessions[0].exit_code == 7)

	// Nobody saw an exit: the row is closed without a code.
	f.row = row
	state = ask(t, &f, want)
	testing.expect(t, f.row.status == "failed" && !f.row.exit_code_set && len(state.sessions) == 1 && !state.sessions[0].exit_code_set)

	// A start whose answer was lost: no row, nothing known.
	f.row = {}
	testing.expect_value(t, len(ask(t, &f, want).sessions), 0)

	// Stopping works with a row (durable) and without one.
	testing.expect_value(t, shell_session_stop_app(&f.svc, start_input().target, "sh_1", 1).code, domain.Error_Code.None)
	testing.expect(t, strings.contains(f.body, "shell_kill") && f.row.kill_requested_at == "")
	f.row = row
	testing.expect_value(t, shell_session_stop_app(&f.svc, start_input().target, "sh_1", 1).code, domain.Error_Code.None)
	testing.expect(t, f.row.kill_requested_at != "")
}

// app_streams_v1: only a bridge with it is told of a need on another machine or sent a run's
// registry; another owner's bridge gets neither.
@(test)
test_app_streams_need_the_feature :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	make_fixture(&f)
	defer shell_session_service_free(&f.svc)
	remote := start_input()
	remote.remote_needs = {{"api", "tcp"}}
	snapshot := contracts.App_Registry_Wire{run_id = "run_1", revision = 3, services = {{"api", "brg_2", "tcp", "ready", 1}}}

	// Without the feature: the start is refused before anything is sent, the snapshot is not sent.
	_, ok, err := shell_session_start_app(&f.svc, remote)
	testing.expect(t, !ok && err.code == .Unprocessable_Entity && err.cause == APP_BRIDGE_NO_STREAMS && f.sent == 0 && f.row.session_id == "", err.message)
	sent: bool
	sent, err = app_registry(&f.svc, remote.target, snapshot)
	testing.expect(t, !sent && err.code == .None && f.sent == 0)
	// Without app_session_v1 either: still nothing.
	f.bridge.capabilities_json = `{"features":["app_streams_v1"]}`
	sent, err = app_registry(&f.svc, remote.target, snapshot)
	testing.expect(t, !sent && err.code == .None && f.sent == 0)

	// With it.
	f.bridge.capabilities_json = `{"features":["app_session_v1","app_streams_v1"]}`
	_, ok, err = shell_session_start_app(&f.svc, remote)
	testing.expect(t, ok, err.message)
	testing.expect(t, strings.contains(f.body, `"remote_needs":[{"service":"api","protocol":"tcp"}]`), f.body)
	sent, err = app_registry(&f.svc, remote.target, snapshot)
	testing.expect(t, sent && err.code == .None, err.message)
	testing.expect(t, strings.contains(f.body, `"type":"app_registry"`) && strings.contains(f.body, `"run_id":"run_1","revision":3,"services":[{"service":"api","bridge_id":"brg_2","protocol":"tcp","state":"ready","generation":1}]`), f.body)
	// A start without remote needs says nothing of them.
	_, ok, err = shell_session_start_app(&f.svc, start_input())
	testing.expect(t, ok && !strings.contains(f.body, "remote_needs"), f.body)
	bad := remote
	bad.remote_needs = {{"api", "udp"}}
	_, ok, err = shell_session_start_app(&f.svc, bad)
	testing.expect(t, !ok && err.code == .Validation_Failed)

	// Another owner's bridge: not found, nothing sent.
	f.bridge.owner_user_id, f.sent = "usr_2", 0
	sent, err = app_registry(&f.svc, remote.target, snapshot)
	testing.expect(t, !sent && err.code == .Not_Found && f.sent == 0)
	_, ok, err = shell_session_start_app(&f.svc, remote)
	testing.expect(t, !ok && err.code == .Not_Found && f.sent == 0)
}

@(test)
test_app_delete_requires_bridge_that_verifies_target :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	make_fixture(&f)
	defer shell_session_service_free(&f.svc)
	target := start_input().target
	target.volume_name = "db"
	// Lacking a new feature is not the same as losing enrollment.
	testing.expect(t, app_bridge_enrollment(&f.svc, target).code == .None)
	f.bridge.revoked_at = "2026-12-01T00:00:00Z"
	testing.expect_value(t, app_bridge_enrollment(&f.svc, target).cause, APP_BRIDGE_MISSING)
	f.bridge.revoked_at = ""
	other_owner := target
	other_owner.owner_user_id = "usr_2"
	testing.expect_value(t, app_bridge_enrollment(&f.svc, other_owner).cause, APP_BRIDGE_MISSING)
	absent := target
	absent.bridge_id = "brg_absent"
	testing.expect_value(t, app_bridge_enrollment(&f.svc, absent).cause, APP_BRIDGE_MISSING)
	testing.expect_value(t, app_volume_delete(&f.svc, target, "vault:v2:x").cause, APP_BRIDGE_TOO_OLD)
	testing.expect_value(t, app_purge_log(&f.svc, target, "sh_1").cause, APP_BRIDGE_TOO_OLD)
	testing.expect_value(t, f.sent, 0)
	f.bridge.capabilities_json = `{"features":["app_session_v1","app_delete_v1"]}`
	f.reply = `{"ok":true}`
	testing.expect_value(t, app_volume_delete(&f.svc, target, "vault:v2:x").cause, APP_BRIDGE_TOO_OLD)
	f.reply = `{"ok":true,"target_verified":true}`
	testing.expect(t, app_volume_delete(&f.svc, target, "vault:v2:x").code == .None)
	testing.expect(t, strings.contains(f.body, `"app_id":"app_1"`) && strings.contains(f.body, `"name":"db"`), f.body)
	testing.expect(t, app_purge_log(&f.svc, target, "sh_1").code == .None)
	testing.expect(t, strings.contains(f.body, `"type":"app_purge_log"`) && strings.contains(f.body, `"session_id":"sh_1"`), f.body)
}

// F1: the Hub relays the caller's seal for set_port to the bridge, which takes the
// port from it; a malformed seal is refused before anything is sent.
@(test)
test_set_port_relays_the_sealed_op :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Fixture
	make_fixture(&f)
	defer shell_session_service_free(&f.svc)
	f.repo.set_server_port = proc(ctx: rawptr, owner, id: string, port: int) -> (bool, domain.Domain_Error) { return true, {} }
	f.reply = `{"ok":true}`
	f.row = {session_id = "sh_1", owner_user_id = "usr_1", bridge_id = "brg_1", kind = "server", status = "running"}
	auth := contracts.Auth_Context{kind = .Session, user_id = "usr_1"}

	_, ok, err := shell_session_set_port(&f.svc, auth, "sh_1", 8080, "vault:v2:seal")
	testing.expect(t, ok, err.message)
	testing.expect(t, strings.contains(f.body, `"server_port":8080,"sealed_op":"vault:v2:seal"`), f.body)

	sent := f.sent
	_, ok, err = shell_session_set_port(&f.svc, auth, "sh_1", 8080, `bad"seal`)
	testing.expect(t, !ok && err.code == .Validation_Failed)
	testing.expect_value(t, f.sent, sent)
}
