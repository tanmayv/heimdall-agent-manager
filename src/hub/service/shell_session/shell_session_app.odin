package shell_session

// App sessions (Apps & Scripts). Only the apps service calls these, after app_authorize; no route
// reaches them. The Hub sends ids and a commit, never a command, directory, environment or port:
// the bridge takes those from the owner's grant and the prepared checkout (docs/app-grants.md).

import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import placement "odin_test:hub/service/placement"
import project_service "odin_test:hub/service/project"

APP_START_TIMEOUT_MS :: 30_000
APP_STATUS_TIMEOUT_MS :: 35_000 // health checks may take a while
APP_RELEASE_TIMEOUT_MS :: 30_000 // it fetches; a slower fetch goes on and helps the next look
APP_PREPARE_TIMEOUT_MS :: 15_000 // only the answer; the work itself is asynchronous
APP_REGISTRY_TIMEOUT_MS :: 10_000 // the bridge only stores it

// App_Target names one environment on one bridge. The grant must match all of it.
App_Target :: struct {
	owner_user_id: domain.User_ID,
	bridge_id:     domain.Bridge_ID,
	app_id:        domain.App_ID,
	env_id:        domain.App_Env_ID,
	project_id:    domain.Project_ID,
	volume_name:   string, // checked against the sealed order for an app-wide delete
}

App_Process_Start :: struct {
	using target: App_Target,
	run_id:       domain.App_Run_ID,
	session_id:   string, // chosen by the apps service before the first start
	run_seq:      int, // 0 for the first start; the same number is the same start
	process:      string, // a process or a script
	commit_sha:   string,
	app_run_id:   domain.App_Run_ID, // a script's services
	inputs_json:  string, // a script's submission; never a secret
	secrets:      []contracts.App_Secret_Wire, // sealed; never logged or stored here
	volumes:      []contracts.App_Volume_Wire,
	remote_needs: []contracts.App_Remote_Need_Wire, // needs on another machine; only to a bridge with app_streams_v1
}

// app_owned_bridge checks durable enrollment only. A disconnected bridge can still be enrolled.
@(private)
app_owned_bridge :: proc(svc: ^Shell_Session_Service, target: App_Target) -> (domain.Bridge, domain.Domain_Error) {
	if svc == nil || svc.repo == nil || svc.bridges == nil do return {}, domain.domain_error(.Internal_Error, "shell session service is not configured")
	bridge, found, err := iface.bridge_get_bridge(svc.bridges, string(target.bridge_id))
	if err.code != .None do return {}, err
	if !found || bridge.owner_user_id != target.owner_user_id || bridge.revoked_at != "" {
		domain.bridge_destroy(&bridge)
		return {}, {code = .Not_Found, cause = APP_BRIDGE_MISSING, message = "bridge not found"}
	}
	return bridge, {}
}

app_bridge_enrollment :: proc(svc: ^Shell_Session_Service, target: App_Target) -> domain.Domain_Error {
	bridge, err := app_owned_bridge(svc, target)
	if err.code == .None do domain.bridge_destroy(&bridge)
	return err
}

// app_bridge_check: the bridge is the owner's, and it knows the app commands. Without the feature
// nothing is sent, so an old bridge never runs an app as another kind of session. `streams` also
// asks for app_streams_v1: app_registry and remote needs.
app_bridge_check :: proc(svc: ^Shell_Session_Service, target: App_Target, streams := false, deletion := false) -> domain.Domain_Error {
	bridge, err := app_owned_bridge(svc, target)
	if err.code != .None do return err
	defer domain.bridge_destroy(&bridge)
	if !placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_APP_SESSION_V1) do return {code = .Unprocessable_Entity, cause = APP_BRIDGE_TOO_OLD, message = "this bridge is too old to run apps; update it and try again"}
	if deletion && !placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_APP_DELETE_V1) do return {code = .Unprocessable_Entity, cause = APP_BRIDGE_TOO_OLD, message = "update the bridge to finish deleting the app"}
	if streams && !placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_APP_STREAMS_V1) do return {code = .Unprocessable_Entity, cause = APP_BRIDGE_NO_STREAMS, message = "this bridge is too old to reach a service on another machine; update it and try again"}
	return {}
}

APP_BRIDGE_MISSING :: "bridge_missing"
APP_BRIDGE_TOO_OLD :: "bridge_too_old"
APP_BRIDGE_NO_STREAMS :: "bridge_without_streams" // a need on another machine needs app_streams_v1

