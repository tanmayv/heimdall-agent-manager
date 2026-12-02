package sqlite

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

DELETE_APP_ENVS :: "(SELECT env_id FROM app_envs WHERE owner_user_id=?1 AND app_id=?2)"
DELETE_APP_SECRETS :: "(SELECT secret_id FROM app_secrets WHERE owner_user_id=?1 AND env_id IN " + DELETE_APP_ENVS + ")"

app_delete_references :: proc(ctx: rawptr, owner: domain.User_ID, id: domain.App_ID) -> ([]iface.App_Delete_Reference, domain.Domain_Error) {
	read :: proc(stmt: sqlite3_stmt) -> (iface.App_Delete_Reference, bool) {
		return {column_text(stmt, 0), column_text(stmt, 1), column_text(stmt, 2), column_text(stmt, 3)}, true
	}
	destroy :: proc(row: ^iface.App_Delete_Reference) {
		delete(row.app_id)
		delete(row.slug)
		delete(row.env)
		delete(row.name)
	}
	return app_query_all(ctx,
		"SELECT a.app_id,a.slug,e.name,s.name FROM app_secrets s JOIN app_envs e ON e.env_id=s.env_id JOIN apps a ON a.app_id=e.app_id WHERE s.owner_user_id=?1 AND a.app_id!=?2 AND s.source_secret_id IN " + DELETE_APP_SECRETS + " ORDER BY a.slug,e.name,s.name;",
		read, destroy, string(owner), string(id))
}

app_delete_runs :: proc(ctx: rawptr, owner: domain.User_ID, id: domain.App_ID) -> ([]domain.App_Run, domain.Domain_Error) {
	return app_query_all(ctx, APP_RUN_SELECT + "WHERE owner_user_id=? AND app_id=? ORDER BY created_at,run_id;",
		app_run_read, domain.app_run_destroy, string(owner), string(id))
}

// Called inside the final app deletion transaction, after all machine acknowledgements.
app_delete_rows :: proc(ctx: rawptr, owner: domain.User_ID, id: domain.App_ID, actor: domain.App_Actor, now: string) -> domain.Domain_Error {
	user, app := string(owner), string(id)
	if err := app_require(ctx, "SELECT 1 FROM apps WHERE owner_user_id=? AND app_id=? AND deleting=1;", user, app); err.code != .None do return err
	// Never turn unfinished runtime or machine cleanup into successful deletion.
	guard := app_require(ctx,
		"SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM app_runs WHERE owner_user_id=?1 AND app_id=?2 AND finished_at='')" +
		" AND NOT EXISTS (SELECT 1 FROM app_grants WHERE owner_user_id=?1 AND env_id IN " + DELETE_APP_ENVS + ")" +
		" AND NOT EXISTS (SELECT 1 FROM app_volumes WHERE owner_user_id=?1 AND env_id IN " + DELETE_APP_ENVS + " AND state!='deleted');",
		user, app)
	if guard.code == .Not_Found do return {code = .Conflict, cause = "app_delete_pending", message = "the app still has runs, grants or volumes to remove"}
	if guard.code != .None do return guard
	// Secret audit uses a non-null FK in its primary key. Remove just entries pointing
	// at a deleted secret. Runs and any unrelated entries on other apps are kept.
	_, err := app_exec(ctx, "UPDATE app_secrets SET sealed='',source_secret_id=NULL,version=version+1,changed_by_kind=?3,changed_by_id=?4,changed_at=?5 WHERE owner_user_id=?1 AND env_id NOT IN " + DELETE_APP_ENVS + " AND source_secret_id IN " + DELETE_APP_SECRETS + ";",
		user, app, domain.APP_ACTOR_KIND_NAMES[actor.kind], actor.id, now)
	if err.code != .None do return err
	queries := [?]cstring{
		"DELETE FROM app_run_secrets WHERE owner_user_id=?1 AND secret_id IN " + DELETE_APP_SECRETS + ";",
		"DELETE FROM app_secrets WHERE owner_user_id=?1 AND env_id IN " + DELETE_APP_ENVS + ";",
		"DELETE FROM app_link_events WHERE owner_user_id=?1 AND link_id IN (SELECT link_id FROM app_links WHERE owner_user_id=?1 AND app_id=?2);",
		"DELETE FROM app_links WHERE owner_user_id=?1 AND app_id=?2;",
		"DELETE FROM shell_sessions WHERE owner_user_id=?1 AND kind='app' AND app_run_id IN (SELECT run_id FROM app_runs WHERE owner_user_id=?1 AND app_id=?2);",
		"DELETE FROM app_runs WHERE owner_user_id=?1 AND app_id=?2;",
		"DELETE FROM app_packages WHERE owner_user_id=?1 AND app_id=?2;",
		"DELETE FROM app_versions WHERE owner_user_id=?1 AND app_id=?2;",
		"DELETE FROM app_grants WHERE owner_user_id=?1 AND env_id IN " + DELETE_APP_ENVS + ";",
		"DELETE FROM app_bindings WHERE owner_user_id=?1 AND env_id IN " + DELETE_APP_ENVS + ";",
		"DELETE FROM app_volumes WHERE owner_user_id=?1 AND env_id IN " + DELETE_APP_ENVS + ";",
		"DELETE FROM app_envs WHERE owner_user_id=?1 AND app_id=?2;",
		"DELETE FROM apps WHERE owner_user_id=?1 AND app_id=?2;",
	}
	for query in queries {
		if _, err = app_exec(ctx, query, user, app); err.code != .None do return err
	}
	return {}
}
