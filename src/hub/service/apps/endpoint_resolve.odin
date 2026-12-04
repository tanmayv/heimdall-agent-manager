package apps

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

Endpoint_Target :: struct {
	run_id: domain.App_Run_ID,
	bridge_id: domain.Bridge_ID,
	port: int,
	generation: i64,
	protocol: domain.App_Endpoint_Protocol,
	state: domain.App_Endpoint_State,
}

// The caller already holds a unit of work. Resolve and any related configuration
// checks can share that snapshot without opening a separate transaction.
endpoint_env :: proc(repo: ^iface.App_Repository, auth: contracts.Auth_Context, app_id: domain.App_ID, name: string) -> (env_id: domain.App_Env_ID, err: domain.Domain_Error) {
	owner := domain.User_ID(auth.user_id)
	app, get_err := repo.get(repo.ctx, owner, app_id)
	if get_err.code == .Not_Found do return "", domain.domain_error(.Not_Found, domain.APP_NOT_FOUND_MESSAGE)
	if get_err.code != .None do return "", get_err
	defer domain.app_destroy(&app)
	if _, err = app_authorize(auth, .Open, app); err.code != .None do return
	if app.deleting do return "", domain.domain_error(.Not_Found, domain.APP_NOT_FOUND_MESSAGE)
	envs, list_err := repo.env_list(repo.ctx, owner, app.app_id)
	if list_err.code != .None do return "", list_err
	defer domain.app_rows_destroy(envs, domain.app_env_destroy)
	for env in envs {
		if domain.APP_ENV_NAMES[env.name] == name do return domain.App_Env_ID(strings.clone(string(env.env_id), context.temp_allocator)), {}
	}
	return "", domain.domain_error(.Not_Found, "app environment not found")
}

// Resolve a named service only in the environment's current app run. This is
// an internal target, not the public app gateway and not cross-bridge stream
// authorization. A consumer must resolve anew for each connection.
endpoint_resolve :: proc(repo: ^iface.App_Repository, auth: contracts.Auth_Context, app_id: domain.App_ID, env_name, service: string) -> (Endpoint_Target, domain.Domain_Error) {
	env_id, err := endpoint_env(repo, auth, app_id, env_name)
	if err.code != .None do return {}, err
	owner := domain.User_ID(auth.user_id)
	not_ready := domain.domain_error(.Conflict, "app not running")
	run, run_err := repo.run_latest_app(repo.ctx, owner, env_id)
	if run_err.code == .Not_Found do return {}, not_ready
	if run_err.code != .None do return {}, run_err
	defer domain.app_run_destroy(&run)
	if run.desired != .Running || !domain.app_run_is_open(run) ||
		(run.status != .Starting && run.status != .Running && run.status != .Degraded) {
		return {}, not_ready
	}
	endpoints, endpoints_err := repo.endpoint_list(repo.ctx, owner, run.run_id)
	if endpoints_err.code != .None do return {}, endpoints_err
	defer domain.app_rows_destroy(endpoints, domain.app_endpoint_destroy)
	for e in endpoints {
		if e.service != service || e.state != .Ready || e.bridge_id == "" || e.port < 1 || e.port > 65535 do continue
		return {
			run_id = domain.App_Run_ID(strings.clone(string(run.run_id), context.temp_allocator)),
			bridge_id = domain.Bridge_ID(strings.clone(string(e.bridge_id), context.temp_allocator)),
			port = e.port, generation = e.generation, protocol = e.protocol, state = e.state,
		}, {}
	}
	return {}, not_ready
}
