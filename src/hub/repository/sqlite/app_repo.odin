package sqlite

import "core:c"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

App_Repo_SQLite :: struct {
	conn: ^Conn,
}

new_app_repository :: proc(impl: ^App_Repo_SQLite, conn: ^Conn) -> iface.App_Repository {
	impl.conn = conn
	return {
		ctx = impl,
		delete_references = app_delete_references, delete_runs = app_delete_runs, delete_app = app_delete_rows,
		create = app_create, get = app_get, get_by_slug = app_get_by_slug, list = app_list, list_unchecked = app_list_unchecked, update = app_update,
		env_create = app_env_create, env_get = app_env_get, env_by_label_unchecked = app_env_by_label_unchecked, env_list = app_env_list, env_set_desired = app_env_set_desired,
		binding_set = app_binding_set, binding_list = app_binding_list, binding_remove = app_binding_remove,
		grant_set = app_grant_set, grant_list = app_grant_list,
		version_create = app_version_create, version_get = app_version_get, version_list = app_version_list,
		run_create = app_run_create, run_get = app_run_get, run_list = app_run_list,
		run_list_open = app_run_list_open, run_latest_app = app_run_latest_app, run_request_stop = app_run_request_stop,
		run_set_commit = app_run_set_commit, run_update = app_run_update, run_delete = app_run_delete,
		process_create = app_process_create, process_list = app_process_list, process_update = app_process_update,
		package_put = app_package_put, package_get = app_package_get,
		endpoint_put = app_endpoint_put, endpoint_gone = app_endpoint_gone, endpoint_list = app_endpoint_list, registry_revision = app_registry_revision,
		volume_create = app_volume_create, volume_list = app_volume_list, volume_set_state = app_volume_set_state,
		link_create = app_link_create, link_by_hash_unchecked = app_link_by_hash_unchecked, link_list = app_link_list,
		link_revoke = app_link_revoke, link_opened = app_link_opened, link_event_add = app_link_event_add, link_event_list = app_link_event_list,
		secret_put = app_secret_put, secret_get = app_secret_get, secret_by_id = app_secret_by_id, secret_list = app_secret_list,
		run_secret_add = app_run_secret_add, run_secret_list = app_run_secret_list,
	}
}

APP_RUN_LIST_DEFAULT :: 50

// App_Arg is one bound value; Maybe(int) binds NULL when unset.
App_Arg :: union {
	string,
	bool,
	i64,
	Maybe(int),
}

app_prepare :: proc(ctx: rawptr, query: cstring, args: []App_Arg) -> (sqlite3_stmt, domain.Domain_Error) {
	impl := (^App_Repo_SQLite)(ctx)
	if impl == nil || impl.conn == nil || impl.conn.db == nil || !outbox_uow_owns(impl.conn) {
		return nil, domain.domain_error(.Internal_Error, "app repository requires a unit of work")
	}
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK {
		return nil, domain.domain_error(.Internal_Error, "failed to prepare app query")
	}
	for arg, i in args {
		index := i + 1
		switch v in arg {
		case string: bind_text(stmt, index, v)
		case bool: sqlite3_bind_int(stmt, c.int(index), 1 if v else 0)
		case i64: sqlite3_bind_int64(stmt, c.int(index), v)
		case Maybe(int):
			if n, set := v.?; set do sqlite3_bind_int64(stmt, c.int(index), i64(n))
			else do sqlite3_bind_null(stmt, c.int(index))
		}
	}
	return stmt, {}
}

// app_exec runs one write; a broken constraint is Conflict.
app_exec :: proc(ctx: rawptr, query: cstring, args: ..App_Arg) -> (changes: int, err: domain.Domain_Error) {
	stmt: sqlite3_stmt
	stmt, err = app_prepare(ctx, query, args)
	if err.code != .None do return
	defer sqlite3_finalize(stmt)
	rc: c.int
	rc, changes = step_changes((^App_Repo_SQLite)(ctx).conn.db, stmt)
	if rc & 0xff == SQLITE_CONSTRAINT do return 0, domain.domain_error(.Conflict, "app record conflicts with an existing one")
	if rc != SQLITE_DONE do return 0, domain.domain_error(.Internal_Error, "could not write app record")
	return
}

// app_exec_one is app_exec for a write that must hit a row.
app_exec_one :: proc(ctx: rawptr, query: cstring, args: ..App_Arg) -> domain.Domain_Error {
	changes, err := app_exec(ctx, query, ..args)
	if err.code == .None && changes == 0 do return app_missing()
	return err
}

// app_require answers Not_Found unless the query yields a row. The unit of work serialises
// every writer, so the answer holds until commit.
app_require :: proc(ctx: rawptr, query: cstring, args: ..App_Arg) -> domain.Domain_Error {
	stmt, err := app_prepare(ctx, query, args)
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_ROW: return {}
	case SQLITE_DONE: return app_missing()
	}
	return domain.domain_error(.Internal_Error, "could not read app record")
}

app_missing :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Not_Found, domain.APP_NOT_FOUND_MESSAGE)
}

app_invalid :: proc(message: string) -> domain.Domain_Error {
	return domain.domain_error(.Validation_Failed, message)
}

app_require_app :: proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID) -> domain.Domain_Error {
	return app_require(ctx, "SELECT 1 FROM apps WHERE app_id=? AND owner_user_id=?;", string(app_id), string(owner))
}

app_require_env :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> domain.Domain_Error {
	return app_require(ctx, "SELECT 1 FROM app_envs WHERE env_id=? AND owner_user_id=?;", string(env_id), string(owner))
}

app_require_run :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> domain.Domain_Error {
	return app_require(ctx, "SELECT 1 FROM app_runs WHERE run_id=? AND owner_user_id=?;", string(run_id), string(owner))
}

app_require_bridge :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: domain.Bridge_ID) -> domain.Domain_Error {
	return app_require(ctx, "SELECT 1 FROM bridges WHERE bridge_id=? AND owner_user_id=?;", string(bridge_id), string(owner))
}

