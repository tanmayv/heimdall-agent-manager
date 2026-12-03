package apps

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import shells "odin_test:hub/service/shell_session"
import app_manifest "odin_test:lib/app_manifest"

// Entries: every one calls app_authorize first. Starting and stopping only store the intent; they
// succeed while the bridge is offline, and the reconciler carries them out.

MAX_OPEN_SCRIPT_RUNS :: 16 // per environment
SEALED_INPUT_MAX_BYTES :: 1024 * 1024 // a bridge command holds no more

@(private)
Scope :: struct {
	uow:   iface.Unit_Of_Work,
	repo:  ^iface.App_Repository,
	owner: domain.User_ID,
	actor: domain.App_Actor,
	app:   domain.App,
	env:   domain.App_Env,
	open:  []domain.App_Run, // open runs of the environment, oldest first
}

// scope_open begins a unit of work on one environment after app_authorize. The caller ends it with
// scope_close, or commits it.
@(private)
scope_open :: proc(svc: ^Service, auth: contracts.Auth_Context, action: Action, env_id: domain.App_Env_ID) -> (s: Scope, err: domain.Domain_Error) {
	began: bool
	s.uow, began, err = iface.unit_of_work_begin(svc.factory)
	if !began do return {}, err
	defer if err.code != .None do tx_end(&s.uow)
	s.repo, s.owner = &s.uow.repos.apps, domain.User_ID(auth.user_id)
	s.env, err = s.repo.env_get(s.repo.ctx, s.owner, env_id)
	if err.code == .None do s.app, err = s.repo.get(s.repo.ctx, s.owner, s.env.app_id)
	if err.code != .None && err.code != .Not_Found do return
	// A missing row leaves an empty app, which authorize answers like a foreign one.
	_, err = app_authorize(auth, action, s.app)
	if err.code != .None do return
	if action == .Configure && s.app.deleting do return s, app_delete_locked()
	s.actor, _ = app_actor(auth)
	s.open, err = open_runs(s.repo, env_id)
	return
}

@(private)
scope_close :: proc(s: ^Scope) {
	tx_end(&s.uow)
}

@(private)
scope_commit :: proc(svc: ^Service, s: ^Scope) -> domain.Domain_Error {
	if err := tx_commit(&s.uow); err.code != .None do return err
	announce(svc, s.owner, s.app.app_id)
	return {}
}

OPEN_RUNS_MAX :: 2000

@(private)
open_runs :: proc(repo: ^iface.App_Repository, env_id: domain.App_Env_ID) -> (runs: []domain.App_Run, err: domain.Domain_Error) {
	all: []domain.App_Run
	all, err = repo.run_list_open(repo.ctx, OPEN_RUNS_MAX)
	list := make([dynamic]domain.App_Run, context.temp_allocator)
	for run in all do if run.env_id == env_id do append(&list, run)
	return list[:], err
}

// live_app_run is the app's own run that is meant to be running, or nil.
@(private)
live_app_run :: proc(open: []domain.App_Run) -> ^domain.App_Run {
	for &run in open do if run.script == "" && run.desired == .Running && run.status != .Failed do return &run
	return nil
}

@(private)
stored_package :: proc(repo: ^iface.App_Repository, owner: domain.User_ID, app_id: domain.App_ID, commit: string) -> (p: Package, known: bool) {
	if commit == "" do return
	row, err := repo.package_get(repo.ctx, owner, app_id, commit)
	if err.code != .None do return
	return package_parse(row.package_json)
}

// choose_bridge places a run: the machine its role is bound to, else the only bound one, else the only
// granted one. The reconciler checks every role once the package is known.
@(private)
choose_bridge :: proc(s: ^Scope, role: string) -> (bridge: domain.Bridge_ID, err: domain.Domain_Error) {
	bindings: []domain.App_Binding
	bindings, err = s.repo.binding_list(s.repo.ctx, s.owner, s.env.env_id)
	if err.code != .None do return
	for binding in bindings do if role != "" && binding.role == role do return binding.bridge_id, {}
	if len(bindings) > 0 do return bindings[0].bridge_id, {}
	flags: []domain.App_Grant_Flag
	flags, err = s.repo.grant_list(s.repo.ctx, s.owner, s.env.env_id)
	if err.code != .None do return
	if len(flags) == 1 do return flags[0].bridge_id, {}
	return "", refuse(REASON_NO_MACHINE, "choose the machine this app runs on")
}

Start_App :: struct {
	env_id:     domain.App_Env_ID,
	version_id: domain.App_Version_ID, // "" for a dev run
	commit_sha: string, // dev run: "" for the newest commit of the granted rule
	replace:    bool, // stop the running version; the new run waits until its processes are gone
}

