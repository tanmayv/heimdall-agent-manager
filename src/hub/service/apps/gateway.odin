package apps

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// What the app gateway may open (docs/app-gateway.md). It only reads: opening an app never starts one.

Open_State :: enum {
	Stopped, // not wanted, never ran, or ended
	Failed,
	Starting,
	Degraded, // it should run, but its exposed process is not healthy or its machine is away
	Not_Exposed, // the app exposes no process, or several
	Open,
}

// Open_Target is where a request goes. Every field is stored state; nothing comes from a request.
Open_Target :: struct {
	env_id:     domain.App_Env_ID,
	run_id:     domain.App_Run_ID,
	process_id: domain.App_Process_ID,
	session_id: string,
	bridge_id:  domain.Bridge_ID,
	port:       int,
	generation: int,
}

// host_known says whether a label is an app of an owner who has apps on. It answers before sign-in.
host_known :: proc(svc: ^Service, label: string) -> bool {
	context.allocator = context.temp_allocator
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return false
	env, err := uow.repos.apps.env_by_label_unchecked(uow.repos.apps.ctx, label)
	tx_end(&uow)
	return err.code == .None && gateway_enabled(svc, env.owner_user_id)
}

@(private)
gateway_enabled :: proc(svc: ^Service, owner: domain.User_ID) -> bool {
	return svc.enabled != nil && svc.enabled(svc.enabled_ctx, owner)
}

// open_app is what a label leads to for a principal. target is set from Degraded on, as far as it is known.
open_app :: proc(svc: ^Service, auth: contracts.Auth_Context, label: string) -> (state: Open_State, target: Open_Target, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	if state, target, err = open_app_stored(svc, auth, label); err.code != .None do return .Stopped, {}, err
	if !gateway_enabled(svc, domain.User_ID(auth.user_id)) do return .Stopped, {}, domain.domain_error(.Not_Found, domain.APP_NOT_FOUND_MESSAGE)
	return
}

@(private = "file")
open_app_stored :: proc(svc: ^Service, auth: contracts.Auth_Context, label: string) -> (state: Open_State, target: Open_Target, err: domain.Domain_Error) {
	uow, began, begin_err := iface.unit_of_work_begin(svc.factory)
	if !began do return .Stopped, {}, begin_err
	defer tx_end(&uow)
	repo, owner := &uow.repos.apps, domain.User_ID(auth.user_id)
	env, env_err := repo.env_by_label_unchecked(repo.ctx, label)
	app: domain.App
	if env_err.code == .None do app, env_err = repo.get(repo.ctx, owner, env.app_id)
	if env_err.code != .None && env_err.code != .Not_Found do return .Stopped, {}, env_err
	// A missing or foreign row leaves an empty app.
	if _, err = app_authorize(auth, .Open, app); err.code != .None do return
	return open_state(repo, app, env)
}

// open_state is what an authorized viewer finds at an environment now.
@(private)
open_state :: proc(repo: ^iface.App_Repository, app: domain.App, env: domain.App_Env) -> (state: Open_State, target: Open_Target, err: domain.Domain_Error) {
	owner := app.owner_user_id
	run, run_err := repo.run_latest_app(repo.ctx, owner, env.env_id)
	if run_err.code == .Not_Found do return .Stopped, {}, {}
	if run_err.code != .None do return .Stopped, {}, run_err
	if run.status == .Failed do return .Failed, {}, {}
	if !domain.app_run_is_open(run) || run.desired != .Running do return .Stopped, {}, {}
	switch run.status {
	case .Preparing, .Starting: return .Starting, {}, {}
	case .Stopping, .Stopped, .Failed: return .Stopped, {}, {}
	case .Running, .Degraded:
	}

	reported, known := stored_package(repo, owner, app.app_id, run.commit_sha)
	if !known do return .Degraded, {}, {}
	exposed := exposed_process(&reported)
	if exposed == nil do return .Not_Exposed, {}, {}

	processes: []domain.App_Process
	processes, err = repo.process_list(repo.ctx, owner, run.run_id)
	if err.code != .None do return
	process: domain.App_Process
	for p in processes do if p.name == exposed.name do process = p
	target = {env.env_id, run.run_id, process.process_id, process.session_id, process.bridge_id, 0, process.generation}
	// settle names the process in reason_detail; without one the machine itself did not answer.
	machine_away := run.status == .Degraded && run.reason_detail == ""
	if machine_away || process.status != .Running || process.unhealthy_since != "" do return .Degraded, target, {}

	endpoints: []domain.App_Endpoint
	endpoints, err = repo.endpoint_list(repo.ctx, owner, run.run_id)
	if err.code != .None do return
	for e in endpoints {
		// The endpoint of an earlier start is not this one's.
		if e.process_id != process.process_id || e.generation != i64(process.generation) || e.protocol != .HTTP || e.state != .Ready do continue
		target.port = e.port
		return .Open, target, {}
	}
	return .Degraded, target, {}
}

// exposed_process is the only process of a package that may be opened, or nil when there is none or several.
@(private)
exposed_process :: proc(p: ^Package) -> (found: ^Package_Process) {
	for &process in p.processes {
		if !process.expose do continue
		if found != nil do return nil
		found = &process
	}
	return
}

// stream_may_stay says whether a stream opened to a target may go on. A moment of bad health ends no stream;
// a stop, a restart, another version, or a lost right to open the app does.
stream_may_stay :: proc(svc: ^Service, auth: contracts.Auth_Context, label: string, opened: Open_Target) -> bool {
	state, now, err := open_app(svc, auth, label)
	return err.code == .None && target_stays(state, now, opened)
}

@(private)
target_stays :: proc(state: Open_State, now, opened: Open_Target) -> bool {
	if state != .Open && state != .Degraded do return false
	return now.run_id == opened.run_id && now.process_id == opened.process_id && now.generation == opened.generation
}