// app_query_all maps every row; a stored name the domain does not know is an internal error.
app_query_all :: proc(
	ctx: rawptr,
	query: cstring,
	read: proc(stmt: sqlite3_stmt) -> ($T, bool),
	destroy: proc(row: ^T),
	args: ..App_Arg,
) -> ([]T, domain.Domain_Error) {
	stmt, err := app_prepare(ctx, query, args)
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	rows := make([dynamic]T)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do return rows[:], {}
		known := false
		if rc == SQLITE_ROW {
			row: T
			row, known = read(stmt)
			append(&rows, row)
		}
		if !known {
			domain.app_rows_destroy(rows[:], destroy)
			return nil, domain.domain_error(.Internal_Error, "could not read app records")
		}
	}
}

app_query_one :: proc(
	ctx: rawptr,
	query: cstring,
	read: proc(stmt: sqlite3_stmt) -> ($T, bool),
	destroy: proc(row: ^T),
	args: ..App_Arg,
) -> (T, domain.Domain_Error) {
	rows, err := app_query_all(ctx, query, read, destroy, ..args)
	if err.code != .None do return {}, err
	defer delete(rows)
	if len(rows) == 0 do return {}, app_missing()
	for &extra in rows[1:] do destroy(&extra)
	return rows[0], {}
}

app_column_int :: proc(stmt: sqlite3_stmt, index: int) -> int {
	return int(sqlite3_column_int64(stmt, c.int(index)))
}

// app_column_exit reads an exit code from two columns: "exit_code IS NOT NULL", exit_code.
app_column_exit :: proc(stmt: sqlite3_stmt, index: int) -> Maybe(int) {
	if app_column_int(stmt, index) == 0 do return nil
	return app_column_int(stmt, index + 1)
}

// ── Apps ──

APP_COLUMNS :: "app_id,owner_user_id,project_id,slug,name,description,state,manifest_path,release_kind,release_ref,created_at,updated_at,newest_version_id,checked_at,check_error,deleting"

app_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App, ok: bool) {
	row = {
		app_id = domain.App_ID(column_text(stmt, 0)), owner_user_id = domain.User_ID(column_text(stmt, 1)),
		project_id = domain.Project_ID(column_text(stmt, 2)), slug = column_text(stmt, 3), name = column_text(stmt, 4),
		description = column_text(stmt, 5), manifest_path = column_text(stmt, 7), release_ref = column_text(stmt, 9),
		created_at = column_text(stmt, 10), updated_at = column_text(stmt, 11),
		newest_version_id = domain.App_Version_ID(column_text(stmt, 12)), checked_at = column_text(stmt, 13), check_error = column_text(stmt, 14),
		deleting = app_column_int(stmt, 15) != 0,
	}
	row.state = domain.app_enum_parse(domain.APP_STATE_NAMES, column_text_unowned(stmt, 6)) or_return
	row.release_kind = domain.app_enum_parse(domain.APP_RELEASE_KIND_NAMES, column_text_unowned(stmt, 8)) or_return
	return row, true
}

app_create :: proc(ctx: rawptr, app: domain.App) -> domain.Domain_Error {
	if err := domain.validate_app(app); err.code != .None do return err
	if err := app_require(ctx, "SELECT 1 FROM projects WHERE project_id=? AND owner_user_id=?;", string(app.project_id), string(app.owner_user_id)); err.code != .None do return err
	_, err := app_exec(ctx,
		"INSERT INTO apps(" + APP_COLUMNS + ") VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);",
		string(app.app_id), string(app.owner_user_id), string(app.project_id), app.slug, app.name, app.description,
		domain.APP_STATE_NAMES[app.state], app.manifest_path,
		domain.APP_RELEASE_KIND_NAMES[app.release_kind], app.release_ref, app.created_at, app.updated_at,
		string(app.newest_version_id), app.checked_at, app.check_error, app.deleting)
	return err
}

app_get :: proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID) -> (domain.App, domain.Domain_Error) {
	return app_query_one(ctx, "SELECT " + APP_COLUMNS + " FROM apps WHERE app_id=? AND owner_user_id=?;",
		app_read, domain.app_destroy, string(app_id), string(owner))
}

app_get_by_slug :: proc(ctx: rawptr, owner: domain.User_ID, slug: string) -> (domain.App, domain.Domain_Error) {
	return app_query_one(ctx, "SELECT " + APP_COLUMNS + " FROM apps WHERE owner_user_id=? AND slug=?;",
		app_read, domain.app_destroy, string(owner), slug)
}

app_list :: proc(ctx: rawptr, owner: domain.User_ID, project_id: domain.Project_ID) -> ([]domain.App, domain.Domain_Error) {
	if project_id == "" {
		return app_query_all(ctx, "SELECT " + APP_COLUMNS + " FROM apps WHERE owner_user_id=? ORDER BY slug;",
			app_read, domain.app_destroy, string(owner))
	}
	if err := app_require(ctx, "SELECT 1 FROM projects WHERE project_id=? AND owner_user_id=?;", string(project_id), string(owner)); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT " + APP_COLUMNS + " FROM apps WHERE owner_user_id=? AND project_id=? ORDER BY slug;",
		app_read, domain.app_destroy, string(owner), string(project_id))
}

app_update :: proc(ctx: rawptr, app: domain.App) -> domain.Domain_Error {
	if err := domain.validate_app(app); err.code != .None do return err
	return app_exec_one(ctx,
		"UPDATE apps SET slug=?,name=?,description=?,state=?,manifest_path=?,release_kind=?,release_ref=?,updated_at=?,newest_version_id=?,checked_at=?,check_error=?,deleting=? WHERE app_id=? AND owner_user_id=?;",
		app.slug, app.name, app.description, domain.APP_STATE_NAMES[app.state], app.manifest_path,
		domain.APP_RELEASE_KIND_NAMES[app.release_kind], app.release_ref, app.updated_at,
		string(app.newest_version_id), app.checked_at, app.check_error, app.deleting, string(app.app_id), string(app.owner_user_id))
}

app_list_unchecked :: proc(ctx: rawptr, before: string, limit: int) -> ([]domain.App, domain.Domain_Error) {
	return app_query_all(ctx, "SELECT " + APP_COLUMNS + " FROM apps WHERE state='active' AND checked_at<? AND EXISTS (SELECT 1 FROM app_envs e JOIN app_grants g ON g.env_id=e.env_id WHERE e.app_id=apps.app_id AND e.name='prod') ORDER BY checked_at,app_id LIMIT ?;",
		app_read, domain.app_destroy, before, i64(limit))
}