// start_app records that the app should run. Asking again for what already runs is not an error,
// except that `replace` runs it anew. run_app (versions.odin) chooses the version.
start_app :: proc(svc: ^Service, auth: contracts.Auth_Context, input: Start_App) -> (run: domain.App_Run, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .Run, input.env_id)
	if err.code != .None do return
	defer scope_close(&s)
	if s.app.state != .Active do return {}, refuse("app_archived", "the app is archived")
	run, err = new_run(svc, &s, input.version_id, input.commit_sha)
	if err.code != .None do return {}, err
	if current := live_app_run(s.open); current != nil && !input.replace {
		if current.version_id == run.version_id && (run.commit_sha == "" || current.commit_sha == run.commit_sha) do return current^, {}
		return {}, refuse("already_running", "another version is running; stop it first")
	}
	role := ""
	if p, known := stored_package(s.repo, s.owner, s.app.app_id, run.commit_sha); known {
		if len(p.processes) == 0 do return {}, refuse("no_processes", "this package has only scripts")
		if err = check_secrets(&s, run, &p); err.code != .None do return {}, err
		role = p.processes[0].role
	}
	for other in s.open {
		if other.script == "" || other.desired == .Stopped do continue
		p, known := stored_package(s.repo, s.owner, s.app.app_id, other.commit_sha)
		if script := package_script(&p, other.script); known && script != nil && script.stops_app {
			return {}, refuse(REASON_VOLUME_IN_USE, strings.concatenate({"script ", other.script, " is using the app's data; wait for it or stop it"}, context.temp_allocator))
		}
	}
	run.bridge_id, err = choose_bridge(&s, role)
	if err.code != .None do return {}, err
	// In one unit of work with the new run: there is never a moment in which nothing is meant to run.
	if input.replace do for other in s.open do if other.script == "" {
		if err = s.repo.run_request_stop(s.repo.ctx, s.owner, other.run_id, s.actor); err.code != .None do return {}, err
	}
	if err = s.repo.run_create(s.repo.ctx, run); err.code != .None do return {}, err
	if err = s.repo.env_set_desired(s.repo.ctx, s.owner, s.env.env_id, .Running, s.actor, run.created_at); err.code != .None do return {}, err
	if err = scope_commit(svc, &s); err.code != .None do return {}, err
	for other in s.open do nudge(svc, other.run_id)
	nudge(svc, run.run_id)
	return run, {}
}

// stop_app records that the app should not run. Scripts are separate runs and go on.
stop_app :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID) -> domain.Domain_Error {
	context.allocator = context.temp_allocator
	s, err := scope_open(svc, auth, .Stop, env_id)
	if err.code != .None do return err
	defer scope_close(&s)
	now := platform.clock_now(svc.clock)
	if err = s.repo.env_set_desired(s.repo.ctx, s.owner, env_id, .Stopped, s.actor, now); err.code != .None do return err
	for run in s.open {
		if run.script != "" do continue
		if err = s.repo.run_request_stop(s.repo.ctx, s.owner, run.run_id, s.actor); err.code != .None do return err
	}
	if err = scope_commit(svc, &s); err.code != .None do return err
	for run in s.open do nudge(svc, run.run_id)
	return {}
}

Start_Script :: struct {
	env_id:      domain.App_Env_ID,
	script:      string,
	inputs_json: string, // a submission (app_manifest.parse_submission); never a secret's value
	version_id:  domain.App_Version_ID, // both "" use the running app's
	commit_sha:  string,
	plain_only:  bool, // refuse a script with a file or secret input (REASON_INPUTS_NEED_UI)
}