// shell_session_start_app starts one process of an app run, or starts it again as a higher run_seq.
// It may be repeated: a bridge answers the same run_seq with what already runs. Nothing is stored
// before the bridge accepted, so a refusal leaves no session behind.
shell_session_start_app :: proc(svc: ^Shell_Session_Service, start: App_Process_Start) -> (domain.Shell_Session, bool, domain.Domain_Error) {
	// A bridge without streams would give the process the service's own port, on the wrong machine.
	if err := app_bridge_check(svc, start.target, len(start.remote_needs) > 0); err.code != .None do return {}, false, err
	for need in start.remote_needs do if !domain.app_name_valid(need.service) || (need.protocol != "http" && need.protocol != "tcp") do return {}, false, domain.domain_error(.Validation_Failed, "a remote need is invalid")
	if !domain.app_name_valid(start.process) do return {}, false, domain.domain_error(.Validation_Failed, "app process name is invalid")
	if !domain.app_commit_valid(start.commit_sha) do return {}, false, domain.domain_error(.Validation_Failed, "an app starts from a full commit id")
	now := platform.clock_now(svc.clock)
	session := domain.Shell_Session {
		session_id = start.session_id, owner_user_id = string(start.owner_user_id), bridge_id = string(start.bridge_id),
		project_id = string(start.project_id), app_run_id = string(start.run_id), kind = domain.Shell_Session_Kind_App, label = start.process,
		status = domain.Shell_Session_Status_Running, run_seq = start.run_seq, started_at = now, created_at = now, last_activity_at = now,
	}
	if _, _, scoped := domain.shell_session_validate_scope(session); !scoped || start.session_id == "" || start.run_seq < 0 do return {}, false, domain.domain_error(.Validation_Failed, "an app session needs its run, bridge and id")
	stored, found, get_err := iface.shell_session_get(svc.repo, session.owner_user_id, session.session_id)
	if get_err.code != .None do return {}, false, get_err
	defer if found do domain.shell_session_destroy(stored)
	if found && !app_session_is(stored, start) do return {}, false, domain.domain_error(.Not_Found, "session not found")
	if found && domain.shell_session_kill_intent_pending(stored) do return {}, false, domain.domain_error(.Conflict, "the session is being stopped")
	if !found do if cap_err, over := _shell_session_check_cap(svc, session.owner_user_id, .App, session); over do return {}, false, cap_err

	command_id := platform.generate_id(svc.ids, "cmd_app_start_")
	body := struct {type, command_id, session_id, owner_user_id, started_at, app_id, env_id, project_id, run_id, process, commit, app_run_id, inputs: string, run_seq: int, secrets: []contracts.App_Secret_Wire, volumes: []contracts.App_Volume_Wire, remote_needs: []contracts.App_Remote_Need_Wire `json:"remote_needs,omitempty"`} {
		contracts.APP_START_COMMAND, command_id, session.session_id, session.owner_user_id, now,
		string(start.app_id), string(start.env_id), string(start.project_id),
		string(start.run_id), start.process, start.commit_sha, string(start.app_run_id), start.inputs_json, start.run_seq, start.secrets, start.volumes, start.remote_needs,
	}
	reply, sent, send_err := app_send(svc, start.bridge_id, command_id, body, APP_START_TIMEOUT_MS)
	if !sent do return session, false, send_err
	defer delete(reply)
	if !_json_bool(reply, "ok") do return session, false, _bridge_failure(reply, "bridge failed to start the app process", session.bridge_id)
	session.pid, session.server_port = _json_int(reply, "pid", 0), _json_int(reply, "server_port", 0)

	// Read again: its exit or a kill may have arrived while the reply was on its way.
	current, exists, _ := iface.shell_session_get(svc.repo, session.owner_user_id, session.session_id)
	defer if exists do domain.shell_session_destroy(current)
	if exists && current.run_seq >= session.run_seq && domain.shell_session_is_terminal(current) && domain.shell_session_terminal_is_observed(current) do return session, true, {}
	if exists {
		session.created_at = current.created_at
		if !domain.shell_session_is_terminal(current) do session.kill_requested_at = current.kill_requested_at
	}
	if _, err := iface.shell_session_upsert(svc.repo, session); err.code != .None do return session, false, err
	if !exists || domain.shell_session_is_terminal(current) do _shell_session_track_started(svc, session)
	_shell_session_publish_changed(svc, session, "running")
	if domain.shell_session_kill_intent_pending(session) do _ = _shell_session_dispatch_kill(svc, session.bridge_id, session.session_id, session.run_seq)
	return session, true, {}
}