// ── Environments ──

APP_ENV_COLUMNS :: "env_id,app_id,owner_user_id,name,url_label,desired_state,desired_changed_by_kind,desired_changed_by_id,desired_changed_at,created_at"

app_env_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Env, ok: bool) {
	row = {
		env_id = domain.App_Env_ID(column_text(stmt, 0)), app_id = domain.App_ID(column_text(stmt, 1)),
		owner_user_id = domain.User_ID(column_text(stmt, 2)), url_label = column_text(stmt, 4),
		desired_changed_at = column_text(stmt, 8), created_at = column_text(stmt, 9),
	}
	row.desired_changed_by.id = column_text(stmt, 7)
	row.name = domain.app_enum_parse(domain.APP_ENV_NAMES, column_text_unowned(stmt, 3)) or_return
	row.desired_state = domain.app_enum_parse(domain.APP_DESIRED_STATE_NAMES, column_text_unowned(stmt, 5)) or_return
	row.desired_changed_by.kind = domain.app_enum_parse(domain.APP_ACTOR_KIND_NAMES, column_text_unowned(stmt, 6)) or_return
	return row, true
}

app_env_create :: proc(ctx: rawptr, env: domain.App_Env) -> domain.Domain_Error {
	if env.env_id == "" do return app_invalid("app environment id is required")
	if !domain.app_slug_valid(env.url_label) do return app_invalid("app url label must be 1-63 characters of a-z, 0-9 and inner dashes")
	if !domain.app_actor_valid(env.desired_changed_by) do return app_invalid("a desired state needs the acting principal")
	if err := app_require_app(ctx, env.owner_user_id, env.app_id); err.code != .None do return err
	_, err := app_exec(ctx,
		"INSERT INTO app_envs(" + APP_ENV_COLUMNS + ") VALUES(?,?,?,?,?,?,?,?,?,?);",
		string(env.env_id), string(env.app_id), string(env.owner_user_id), domain.APP_ENV_NAMES[env.name], env.url_label,
		domain.APP_DESIRED_STATE_NAMES[env.desired_state], domain.APP_ACTOR_KIND_NAMES[env.desired_changed_by.kind],
		env.desired_changed_by.id, env.desired_changed_at, env.created_at)
	return err
}

app_env_get :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> (domain.App_Env, domain.Domain_Error) {
	return app_query_one(ctx, "SELECT " + APP_ENV_COLUMNS + " FROM app_envs WHERE env_id=? AND owner_user_id=?;",
		app_env_read, domain.app_env_destroy, string(env_id), string(owner))
}

app_env_by_label_unchecked :: proc(ctx: rawptr, url_label: string) -> (domain.App_Env, domain.Domain_Error) {
	return app_query_one(ctx, "SELECT " + APP_ENV_COLUMNS + " FROM app_envs WHERE url_label=?;", app_env_read, domain.app_env_destroy, url_label)
}

app_env_list :: proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID) -> ([]domain.App_Env, domain.Domain_Error) {
	if err := app_require_app(ctx, owner, app_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT " + APP_ENV_COLUMNS + " FROM app_envs WHERE app_id=? AND owner_user_id=? ORDER BY name DESC;",
		app_env_read, domain.app_env_destroy, string(app_id), string(owner))
}

app_env_set_desired :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, desired: domain.App_Desired_State, by: domain.App_Actor, at: string) -> domain.Domain_Error {
	if !domain.app_actor_valid(by) do return app_invalid("a desired state needs the acting principal")
	return app_exec_one(ctx,
		"UPDATE app_envs SET desired_state=?,desired_changed_by_kind=?,desired_changed_by_id=?,desired_changed_at=? WHERE env_id=? AND owner_user_id=?;",
		domain.APP_DESIRED_STATE_NAMES[desired], domain.APP_ACTOR_KIND_NAMES[by.kind], by.id, at, string(env_id), string(owner))
}

// ── Bindings ──

app_binding_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Binding, ok: bool) {
	return {
		env_id = domain.App_Env_ID(column_text(stmt, 0)), owner_user_id = domain.User_ID(column_text(stmt, 1)),
		role = column_text(stmt, 2), bridge_id = domain.Bridge_ID(column_text(stmt, 3)), updated_at = column_text(stmt, 4),
	}, true
}

app_binding_set :: proc(ctx: rawptr, binding: domain.App_Binding) -> domain.Domain_Error {
	if !domain.app_name_valid(binding.role) do return app_invalid("app binding role is invalid")
	if err := app_require_env(ctx, binding.owner_user_id, binding.env_id); err.code != .None do return err
	if err := app_require_bridge(ctx, binding.owner_user_id, binding.bridge_id); err.code != .None do return err
	_, err := app_exec(ctx,
		"INSERT INTO app_bindings(env_id,owner_user_id,role,bridge_id,updated_at) VALUES(?,?,?,?,?) ON CONFLICT(env_id,role) DO UPDATE SET bridge_id=excluded.bridge_id,updated_at=excluded.updated_at;",
		string(binding.env_id), string(binding.owner_user_id), binding.role, string(binding.bridge_id), binding.updated_at)
	return err
}

app_binding_list :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Binding, domain.Domain_Error) {
	if err := app_require_env(ctx, owner, env_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT env_id,owner_user_id,role,bridge_id,updated_at FROM app_bindings WHERE env_id=? AND owner_user_id=? ORDER BY role;",
		app_binding_read, domain.app_binding_destroy, string(env_id), string(owner))
}

app_binding_remove :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, role: string) -> domain.Domain_Error {
	return app_exec_one(ctx, "DELETE FROM app_bindings WHERE env_id=? AND owner_user_id=? AND role=?;", string(env_id), string(owner), role)
}

// ── Grant flags ──

app_grant_flag_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Grant_Flag, ok: bool) {
	return {
		env_id = domain.App_Env_ID(column_text(stmt, 0)), bridge_id = domain.Bridge_ID(column_text(stmt, 1)),
		owner_user_id = domain.User_ID(column_text(stmt, 2)), updated_at = column_text(stmt, 3),
	}, true
}