// start_script records one run of a script. It shares version and environment with the running app.
// Files and secrets follow with put_run_input; the run waits for them.
start_script :: proc(svc: ^Service, auth: contracts.Auth_Context, input: Start_Script) -> (run: domain.App_Run, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .Run, input.env_id)
	if err.code != .None do return
	defer scope_close(&s)
	if s.app.state != .Active do return {}, refuse("app_archived", "the app is archived")
	app_run := live_app_run(s.open)
	version, commit := input.version_id, input.commit_sha
	if app_run != nil {
		if version == "" && commit == "" do version, commit = app_run.version_id, app_run.commit_sha
		if version != app_run.version_id || (version == "" && commit != app_run.commit_sha) do return {}, refuse("other_version", "the running app uses another version; stop it first or run its version of the script")
	}
	run, err = new_run(svc, &s, version, commit)
	if err.code != .None do return {}, err
	p, known := stored_package(s.repo, s.owner, s.app.app_id, run.commit_sha)
	if !known do return {}, refuse("not_prepared", "this version is not prepared yet")
	script := package_script(&p, input.script)
	if script == nil do return {}, domain.domain_error(.Not_Found, "script not found")
	run.script = input.script
	run.inputs_json = input.inputs_json if input.inputs_json != "" else "{}"
	// Nothing of the inputs is stored before this: it is what keeps secrets out.
	definitions: []app_manifest.Input
	if script.inputs != "" {
		readable: bool
		definitions, readable = app_manifest.parse_inputs_text(script.inputs, context.temp_allocator)
		if !readable do return {}, fail_internal("the script's inputs could not be read")
	}
	// A caller that cannot seal (MCP) sends plain inputs only: a file or secret input it names, or one
	// the script requires, would leave the run waiting for put_run_input.
	if input.plain_only && !plain_inputs_only(definitions, run.inputs_json) {
		return {}, refuse(REASON_INPUTS_NEED_UI, "this script takes a file or secret input; run it from the Heimdall UI or ham-ctl")
	}
	if _, problem, valid := app_manifest.check_submission(definitions, run.inputs_json, nil, context.temp_allocator); !valid {
		message := problem.message if problem.input == "" else strings.concatenate({problem.input, ": ", problem.message}, context.temp_allocator)
		return {}, {code = .Validation_Failed, cause = "inputs_invalid", message = message}
	}
	if err = check_secrets(&s, run, &p); err.code != .None do return {}, err
	if script.stops_app && app_run != nil do return {}, refuse(REASON_VOLUME_IN_USE, "this script uses data of the running app; stop the app first")
	if len(script.needs) > 0 && app_run == nil do return {}, refuse(REASON_NEEDS_APP, strings.concatenate({"this script needs ", script.needs[0], "; start the app first"}, context.temp_allocator))
	scripts := 0
	for other in s.open do if other.script != "" do scripts += 1
	if scripts >= MAX_OPEN_SCRIPT_RUNS do return {}, refuse("too_many_runs", "too many scripts of this app are running")
	run.bridge_id, err = choose_bridge(&s, script.role)
	if err.code != .None do return {}, err
	if err = s.repo.run_create(s.repo.ctx, run); err.code != .None do return {}, err
	if err = scope_commit(svc, &s); err.code != .None do return {}, err
	nudge(svc, run.run_id)
	return run, {}
}

// plain_inputs_only: no file or secret input is named in the submission or required by the script.
@(private)
plain_inputs_only :: proc(definitions: []app_manifest.Input, inputs_json: string) -> bool {
	parsed, perr := json.parse_string(inputs_json, allocator = context.temp_allocator)
	given, object := parsed.(json.Object)
	if perr != nil || !object do return true // check_submission refuses it
	for d in definitions do if d.type == .File || d.type == .Secret {
		if d.required || d.name in given do return false
	}
	return true
}

@(private)
new_run :: proc(svc: ^Service, s: ^Scope, version_id: domain.App_Version_ID, commit: string) -> (run: domain.App_Run, err: domain.Domain_Error) {
	run = {
		run_id = domain.App_Run_ID(platform.generate_id(svc.ids, "apprun_")), app_id = s.app.app_id, env_id = s.env.env_id, owner_user_id = s.owner,
		status = .Preparing, desired = .Running, started_by = s.actor, created_at = platform.clock_now(svc.clock),
	}
	if version_id != "" {
		version: domain.App_Version
		version, err = s.repo.version_get(s.repo.ctx, s.owner, version_id)
		if err.code != .None do return
		if version.app_id != s.app.app_id do return {}, domain.domain_error(.Not_Found, domain.APP_NOT_FOUND_MESSAGE)
		run.source, run.version_id, run.commit_sha = .Published, version.version_id, version.commit_sha
		return run, {}
	}
	if s.env.name != .Dev do return {}, domain.domain_error(.Validation_Failed, "choose a version to run")
	run.source, run.commit_sha = .Dev, commit
	return run, {}
}

@(private)
check_secrets :: proc(s: ^Scope, run: domain.App_Run, p: ^Package) -> domain.Domain_Error {
	names, err := missing_secrets(s.repo, run, p)
	if err.code != .None || names == "" do return err
	refused := refuse(REASON_SECRET_MISSING, strings.concatenate({"no value for secret ", names}, context.temp_allocator))
	// The names, never a value, for a caller that asks the owner to set them (MCP apps.control).
	list := strings.split(names, ", ", context.temp_allocator)
	if details, merr := json.marshal(struct{secrets: []string}{list}, allocator = context.temp_allocator); merr == nil do refused.details_json = string(details)
	return refused
}

