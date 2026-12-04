package iface

import domain "odin_test:hub/domain"

// App_Repository stores Apps & Scripts. Every operation needs a unit of work and an owner;
// a row or parent of another owner answers Not_Found, exactly like a missing one. Callers
// decide access with service/apps app_authorize first: the owner argument is the app's owner.
//
// Reads return caller-owned rows (domain.*_destroy, domain.app_rows_destroy).
// There is deliberately no app, env or volume row delete. Volumes are only marked deleted.
App_Delete_Reference :: struct {
	app_id, slug, env, name: string,
}

App_Repository :: struct {
	delete_references: proc(ctx: rawptr, owner: domain.User_ID, id: domain.App_ID) -> ([]App_Delete_Reference, domain.Domain_Error),
	delete_runs: proc(ctx: rawptr, owner: domain.User_ID, id: domain.App_ID) -> ([]domain.App_Run, domain.Domain_Error),
	delete_app: proc(ctx: rawptr, owner: domain.User_ID, id: domain.App_ID, actor: domain.App_Actor, now: string) -> domain.Domain_Error,

	ctx: rawptr,

	// The project must belong to the same owner. A taken slug is Conflict.
	create:       proc(ctx: rawptr, app: domain.App) -> domain.Domain_Error,
	get:          proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID) -> (domain.App, domain.Domain_Error),
	get_by_slug:  proc(ctx: rawptr, owner: domain.User_ID, slug: string) -> (domain.App, domain.Domain_Error),
	// An empty project_id lists every app of the owner.
	list:         proc(ctx: rawptr, owner: domain.User_ID, project_id: domain.Project_ID) -> ([]domain.App, domain.Domain_Error),
	// Active apps of every owner with a granted prod environment, last looked at before a time, longest
	// ago first. For the update loop only.
	list_unchecked: proc(ctx: rawptr, before: string, limit: int) -> ([]domain.App, domain.Domain_Error),
	// Id, owner, project and created_at never change.
	update:       proc(ctx: rawptr, app: domain.App) -> domain.Domain_Error,

	env_create:   proc(ctx: rawptr, env: domain.App_Env) -> domain.Domain_Error,
	env_get:      proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> (domain.App_Env, domain.Domain_Error),
	// The environment with this url label, of any owner. For the app gateway only, which authorizes next.
	env_by_label_unchecked: proc(ctx: rawptr, url_label: string) -> (domain.App_Env, domain.Domain_Error),
	env_list:     proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID) -> ([]domain.App_Env, domain.Domain_Error),
	env_set_desired: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, desired: domain.App_Desired_State, by: domain.App_Actor, at: string) -> domain.Domain_Error,

	// The bridge must belong to the same owner.
	binding_set:    proc(ctx: rawptr, binding: domain.App_Binding) -> domain.Domain_Error,
	binding_list:   proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Binding, domain.Domain_Error),
	binding_remove: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, role: string) -> domain.Domain_Error,

	// A flag only; the grant is on the bridge. The bridge must belong to the same owner.
	grant_set:  proc(ctx: rawptr, flag: domain.App_Grant_Flag, granted: bool) -> domain.Domain_Error,
	grant_list: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Grant_Flag, domain.Domain_Error),

	// Assigns the next number of the app and returns it; the number field is ignored.
	version_create: proc(ctx: rawptr, version: domain.App_Version) -> (number: int, err: domain.Domain_Error),
	version_get:    proc(ctx: rawptr, owner: domain.User_ID, version_id: domain.App_Version_ID) -> (domain.App_Version, domain.Domain_Error),
	version_list:   proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID) -> ([]domain.App_Version, domain.Domain_Error),

	// A published run must match its version's commit; a dev run only runs in the dev env.
	run_create:     proc(ctx: rawptr, run: domain.App_Run) -> domain.Domain_Error,
	run_get:        proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> (domain.App_Run, domain.Domain_Error),
	// Newest first. limit <= 0 means 50.
	run_list:       proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, limit: int) -> ([]domain.App_Run, domain.Domain_Error),
	// Records the commit a bridge resolved for a dev run, once; a second call is Conflict.
	run_set_commit: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID, commit_sha: string, dirty: bool) -> domain.Domain_Error,
	// The newest run of the app itself; Not_Found when it never ran.
	run_latest_app: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> (domain.App_Run, domain.Domain_Error),
	// Every open run of every owner, oldest first. For the reconciler only: callers with a principal
	// use run_list.
	run_list_open:  proc(ctx: rawptr, limit: int) -> ([]domain.App_Run, domain.Domain_Error),
	// Records the durable intent to stop an open run; the first actor is kept. A finished run is left alone.
	run_request_stop: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID, by: domain.App_Actor) -> domain.Domain_Error,
	// Saves status, reason, exit_code, started_at and finished_at. Never the desired state.
	run_update:     proc(ctx: rawptr, run: domain.App_Run) -> domain.Domain_Error,
	// Deletes a finished run with its processes and endpoints; an open run is Conflict.
	run_delete:     proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> domain.Domain_Error,

	// The bridge must belong to the same owner.
	process_create: proc(ctx: rawptr, process: domain.App_Process) -> domain.Domain_Error,
	process_list:   proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> ([]domain.App_Process, domain.Domain_Error),
	// Saves status, restart_count, generation, unhealthy_since, exit_code, started_at and finished_at.
	// session_id is fixed when the process is created.
	process_update: proc(ctx: rawptr, process: domain.App_Process) -> domain.Domain_Error,

	// Replaces what a bridge reported about a commit.
	package_put: proc(ctx: rawptr, row: domain.App_Package) -> domain.Domain_Error,
	package_get: proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID, commit_sha: string) -> (domain.App_Package, domain.Domain_Error),

	// The run's service registry (docs/app-runs.md). endpoint_put records a Ready endpoint on its
	// process's bridge. An older generation, or the same generation with a different address while
	// Ready, is Conflict. Service is the process name. Every change raises the run's registry revision.
	endpoint_put:    proc(ctx: rawptr, endpoint: domain.App_Endpoint) -> domain.Domain_Error,
	// Marks a process's endpoint Gone as of `generation`. An older generation is Conflict; a process
	// that never had an endpoint, or one already Gone at that generation, is left alone.
	endpoint_gone:   proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID, process_id: domain.App_Process_ID, generation: i64, at: string) -> domain.Domain_Error,
	endpoint_list:   proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> ([]domain.App_Endpoint, domain.Domain_Error),
	// The run's registry revision: it rises with every endpoint change, so a bridge can tell an older snapshot.
	registry_revision: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> (i64, domain.Domain_Error),

	// The bridge must belong to the same owner and never changes afterwards.
	volume_create:    proc(ctx: rawptr, volume: domain.App_Volume) -> domain.Domain_Error,
	volume_list:      proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Volume, domain.Domain_Error),
	// Deleted is final.
	volume_set_state: proc(ctx: rawptr, owner: domain.User_ID, volume_id: domain.App_Volume_ID, state: domain.App_Volume_State, at: string) -> domain.Domain_Error,

	// Secret links, of the prod environment only.
	link_create:  proc(ctx: rawptr, link: domain.App_Link) -> domain.Domain_Error,
	// The link with this token hash, of any owner and in any state. For the app gateway only.
	link_by_hash_unchecked: proc(ctx: rawptr, token_hash: string) -> (domain.App_Link, domain.Domain_Error),
	// Newest first. An empty env_id lists the owner's links that are not revoked, of every app.
	link_list:    proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Link, domain.Domain_Error),
	// changed is false for a link that is missing, foreign or revoked already.
	link_revoke:  proc(ctx: rawptr, owner: domain.User_ID, link_id: domain.App_Link_ID, at: string) -> (changed: bool, err: domain.Domain_Error),
	link_opened:  proc(ctx: rawptr, owner: domain.User_ID, link_id: domain.App_Link_ID, at: string) -> domain.Domain_Error,
	// Keeps the newest visits of a link and every other entry.
	link_event_add:  proc(ctx: rawptr, event: domain.App_Link_Event) -> domain.Domain_Error,
	link_event_list: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, limit: int) -> ([]domain.App_Link_Event, domain.Domain_Error),
	// Sets, replaces or removes (sealed = "") the secret of that environment and name, as its next
	// version. secret_id is used only the first time; version and created_at are ignored after it. A source must
	// belong to the same owner.
	secret_put:     proc(ctx: rawptr, secret: domain.App_Secret) -> domain.Domain_Error,
	secret_get:     proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, name: string) -> (domain.App_Secret, domain.Domain_Error),
	secret_by_id:   proc(ctx: rawptr, owner: domain.User_ID, secret_id: domain.App_Secret_ID) -> (domain.App_Secret, domain.Domain_Error),
	// Removed secrets are listed too.
	secret_list:    proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Secret, domain.Domain_Error),
	// Recording the same version again changes nothing.
	run_secret_add:  proc(ctx: rawptr, row: domain.App_Run_Secret) -> domain.Domain_Error,
	run_secret_list: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> ([]domain.App_Run_Secret, domain.Domain_Error),
}