app_grant_set :: proc(ctx: rawptr, flag: domain.App_Grant_Flag, granted: bool) -> domain.Domain_Error {
	if err := app_require_env(ctx, flag.owner_user_id, flag.env_id); err.code != .None do return err
	if err := app_require_bridge(ctx, flag.owner_user_id, flag.bridge_id); err.code != .None {
		if granted || err.code != .Not_Found do return err
		// The enrollment may be gone while its grant flag remains. The caller can
		// forget a flag belonging to its own environment, never add a new one here.
		if existing := app_require(ctx, "SELECT 1 FROM app_grants WHERE env_id=? AND bridge_id=? AND owner_user_id=?;",
			string(flag.env_id), string(flag.bridge_id), string(flag.owner_user_id)); existing.code != .None do return existing
	}
	err: domain.Domain_Error
	if granted {
		_, err = app_exec(ctx,
			"INSERT INTO app_grants(env_id,bridge_id,owner_user_id,updated_at) VALUES(?,?,?,?) ON CONFLICT(env_id,bridge_id) DO UPDATE SET updated_at=excluded.updated_at;",
			string(flag.env_id), string(flag.bridge_id), string(flag.owner_user_id), flag.updated_at)
	} else {
		_, err = app_exec(ctx, "DELETE FROM app_grants WHERE env_id=? AND bridge_id=? AND owner_user_id=?;", string(flag.env_id), string(flag.bridge_id), string(flag.owner_user_id))
	}
	return err
}

app_grant_list :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Grant_Flag, domain.Domain_Error) {
	if err := app_require_env(ctx, owner, env_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT env_id,bridge_id,owner_user_id,updated_at FROM app_grants WHERE env_id=? AND owner_user_id=? ORDER BY bridge_id;",
		app_grant_flag_read, domain.app_grant_flag_destroy, string(env_id), string(owner))
}

// ── Versions ──

APP_VERSION_COLUMNS :: "version_id,app_id,owner_user_id,number,source_ref,commit_sha,manifest_hash,created_at"

app_version_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Version, ok: bool) {
	return {
		version_id = domain.App_Version_ID(column_text(stmt, 0)), app_id = domain.App_ID(column_text(stmt, 1)),
		owner_user_id = domain.User_ID(column_text(stmt, 2)), number = app_column_int(stmt, 3), source_ref = column_text(stmt, 4),
		commit_sha = column_text(stmt, 5), manifest_hash = column_text(stmt, 6), created_at = column_text(stmt, 7),
	}, true
}

app_version_create :: proc(ctx: rawptr, version: domain.App_Version) -> (number: int, err: domain.Domain_Error) {
	if err = domain.validate_app_version(version); err.code != .None do return
	if err = app_require_app(ctx, version.owner_user_id, version.app_id); err.code != .None do return
	if _, err = app_exec(ctx,
		"INSERT INTO app_versions(" + APP_VERSION_COLUMNS + ") SELECT ?,?,?,COALESCE(MAX(number),0)+1,?,?,?,? FROM app_versions WHERE app_id=?;",
		string(version.version_id), string(version.app_id), string(version.owner_user_id), version.source_ref,
		version.commit_sha, version.manifest_hash, version.created_at, string(version.app_id)); err.code != .None do return
	saved: domain.App_Version
	saved, err = app_version_get(ctx, version.owner_user_id, version.version_id)
	defer domain.app_version_destroy(&saved)
	return saved.number, err
}

app_version_get :: proc(ctx: rawptr, owner: domain.User_ID, version_id: domain.App_Version_ID) -> (domain.App_Version, domain.Domain_Error) {
	return app_query_one(ctx, "SELECT " + APP_VERSION_COLUMNS + " FROM app_versions WHERE version_id=? AND owner_user_id=?;",
		app_version_read, domain.app_version_destroy, string(version_id), string(owner))
}

app_version_list :: proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID) -> ([]domain.App_Version, domain.Domain_Error) {
	if err := app_require_app(ctx, owner, app_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT " + APP_VERSION_COLUMNS + " FROM app_versions WHERE app_id=? AND owner_user_id=? ORDER BY number DESC;",
		app_version_read, domain.app_version_destroy, string(app_id), string(owner))
}

// ── Runs ──

APP_RUN_COLUMNS :: "run_id,app_id,env_id,owner_user_id,version_id,source,commit_sha,dirty,status,inputs_json,started_by_kind,started_by_id,created_at,started_at,finished_at,script,desired,stopped_by_kind,stopped_by_id,bridge_id,reason,reason_detail"
APP_RUN_SELECT :: "SELECT " + APP_RUN_COLUMNS + ",exit_code IS NOT NULL,exit_code FROM app_runs "

app_run_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Run, ok: bool) {
	row = {
		run_id = domain.App_Run_ID(column_text(stmt, 0)), app_id = domain.App_ID(column_text(stmt, 1)),
		env_id = domain.App_Env_ID(column_text(stmt, 2)), owner_user_id = domain.User_ID(column_text(stmt, 3)),
		version_id = domain.App_Version_ID(column_text(stmt, 4)), commit_sha = column_text(stmt, 6),
		dirty = app_column_int(stmt, 7) != 0, inputs_json = column_text(stmt, 9),
		created_at = column_text(stmt, 12), started_at = column_text(stmt, 13), finished_at = column_text(stmt, 14),
		script = column_text(stmt, 15), bridge_id = domain.Bridge_ID(column_text(stmt, 19)),
		reason = column_text(stmt, 20), reason_detail = column_text(stmt, 21), exit_code = app_column_exit(stmt, 22),
	}
	row.started_by.id, row.stopped_by.id = column_text(stmt, 11), column_text(stmt, 18)
	row.desired = domain.app_enum_parse(domain.APP_DESIRED_STATE_NAMES, column_text_unowned(stmt, 16)) or_return
	if row.stopped_by.id != "" do row.stopped_by.kind = domain.app_enum_parse(domain.APP_ACTOR_KIND_NAMES, column_text_unowned(stmt, 17)) or_return
	row.source = domain.app_enum_parse(domain.APP_RUN_SOURCE_NAMES, column_text_unowned(stmt, 5)) or_return
	row.status = domain.app_enum_parse(domain.APP_RUN_STATUS_NAMES, column_text_unowned(stmt, 8)) or_return
	row.started_by.kind = domain.app_enum_parse(domain.APP_ACTOR_KIND_NAMES, column_text_unowned(stmt, 10)) or_return
	return row, true
}