// run_scope is scope_open for the environment of a run.
@(private)
run_scope :: proc(svc: ^Service, auth: contracts.Auth_Context, action: Action, run_id: domain.App_Run_ID) -> (s: Scope, run: domain.App_Run, err: domain.Domain_Error) {
	uow, began, begin_err := iface.unit_of_work_begin(svc.factory)
	if !began do return {}, {}, begin_err
	run, err = uow.repos.apps.run_get(uow.repos.apps.ctx, domain.User_ID(auth.user_id), run_id)
	tx_end(&uow)
	if err.code != .None && err.code != .Not_Found do return
	// A missing run leaves no environment, and authorize answers for it.
	s, err = scope_open(svc, auth, action, run.env_id)
	return
}

// stop_run stops one run, the app's or a script's. Stopping what has ended is not an error.
stop_run :: proc(svc: ^Service, auth: contracts.Auth_Context, run_id: domain.App_Run_ID) -> domain.Domain_Error {
	context.allocator = context.temp_allocator
	s, run, err := run_scope(svc, auth, .Stop, run_id)
	if err.code != .None do return err
	defer scope_close(&s)
	if run.script == "" && domain.app_run_is_open(run) {
		if err = s.repo.env_set_desired(s.repo.ctx, s.owner, s.env.env_id, .Stopped, s.actor, platform.clock_now(svc.clock)); err.code != .None do return err
	}
	if err = s.repo.run_request_stop(s.repo.ctx, s.owner, run_id, s.actor); err.code != .None do return err
	if err = scope_commit(svc, &s); err.code != .None do return err
	nudge(svc, run_id)
	return {}
}

// put_run_input passes one sealed file part or secret of a script run to its bridge. The Hub cannot
// read it and keeps nothing of it.
put_run_input :: proc(svc: ^Service, auth: contracts.Auth_Context, run_id: domain.App_Run_ID, sealed: string) -> domain.Domain_Error {
	context.allocator = context.temp_allocator
	s, run, err := run_scope(svc, auth, .Run, run_id)
	if err.code != .None do return err
	scope_close(&s)
	if run.script == "" || !domain.app_run_is_open(run) || run.desired == .Stopped do return domain.domain_error(.Conflict, "this run takes no inputs")
	if len(sealed) > SEALED_INPUT_MAX_BYTES || !strings.has_prefix(sealed, "vault:") do return domain.domain_error(.Validation_Failed, "an input must be sealed and at most 1 MiB")
	err = svc.machine.input(svc.machine.ctx, run_target(s.app, run), run_id, sealed)
	if err.code == .None do nudge(svc, run_id)
	return err
}

// list_runs is the history of an environment, newest first.
list_runs :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, limit: int) -> ([]domain.App_Run, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s, err := scope_open(svc, auth, .View, env_id)
	if err.code != .None do return nil, err
	defer scope_close(&s)
	return s.repo.run_list(s.repo.ctx, s.owner, env_id, limit)
}

// get_run returns a run and its processes.
get_run :: proc(svc: ^Service, auth: contracts.Auth_Context, run_id: domain.App_Run_ID) -> (run: domain.App_Run, processes: []domain.App_Process, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, run, err = run_scope(svc, auth, .View, run_id)
	if err.code != .None do return
	defer scope_close(&s)
	processes, err = s.repo.process_list(s.repo.ctx, s.owner, run_id)
	return
}

// run_log_session is the session whose output shell_session_get_log reads for a process or script.
run_log_session :: proc(svc: ^Service, auth: contracts.Auth_Context, run_id: domain.App_Run_ID, process: string) -> (session_id: string, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s, run, scope_err := run_scope(svc, auth, .Logs, run_id)
	if scope_err.code != .None do return "", scope_err
	defer scope_close(&s)
	processes: []domain.App_Process
	processes, err = s.repo.process_list(s.repo.ctx, s.owner, run_id)
	name := process if process != "" else run.script
	if name == "" && len(processes) == 1 do name = processes[0].name
	if name == "" && len(processes) > 1 do return "", domain.domain_error(.Validation_Failed, "name the process whose output to read")
	for p in processes do if p.name == name && p.generation > 0 do return p.session_id, {}
	if err.code == .None do err = domain.domain_error(.Not_Found, "no output yet")
	return
}

@(private)
run_target :: proc(app: domain.App, run: domain.App_Run) -> shells.App_Target {
	return {owner_user_id = run.owner_user_id, bridge_id = run.bridge_id, app_id = run.app_id, env_id = run.env_id, project_id = app.project_id}
}