@(private = "file")
app_session_is :: proc(session: domain.Shell_Session, start: App_Process_Start) -> bool {
	return session.kind == domain.Shell_Session_Kind_App && session.app_run_id == string(start.run_id) &&
		session.bridge_id == string(start.bridge_id) && session.label == start.process
}

// shell_session_stop_app kills a process of an app run. The intent is durable where a session row
// exists; the command is sent in any case, because a start whose answer was lost has no row.
shell_session_stop_app :: proc(svc: ^Shell_Session_Service, target: App_Target, session_id: string, run_seq: int) -> domain.Domain_Error {
	if err := app_bridge_check(svc, target); err.code != .None && err.cause != APP_BRIDGE_TOO_OLD do return err
	session, found, err := iface.shell_session_get(svc.repo, string(target.owner_user_id), session_id)
	if err.code != .None do return err
	defer if found do domain.shell_session_destroy(session)
	if found && !domain.shell_session_is_terminal(session) {
		_, _, err = _shell_session_record_and_dispatch_kill(svc, string(target.owner_user_id), session_id, string(target.bridge_id), run_seq)
		return err
	}
	_ = _shell_session_dispatch_kill(svc, string(target.bridge_id), session_id, run_seq)
	return {}
}

// App_Session_State is one session of a run as its bridge sees it now.
App_Session_State :: struct {
	session_id, process:   string,
	run_seq, port:         int,
	live, healthy, killed: bool,
	exit_code_set:         bool,
	exit_code:             int,
}

App_Run_State :: struct {
	ok:       bool,
	grant:    string, // why a start would be refused now; "" when it would not be
	sessions: []App_Session_State,
	registry_revision: i64, // of the run's registry snapshot the bridge holds; 0 for none
}

// app_run_state asks the bridge what is alive. It also closes session rows the bridge no longer runs,
// and fills in an exit that only reached the Hub. All strings are temp.
app_run_state :: proc(svc: ^Shell_Session_Service, target: App_Target, run_id: domain.App_Run_ID, expected: []App_Session_State) -> (state: App_Run_State, err: domain.Domain_Error) {
	command_id := platform.generate_id(svc.ids, "cmd_app_status_")
	body := struct {type, command_id, app_id, env_id, project_id, run_id: string} {
		contracts.APP_STATUS_COMMAND, command_id, string(target.app_id), string(target.env_id), string(target.project_id), string(run_id),
	}
	err = app_bridge_check(svc, target)
	if err.code != .None do return
	reply: string
	sent: bool
	reply, sent, err = app_send(svc, target.bridge_id, command_id, body, APP_STATUS_TIMEOUT_MS)
	if !sent do return
	defer delete(reply)
	if !_json_bool(reply, "ok") do return {}, _bridge_failure(reply, "bridge failed to report the app run", string(target.bridge_id))
	if json.unmarshal(transmute([]byte)reply, &state, .JSON, context.temp_allocator) != nil do return {}, {code = .Internal_Error, cause = "invalid_reply", message = "the bridge's answer could not be read"}
	err = {}

	missing := make([dynamic]App_Session_State, context.temp_allocator)
	expected_next: for want in expected {
		reported: ^App_Session_State
		for &s in state.sessions do if s.session_id == want.session_id do reported = &s
		if reported != nil && reported.run_seq >= want.run_seq {
			if !reported.live do _ = shell_session_handle_exited(svc, want.session_id, string(target.bridge_id), "killed" if reported.killed else "exited", reported.exit_code, reported.exit_code_set, reported.run_seq)
			continue
		}
		// Not there. A row that ended tells its exit code; one that did not is closed.
		row, found, row_err := iface.shell_session_get(svc.repo, string(target.owner_user_id), want.session_id)
		if row_err.code != .None || !found do continue
		defer domain.shell_session_destroy(row)
		if row.run_seq != want.run_seq do continue
		if !domain.shell_session_is_terminal(row) do _ = shell_session_handle_exited(svc, want.session_id, string(target.bridge_id), domain.Shell_Session_Status_Failed, 0, false, row.run_seq)
		append(&missing, App_Session_State{
			session_id = want.session_id, process = want.process, run_seq = row.run_seq,
			killed = row.status == "killed", exit_code_set = row.exit_code_set, exit_code = row.exit_code,
		})
	}
	if len(missing) > 0 {
		all := make([dynamic]App_Session_State, context.temp_allocator)
		append(&all, ..state.sessions)
		append(&all, ..missing[:])
		state.sessions = all[:]
	}
	return
}