app_run_create :: proc(ctx: rawptr, run: domain.App_Run) -> domain.Domain_Error {
	if err := domain.validate_app_run(run); err.code != .None do return err
	env, env_err := app_env_get(ctx, run.owner_user_id, run.env_id)
	if env_err.code != .None do return env_err
	defer domain.app_env_destroy(&env)
	if env.app_id != run.app_id do return app_missing()
	if run.source == .Dev && env.name != .Dev do return app_invalid("a dev run needs the dev environment")
	if run.source == .Published {
		version, err := app_version_get(ctx, run.owner_user_id, run.version_id)
		if err.code != .None do return err
		defer domain.app_version_destroy(&version)
		if version.app_id != run.app_id do return app_missing()
		if version.commit_sha != run.commit_sha do return app_invalid("a published run must use its version's commit")
	}
	inputs := run.inputs_json if run.inputs_json != "" else "{}"
	strict := app_require(ctx, "SELECT 1 WHERE json_valid(?);", inputs)
	if strict.code == .Not_Found do return app_invalid("app run inputs must be a JSON object of at most 64 KiB")
	if strict.code != .None do return strict
	_, err := app_exec(ctx,
		"INSERT INTO app_runs(" + APP_RUN_COLUMNS + ",exit_code) VALUES(?,?,?,?,NULLIF(?,''),?,?,?,?,?,?,?,?,?,?,?,'running','','',?,?,?,?);",
		string(run.run_id), string(run.app_id), string(run.env_id), string(run.owner_user_id), string(run.version_id),
		domain.APP_RUN_SOURCE_NAMES[run.source], run.commit_sha, run.dirty, domain.APP_RUN_STATUS_NAMES[run.status], inputs,
		domain.APP_ACTOR_KIND_NAMES[run.started_by.kind], run.started_by.id, run.created_at, run.started_at, run.finished_at, run.script,
		string(run.bridge_id), run.reason, run.reason_detail, run.exit_code)
	return err
}

app_run_get :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> (domain.App_Run, domain.Domain_Error) {
	return app_query_one(ctx, APP_RUN_SELECT + "WHERE run_id=? AND owner_user_id=?;",
		app_run_read, domain.app_run_destroy, string(run_id), string(owner))
}

app_run_list :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, limit: int) -> ([]domain.App_Run, domain.Domain_Error) {
	if err := app_require_env(ctx, owner, env_id); err.code != .None do return nil, err
	return app_query_all(ctx, APP_RUN_SELECT + "WHERE env_id=? AND owner_user_id=? ORDER BY created_at DESC,run_id DESC LIMIT ?;",
		app_run_read, domain.app_run_destroy, string(env_id), string(owner), i64(limit if limit > 0 else APP_RUN_LIST_DEFAULT))
}

app_run_latest_app :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> (domain.App_Run, domain.Domain_Error) {
	return app_query_one(ctx, APP_RUN_SELECT + "WHERE env_id=? AND owner_user_id=? AND script='' ORDER BY created_at DESC,run_id DESC LIMIT 1;",
		app_run_read, domain.app_run_destroy, string(env_id), string(owner))
}

app_run_list_open :: proc(ctx: rawptr, limit: int) -> ([]domain.App_Run, domain.Domain_Error) {
	return app_query_all(ctx, APP_RUN_SELECT + "WHERE finished_at='' ORDER BY created_at,run_id LIMIT ?;",
		app_run_read, domain.app_run_destroy, i64(limit))
}

app_run_request_stop :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID, by: domain.App_Actor) -> domain.Domain_Error {
	if !domain.app_actor_valid(by) do return app_invalid("stopping a run needs the acting principal")
	if err := app_require_run(ctx, owner, run_id); err.code != .None do return err
	_, err := app_exec(ctx,
		"UPDATE app_runs SET desired='stopped',stopped_by_kind=?,stopped_by_id=? WHERE run_id=? AND owner_user_id=? AND desired='running' AND finished_at='';",
		domain.APP_ACTOR_KIND_NAMES[by.kind], by.id, string(run_id), string(owner))
	return err
}

app_run_set_commit :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID, commit_sha: string, dirty: bool) -> domain.Domain_Error {
	if !domain.app_commit_valid(commit_sha) do return app_invalid("app run commit must be a full commit id")
	if err := app_require_run(ctx, owner, run_id); err.code != .None do return err
	changes, err := app_exec(ctx,
		"UPDATE app_runs SET commit_sha=?,dirty=? WHERE run_id=? AND owner_user_id=? AND source='dev' AND commit_sha='';",
		commit_sha, dirty, string(run_id), string(owner))
	if err.code == .None && changes == 0 do return domain.domain_error(.Conflict, "the app run already has a commit")
	return err
}

app_run_update :: proc(ctx: rawptr, run: domain.App_Run) -> domain.Domain_Error {
	return app_exec_one(ctx,
		"UPDATE app_runs SET status=?,reason=?,reason_detail=?,exit_code=?,started_at=?,finished_at=? WHERE run_id=? AND owner_user_id=?;",
		domain.APP_RUN_STATUS_NAMES[run.status], run.reason, run.reason_detail, run.exit_code, run.started_at, run.finished_at,
		string(run.run_id), string(run.owner_user_id))
}

app_run_delete :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> domain.Domain_Error {
	run, err := app_run_get(ctx, owner, run_id)
	if err.code != .None do return err
	defer domain.app_run_destroy(&run)
	if domain.app_run_is_open(run) do return domain.domain_error(.Conflict, "the app run has not finished")
	return app_exec_one(ctx, "DELETE FROM app_runs WHERE run_id=? AND owner_user_id=?;", string(run_id), string(owner))
}

// ── Processes ──

APP_PROCESS_COLUMNS :: "process_id,run_id,owner_user_id,name,role,bridge_id,session_id,status,restart_count,started_at,finished_at,generation,unhealthy_since"

app_process_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Process, ok: bool) {
	row = {
		process_id = domain.App_Process_ID(column_text(stmt, 0)), run_id = domain.App_Run_ID(column_text(stmt, 1)),
		owner_user_id = domain.User_ID(column_text(stmt, 2)), name = column_text(stmt, 3), role = column_text(stmt, 4),
		bridge_id = domain.Bridge_ID(column_text(stmt, 5)), session_id = column_text(stmt, 6),
		restart_count = app_column_int(stmt, 8), started_at = column_text(stmt, 9), finished_at = column_text(stmt, 10),
		generation = app_column_int(stmt, 11), unhealthy_since = column_text(stmt, 12), exit_code = app_column_exit(stmt, 13),
	}
	row.status = domain.app_enum_parse(domain.APP_PROCESS_STATUS_NAMES, column_text_unowned(stmt, 7)) or_return
	return row, true
}

app_process_create :: proc(ctx: rawptr, process: domain.App_Process) -> domain.Domain_Error {
	if process.process_id == "" || !domain.app_name_valid(process.name) do return app_invalid("app process id and name are required")
	if err := app_require_run(ctx, process.owner_user_id, process.run_id); err.code != .None do return err
	if err := app_require_bridge(ctx, process.owner_user_id, process.bridge_id); err.code != .None do return err
	_, err := app_exec(ctx,
		"INSERT INTO app_processes(" + APP_PROCESS_COLUMNS + ",exit_code) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?);",
		string(process.process_id), string(process.run_id), string(process.owner_user_id), process.name, process.role,
		string(process.bridge_id), process.session_id, domain.APP_PROCESS_STATUS_NAMES[process.status],
		i64(process.restart_count), process.started_at, process.finished_at, i64(process.generation), process.unhealthy_since, process.exit_code)
	return err
}

app_process_list :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> ([]domain.App_Process, domain.Domain_Error) {
	if err := app_require_run(ctx, owner, run_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT " + APP_PROCESS_COLUMNS + ",exit_code IS NOT NULL,exit_code FROM app_processes WHERE run_id=? AND owner_user_id=? ORDER BY name;",
		app_process_read, domain.app_process_destroy, string(run_id), string(owner))
}

app_process_update :: proc(ctx: rawptr, process: domain.App_Process) -> domain.Domain_Error {
	return app_exec_one(ctx,
		"UPDATE app_processes SET status=?,restart_count=?,generation=?,unhealthy_since=?,exit_code=?,started_at=?,finished_at=? WHERE process_id=? AND owner_user_id=?;",
		domain.APP_PROCESS_STATUS_NAMES[process.status], i64(process.restart_count), i64(process.generation), process.unhealthy_since, process.exit_code,
		process.started_at, process.finished_at, string(process.process_id), string(process.owner_user_id))
}

// ── Packages ──

app_package_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Package, ok: bool) {
	return {
		app_id = domain.App_ID(column_text(stmt, 0)), owner_user_id = domain.User_ID(column_text(stmt, 1)), commit_sha = column_text(stmt, 2),
		manifest_hash = column_text(stmt, 3), package_json = column_text(stmt, 4), updated_at = column_text(stmt, 5),
	}, true
}

app_package_put :: proc(ctx: rawptr, row: domain.App_Package) -> domain.Domain_Error {
	if !domain.app_commit_valid(row.commit_sha) || len(row.package_json) > domain.APP_PACKAGE_MAX_BYTES do return app_invalid("app package is invalid")
	if err := app_require_app(ctx, row.owner_user_id, row.app_id); err.code != .None do return err
	_, err := app_exec(ctx,
		"INSERT INTO app_packages(app_id,owner_user_id,commit_sha,manifest_hash,package_json,updated_at) VALUES(?,?,?,?,?,?) ON CONFLICT(app_id,commit_sha) DO UPDATE SET manifest_hash=excluded.manifest_hash,package_json=excluded.package_json,updated_at=excluded.updated_at;",
		string(row.app_id), string(row.owner_user_id), row.commit_sha, row.manifest_hash, row.package_json, row.updated_at)
	return err
}

app_package_get :: proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID, commit_sha: string) -> (domain.App_Package, domain.Domain_Error) {
	return app_query_one(ctx, "SELECT app_id,owner_user_id,commit_sha,manifest_hash,package_json,updated_at FROM app_packages WHERE app_id=? AND owner_user_id=? AND commit_sha=?;",
		app_package_read, domain.app_package_destroy, string(app_id), string(owner), commit_sha)
}

// ── Endpoints ──

APP_ENDPOINT_COLUMNS :: "process_id,run_id,owner_user_id,service,bridge_id,protocol,port,generation,updated_at,state"

app_endpoint_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Endpoint, ok: bool) {
	row = {
		process_id = domain.App_Process_ID(column_text(stmt, 0)), run_id = domain.App_Run_ID(column_text(stmt, 1)),
		owner_user_id = domain.User_ID(column_text(stmt, 2)), service = column_text(stmt, 3),
		bridge_id = domain.Bridge_ID(column_text(stmt, 4)), port = app_column_int(stmt, 6),
		generation = sqlite3_column_int64(stmt, 7), updated_at = column_text(stmt, 8),
	}
	row.protocol = domain.app_enum_parse(domain.APP_ENDPOINT_PROTOCOL_NAMES, column_text_unowned(stmt, 5)) or_return
	row.state = domain.app_enum_parse(domain.APP_ENDPOINT_STATE_NAMES, column_text_unowned(stmt, 9)) or_return
	return row, true
}

// app_endpoint_current is the stored endpoint of a process, if any. Temp.
@(private = "file")
app_endpoint_current :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID, process_id: domain.App_Process_ID) -> (row: domain.App_Endpoint, found: bool, err: domain.Domain_Error) {
	rows: []domain.App_Endpoint
	rows, err = app_query_all(ctx, "SELECT " + APP_ENDPOINT_COLUMNS + " FROM app_endpoints WHERE process_id=? AND run_id=? AND owner_user_id=?;",
		app_endpoint_read, domain.app_endpoint_destroy, string(process_id), string(run_id), string(owner))
	if err.code != .None || len(rows) == 0 do return
	return rows[0], true, {}
}