// app_registry sends a run's registry snapshot to one bridge of that run. A bridge without
// app_streams_v1 gets nothing: sent is false and so is the error.
app_registry :: proc(svc: ^Shell_Session_Service, target: App_Target, snapshot: contracts.App_Registry_Wire) -> (sent: bool, err: domain.Domain_Error) {
	err = app_bridge_check(svc, target, streams = true)
	if err.cause == APP_BRIDGE_NO_STREAMS || err.cause == APP_BRIDGE_TOO_OLD do return false, {}
	if err.code != .None do return
	if snapshot.run_id == "" || snapshot.revision < 0 do return false, domain.domain_error(.Validation_Failed, "the registry snapshot is invalid")
	wire := snapshot
	wire.type, wire.command_id = contracts.APP_REGISTRY_COMMAND, platform.generate_id(svc.ids, "cmd_app_registry_")
	reply: string
	reply, sent, err = app_send(svc, target.bridge_id, wire.command_id, wire, APP_REGISTRY_TIMEOUT_MS)
	if !sent do return
	defer delete(reply)
	if !_json_bool(reply, "ok") do return false, _bridge_failure(reply, "bridge refused the registry", string(target.bridge_id))
	return true, {}
}

// app_run_input passes one sealed script input on. The Hub cannot read it and stores none of it.
app_run_input :: proc(svc: ^Shell_Session_Service, target: App_Target, run_id: domain.App_Run_ID, sealed: string) -> domain.Domain_Error {
	if err := app_bridge_check(svc, target); err.code != .None do return err
	command_id := platform.generate_id(svc.ids, "cmd_app_run_input_")
	body := struct {type, command_id, app_id, env_id, project_id, run_id, sealed: string} {
		contracts.APP_RUN_INPUT_COMMAND, command_id, string(target.app_id), string(target.env_id), string(target.project_id), string(run_id), sealed,
	}
	reply, sent, err := app_send(svc, target.bridge_id, command_id, body, APP_STATUS_TIMEOUT_MS)
	if !sent do return err
	defer delete(reply)
	if !_json_bool(reply, "ok") do return _bridge_failure(reply, "bridge refused the input", string(target.bridge_id))
	return {}
}

// app_grant_op passes a sealed grant or removal on. The Hub cannot read one, and is
// trusted not to have one forged (docs/app-grants.md).
app_grant_op :: proc(svc: ^Shell_Session_Service, target: App_Target, kind, sealed: string) -> domain.Domain_Error {
	if err := app_bridge_check(svc, target); err.code != .None do return err
	command_id := platform.generate_id(svc.ids, "cmd_app_grant_")
	body := struct {type, command_id, kind, env_id, sealed: string} {contracts.APP_GRANT_OP_COMMAND, command_id, kind, string(target.env_id), sealed}
	reply, sent, err := app_send(svc, target.bridge_id, command_id, body, APP_PREPARE_TIMEOUT_MS)
	if !sent do return err
	defer delete(reply)
	if !_json_bool(reply, "ok") do return _bridge_failure(reply, "bridge refused the grant", string(target.bridge_id))
	return {}
}

// App_Release_Wanted is what the Hub believes the grant says; the bridge refuses when it differs. An
// empty ref_kind accepts the grant's rule. An empty commit is the newest.
App_Release_Wanted :: struct {
	ref_kind, ref, manifest_path, commit: string,
}

// app_release asks a bridge what is published now. It checks out, builds and starts nothing. The
// caller owns the reply.
app_release :: proc(svc: ^Shell_Session_Service, target: App_Target, wanted: App_Release_Wanted) -> (reply: string, err: domain.Domain_Error) {
	if wanted.commit != "" && !domain.app_commit_valid(wanted.commit) do return "", domain.domain_error(.Validation_Failed, "the commit must be a full commit id")
	err = app_bridge_check(svc, target)
	if err.code != .None do return
	command_id := platform.generate_id(svc.ids, "cmd_app_release_")
	body := struct {type, command_id, app_id, env_id, project_id, ref_kind, ref, manifest_path, commit: string} {
		contracts.APP_RELEASE_COMMAND, command_id, string(target.app_id), string(target.env_id), string(target.project_id),
		wanted.ref_kind, wanted.ref, wanted.manifest_path, wanted.commit,
	}
	sent: bool
	reply, sent, err = app_send(svc, target.bridge_id, command_id, body, APP_RELEASE_TIMEOUT_MS)
	if !sent do return "", err
	if !_json_bool(reply, "ok") {
		err = _bridge_failure(reply, "could not look for a new version", string(target.bridge_id))
		delete(reply)
		return "", err
	}
	return reply, {}
}