@(private = "file")
app_registry_changed :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> domain.Domain_Error {
	return app_exec_one(ctx, "UPDATE app_runs SET registry_revision=registry_revision+1 WHERE run_id=? AND owner_user_id=?;", string(run_id), string(owner))
}

app_endpoint_put :: proc(ctx: rawptr, endpoint: domain.App_Endpoint) -> domain.Domain_Error {
	if endpoint.port < 1 || endpoint.port > 65535 || endpoint.generation < 1 do return app_invalid("app endpoint needs a port and a generation")
	if endpoint.state != .Ready do return app_invalid("an endpoint is registered ready; endpoint_gone retracts it")
	if err := app_require(ctx,
		"SELECT 1 FROM app_processes WHERE process_id=? AND run_id=? AND owner_user_id=? AND name=? AND bridge_id=?;",
		string(endpoint.process_id), string(endpoint.run_id), string(endpoint.owner_user_id), endpoint.service, string(endpoint.bridge_id)); err.code != .None do return err
	context.allocator = context.temp_allocator
	current, found, err := app_endpoint_current(ctx, endpoint.owner_user_id, endpoint.run_id, endpoint.process_id)
	if err.code != .None do return err
	if found {
		same := current.bridge_id == endpoint.bridge_id && current.protocol == endpoint.protocol && current.port == endpoint.port
		switch {
		case endpoint.generation < current.generation: return domain.domain_error(.Conflict, "a newer app endpoint is registered")
		case current.state == .Ready && endpoint.generation == current.generation:
			if same do return {} // registered already: no change
			return domain.domain_error(.Conflict, "a newer app endpoint is registered")
		}
		// A newer start, or the same start healthy again after it was retracted.
	}
	_, err = app_exec(ctx,
		"INSERT INTO app_endpoints(" + APP_ENDPOINT_COLUMNS + ") VALUES(?,?,?,?,?,?,?,?,?,'ready') ON CONFLICT(process_id) DO UPDATE SET bridge_id=excluded.bridge_id,protocol=excluded.protocol,port=excluded.port,generation=excluded.generation,updated_at=excluded.updated_at,state='ready';",
		string(endpoint.process_id), string(endpoint.run_id), string(endpoint.owner_user_id), endpoint.service, string(endpoint.bridge_id),
		domain.APP_ENDPOINT_PROTOCOL_NAMES[endpoint.protocol], i64(endpoint.port), endpoint.generation, endpoint.updated_at)
	if err.code != .None do return err
	return app_registry_changed(ctx, endpoint.owner_user_id, endpoint.run_id)
}

app_endpoint_gone :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID, process_id: domain.App_Process_ID, generation: i64, at: string) -> domain.Domain_Error {
	if generation < 1 do return app_invalid("app endpoint needs a generation")
	if err := app_require_run(ctx, owner, run_id); err.code != .None do return err
	context.allocator = context.temp_allocator
	current, found, err := app_endpoint_current(ctx, owner, run_id, process_id)
	if err.code != .None || !found do return err // nothing was ever registered: nothing to retract
	if generation < current.generation do return domain.domain_error(.Conflict, "a newer app endpoint is registered")
	if current.state == .Gone && generation == current.generation do return {}
	_, err = app_exec(ctx, "UPDATE app_endpoints SET state='gone',generation=?,updated_at=? WHERE process_id=? AND run_id=? AND owner_user_id=?;",
		generation, at, string(process_id), string(run_id), string(owner))
	if err.code != .None do return err
	return app_registry_changed(ctx, owner, run_id)
}

app_endpoint_list :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> ([]domain.App_Endpoint, domain.Domain_Error) {
	if err := app_require_run(ctx, owner, run_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT " + APP_ENDPOINT_COLUMNS + " FROM app_endpoints WHERE run_id=? AND owner_user_id=? ORDER BY service;",
		app_endpoint_read, domain.app_endpoint_destroy, string(run_id), string(owner))
}

app_registry_revision :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> (i64, domain.Domain_Error) {
	read :: proc(stmt: sqlite3_stmt) -> (i64, bool) {
		return sqlite3_column_int64(stmt, 0), true
	}
	return app_query_one(ctx, "SELECT registry_revision FROM app_runs WHERE run_id=? AND owner_user_id=?;", read, proc(_: ^i64) {}, string(run_id), string(owner))
}

// ── Volumes ──

APP_VOLUME_COLUMNS :: "volume_id,env_id,owner_user_id,name,bridge_id,state,created_at,updated_at"

app_volume_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Volume, ok: bool) {
	row = {
		volume_id = domain.App_Volume_ID(column_text(stmt, 0)), env_id = domain.App_Env_ID(column_text(stmt, 1)),
		owner_user_id = domain.User_ID(column_text(stmt, 2)), name = column_text(stmt, 3),
		bridge_id = domain.Bridge_ID(column_text(stmt, 4)), created_at = column_text(stmt, 6), updated_at = column_text(stmt, 7),
	}
	row.state = domain.app_enum_parse(domain.APP_VOLUME_STATE_NAMES, column_text_unowned(stmt, 5)) or_return
	return row, true
}

app_volume_create :: proc(ctx: rawptr, volume: domain.App_Volume) -> domain.Domain_Error {
	if volume.volume_id == "" || !domain.app_name_valid(volume.name) do return app_invalid("app volume id and name are required")
	if err := app_require_env(ctx, volume.owner_user_id, volume.env_id); err.code != .None do return err
	if err := app_require_bridge(ctx, volume.owner_user_id, volume.bridge_id); err.code != .None do return err
	_, err := app_exec(ctx,
		"INSERT INTO app_volumes(" + APP_VOLUME_COLUMNS + ") VALUES(?,?,?,?,?,?,?,?);",
		string(volume.volume_id), string(volume.env_id), string(volume.owner_user_id), volume.name,
		string(volume.bridge_id), domain.APP_VOLUME_STATE_NAMES[volume.state], volume.created_at, volume.updated_at)
	return err
}

app_volume_list :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Volume, domain.Domain_Error) {
	if err := app_require_env(ctx, owner, env_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT " + APP_VOLUME_COLUMNS + " FROM app_volumes WHERE env_id=? AND owner_user_id=? ORDER BY name,created_at;",
		app_volume_read, domain.app_volume_destroy, string(env_id), string(owner))
}

app_volume_set_state :: proc(ctx: rawptr, owner: domain.User_ID, volume_id: domain.App_Volume_ID, state: domain.App_Volume_State, at: string) -> domain.Domain_Error {
	if err := app_require(ctx, "SELECT 1 FROM app_volumes WHERE volume_id=? AND owner_user_id=?;", string(volume_id), string(owner)); err.code != .None do return err
	changes, err := app_exec(ctx,
		"UPDATE app_volumes SET state=?,updated_at=? WHERE volume_id=? AND owner_user_id=? AND state!='deleted';",
		domain.APP_VOLUME_STATE_NAMES[state], at, string(volume_id), string(owner))
	if err.code == .None && changes == 0 do return domain.domain_error(.Conflict, "the app volume was deleted")
	return err
}

// ── Secrets ──

APP_SECRET_COLUMNS :: "secret_id,env_id,owner_user_id,name,source_secret_id,version,sealed,changed_by_kind,changed_by_id,created_at,changed_at"

app_secret_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Secret, ok: bool) {
	row = {
		secret_id = domain.App_Secret_ID(column_text(stmt, 0)), env_id = domain.App_Env_ID(column_text(stmt, 1)),
		owner_user_id = domain.User_ID(column_text(stmt, 2)), name = column_text(stmt, 3),
		source_secret_id = domain.App_Secret_ID(column_text(stmt, 4)), version = app_column_int(stmt, 5), sealed = column_text(stmt, 6),
		created_at = column_text(stmt, 9), changed_at = column_text(stmt, 10),
	}
	row.changed_by.id = column_text(stmt, 8)
	row.changed_by.kind = domain.app_enum_parse(domain.APP_ACTOR_KIND_NAMES, column_text_unowned(stmt, 7)) or_return
	return row, true
}

app_secret_put :: proc(ctx: rawptr, secret: domain.App_Secret) -> domain.Domain_Error {
	if err := domain.validate_app_secret(secret); err.code != .None do return err
	if err := app_require_env(ctx, secret.owner_user_id, secret.env_id); err.code != .None do return err
	if secret.source_secret_id != "" {
		if err := app_require(ctx, "SELECT 1 FROM app_secrets WHERE secret_id=? AND owner_user_id=?;", string(secret.source_secret_id), string(secret.owner_user_id)); err.code != .None do return err
	}
	_, err := app_exec(ctx,
		"INSERT INTO app_secrets(" + APP_SECRET_COLUMNS + ") VALUES(?,?,?,?,NULLIF(?,''),1,?,?,?,?,?) ON CONFLICT(env_id,name) DO UPDATE SET source_secret_id=excluded.source_secret_id,version=app_secrets.version+1,sealed=excluded.sealed,changed_by_kind=excluded.changed_by_kind,changed_by_id=excluded.changed_by_id,changed_at=excluded.changed_at;",
		string(secret.secret_id), string(secret.env_id), string(secret.owner_user_id), secret.name, string(secret.source_secret_id), secret.sealed,
		domain.APP_ACTOR_KIND_NAMES[secret.changed_by.kind], secret.changed_by.id, secret.changed_at, secret.changed_at)
	return err
}

app_secret_get :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, name: string) -> (domain.App_Secret, domain.Domain_Error) {
	return app_query_one(ctx, "SELECT " + APP_SECRET_COLUMNS + " FROM app_secrets WHERE env_id=? AND owner_user_id=? AND name=?;",
		app_secret_read, domain.app_secret_destroy, string(env_id), string(owner), name)
}

app_secret_by_id :: proc(ctx: rawptr, owner: domain.User_ID, secret_id: domain.App_Secret_ID) -> (domain.App_Secret, domain.Domain_Error) {
	return app_query_one(ctx, "SELECT " + APP_SECRET_COLUMNS + " FROM app_secrets WHERE secret_id=? AND owner_user_id=?;",
		app_secret_read, domain.app_secret_destroy, string(secret_id), string(owner))
}

app_secret_list :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Secret, domain.Domain_Error) {
	if err := app_require_env(ctx, owner, env_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT " + APP_SECRET_COLUMNS + " FROM app_secrets WHERE env_id=? AND owner_user_id=? ORDER BY name;",
		app_secret_read, domain.app_secret_destroy, string(env_id), string(owner))
}

app_run_secret_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Run_Secret, ok: bool) {
	return {
		run_id = domain.App_Run_ID(column_text(stmt, 0)), owner_user_id = domain.User_ID(column_text(stmt, 1)), name = column_text(stmt, 2),
		secret_id = domain.App_Secret_ID(column_text(stmt, 3)), version = app_column_int(stmt, 4), used_at = column_text(stmt, 5),
	}, true
}

app_run_secret_add :: proc(ctx: rawptr, row: domain.App_Run_Secret) -> domain.Domain_Error {
	if err := app_require_run(ctx, row.owner_user_id, row.run_id); err.code != .None do return err
	if err := app_require(ctx, "SELECT 1 FROM app_secrets WHERE secret_id=? AND owner_user_id=?;", string(row.secret_id), string(row.owner_user_id)); err.code != .None do return err
	_, err := app_exec(ctx,
		"INSERT INTO app_run_secrets(run_id,owner_user_id,name,secret_id,version,used_at) VALUES(?,?,?,?,?,?) ON CONFLICT(run_id,name,secret_id,version) DO NOTHING;",
		string(row.run_id), string(row.owner_user_id), row.name, string(row.secret_id), i64(row.version), row.used_at)
	return err
}

app_run_secret_list :: proc(ctx: rawptr, owner: domain.User_ID, run_id: domain.App_Run_ID) -> ([]domain.App_Run_Secret, domain.Domain_Error) {
	if err := app_require_run(ctx, owner, run_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT run_id,owner_user_id,name,secret_id,version,used_at FROM app_run_secrets WHERE run_id=? AND owner_user_id=? ORDER BY name,used_at,version;",
		app_run_secret_read, domain.app_run_secret_destroy, string(run_id), string(owner))
}