// app_volume_delete passes the owner's sealed order to delete a volume's data on. The Hub is
// trusted not to have one forged (docs/app-grants.md).
app_volume_delete :: proc(svc: ^Shell_Session_Service, target: App_Target, sealed: string) -> domain.Domain_Error {
	if err := app_bridge_check(svc, target, deletion = target.volume_name != ""); err.code != .None do return err
	command_id := platform.generate_id(svc.ids, "cmd_app_volume_delete_")
	body := struct {type, command_id, env_id, sealed: string, app_id, name: string `json:",omitempty"`} {
		contracts.APP_VOLUME_DELETE_COMMAND, command_id, string(target.env_id), sealed, string(target.app_id) if target.volume_name != "" else "", target.volume_name,
	}
	reply, sent, err := app_send(svc, target.bridge_id, command_id, body, APP_STATUS_TIMEOUT_MS)
	if !sent do return err
	defer delete(reply)
	if !_json_bool(reply, "ok") do return _bridge_failure(reply, "bridge did not delete the volume", string(target.bridge_id))
	if target.volume_name != "" && !_json_bool(reply, "target_verified") {
		return {code = .Unprocessable_Entity, cause = APP_BRIDGE_TOO_OLD, message = "update the bridge to verify the volume deletion"}
	}
	return {}
}

// app_purge_log removes the output of one stopped app process.
app_purge_log :: proc(svc: ^Shell_Session_Service, target: App_Target, session_id: string) -> domain.Domain_Error {
	if err := app_bridge_check(svc, target, deletion = true); err.code != .None do return err
	command_id := platform.generate_id(svc.ids, "cmd_app_purge_log_")
	body := struct {type, command_id, app_id, env_id, session_id: string} {
		contracts.APP_PURGE_LOG_COMMAND, command_id, string(target.app_id), string(target.env_id), session_id,
	}
	reply, sent, err := app_send(svc, target.bridge_id, command_id, body, APP_PREPARE_TIMEOUT_MS)
	if !sent do return err
	defer delete(reply)
	if !_json_bool(reply, "ok") do return _bridge_failure(reply, "bridge did not remove the run log", string(target.bridge_id))
	return {}
}

// app_prepare asks a bridge to check out and build code under its grant; "" is the newest commit.
// It returns as soon as the bridge accepted the work. The caller owns the reply.
app_prepare :: proc(svc: ^Shell_Session_Service, target: App_Target, commit_sha := "") -> (reply: string, err: domain.Domain_Error) {
	return app_prepare_send(svc, contracts.APP_PREPARE_COMMAND, target, commit_sha)
}

// app_prepare_status returns the bridge's app_prepare_status_result. The caller owns the reply.
app_prepare_status :: proc(svc: ^Shell_Session_Service, target: App_Target, commit_sha := "") -> (reply: string, err: domain.Domain_Error) {
	return app_prepare_send(svc, contracts.APP_PREPARE_STATUS_COMMAND, target, commit_sha)
}

@(private = "file")
app_prepare_send :: proc(svc: ^Shell_Session_Service, type: string, target: App_Target, commit_sha: string) -> (reply: string, err: domain.Domain_Error) {
	if commit_sha != "" && !domain.app_commit_valid(commit_sha) do return "", domain.domain_error(.Validation_Failed, "the commit must be a full commit id")
	err = app_bridge_check(svc, target)
	if err.code != .None do return
	command_id := platform.generate_id(svc.ids, "cmd_app_prepare_")
	body := struct {type, command_id, app_id, env_id, project_id, commit: string} {
		type, command_id, string(target.app_id), string(target.env_id), string(target.project_id), commit_sha,
	}
	sent: bool
	reply, sent, err = app_send(svc, target.bridge_id, command_id, body, APP_PREPARE_TIMEOUT_MS)
	if !sent do return "", err
	if !_json_bool(reply, "ok") {
		err = _bridge_failure(reply, "bridge failed to prepare the app", string(target.bridge_id))
		delete(reply)
		return "", err
	}
	return reply, {}
}

@(private = "file")
app_send :: proc(svc: ^Shell_Session_Service, bridge_id: domain.Bridge_ID, command_id: string, body: $T, timeout_ms: int) -> (reply: string, sent: bool, err: domain.Domain_Error) {
	bytes, marshal_err := json.marshal(body, allocator = context.temp_allocator)
	if marshal_err != nil do return "", false, domain.domain_error(.Internal_Error, "app command could not be encoded")
	return project_service.bridge_command_send_runtime_wait(svc.bridge_command_sink, project_service.Runtime_Command{bridge_id = string(bridge_id), command_id = command_id, body_json = string(bytes)}, timeout_ms)
}
