package sqlite

import domain "odin_test:hub/domain"

// Secret links of apps. Part of App_Repository; the helpers are in app_repo.odin.

// Visits kept per link; what the owner did is never dropped.
APP_LINK_VISITS_KEPT :: 500
APP_LINK_COLUMNS :: "link_id,app_id,env_id,owner_user_id,token_hash,created_by_kind,created_by_id,created_at,expires_at,revoked_at,last_opened_at"

app_link_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Link, ok: bool) {
	row = {
		link_id = domain.App_Link_ID(column_text(stmt, 0)), app_id = domain.App_ID(column_text(stmt, 1)), env_id = domain.App_Env_ID(column_text(stmt, 2)),
		owner_user_id = domain.User_ID(column_text(stmt, 3)), token_hash = column_text(stmt, 4),
		created_at = column_text(stmt, 7), expires_at = column_text(stmt, 8), revoked_at = column_text(stmt, 9), last_opened_at = column_text(stmt, 10),
	}
	row.created_by.id = column_text(stmt, 6)
	row.created_by.kind = domain.app_enum_parse(domain.APP_ACTOR_KIND_NAMES, column_text_unowned(stmt, 5)) or_return
	return row, true
}

app_link_create :: proc(ctx: rawptr, link: domain.App_Link) -> domain.Domain_Error {
	if link.link_id == "" || link.created_at == "" || len(link.token_hash) != 64 do return app_invalid("a link needs an id, a time and a token hash")
	if !domain.app_actor_valid(link.created_by) do return app_invalid("a link needs the acting principal")
	// Only the published environment can have one.
	if err := app_require(ctx, "SELECT 1 FROM app_envs WHERE env_id=? AND app_id=? AND owner_user_id=? AND name='prod';", string(link.env_id), string(link.app_id), string(link.owner_user_id)); err.code != .None do return err
	_, err := app_exec(ctx, "INSERT INTO app_links(" + APP_LINK_COLUMNS + ") VALUES(?,?,?,?,?,?,?,?,?,'','');",
		string(link.link_id), string(link.app_id), string(link.env_id), string(link.owner_user_id), link.token_hash,
		domain.APP_ACTOR_KIND_NAMES[link.created_by.kind], link.created_by.id, link.created_at, link.expires_at)
	return err
}

app_link_by_hash_unchecked :: proc(ctx: rawptr, token_hash: string) -> (domain.App_Link, domain.Domain_Error) {
	return app_query_one(ctx, "SELECT " + APP_LINK_COLUMNS + " FROM app_links WHERE token_hash=?;", app_link_read, domain.app_link_destroy, token_hash)
}

app_link_list :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID) -> ([]domain.App_Link, domain.Domain_Error) {
	if env_id == "" {
		return app_query_all(ctx, "SELECT " + APP_LINK_COLUMNS + " FROM app_links WHERE owner_user_id=? AND revoked_at='' ORDER BY created_at,link_id;",
			app_link_read, domain.app_link_destroy, string(owner))
	}
	if err := app_require_env(ctx, owner, env_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT " + APP_LINK_COLUMNS + " FROM app_links WHERE owner_user_id=? AND env_id=? ORDER BY created_at DESC,link_id DESC;",
		app_link_read, domain.app_link_destroy, string(owner), string(env_id))
}

app_link_revoke :: proc(ctx: rawptr, owner: domain.User_ID, link_id: domain.App_Link_ID, at: string) -> (changed: bool, err: domain.Domain_Error) {
	if at == "" do return false, app_invalid("revoking a link needs a time")
	changes: int
	changes, err = app_exec(ctx, "UPDATE app_links SET revoked_at=? WHERE link_id=? AND owner_user_id=? AND revoked_at='';", at, string(link_id), string(owner))
	return changes > 0, err
}

app_link_opened :: proc(ctx: rawptr, owner: domain.User_ID, link_id: domain.App_Link_ID, at: string) -> domain.Domain_Error {
	return app_exec_one(ctx, "UPDATE app_links SET last_opened_at=? WHERE link_id=? AND owner_user_id=?;", at, string(link_id), string(owner))
}

APP_LINK_EVENT_COLUMNS :: "link_id,owner_user_id,action,actor_kind,actor_id,client_ip,at"

app_link_event_add :: proc(ctx: rawptr, e: domain.App_Link_Event) -> domain.Domain_Error {
	_, err := app_exec(ctx, "INSERT INTO app_link_events(" + APP_LINK_EVENT_COLUMNS + ") VALUES(?,?,?,?,?,?,?);",
		string(e.link_id), string(e.owner_user_id), domain.APP_LINK_ACTION_NAMES[e.action], e.actor_kind, e.actor_id, e.client_ip, e.at)
	if err.code != .None || e.actor_kind != domain.APP_LINK_VISITOR do return err
	_, err = app_exec(ctx, "DELETE FROM app_link_events WHERE link_id=?1 AND actor_kind='visitor' AND event_id<=(SELECT event_id FROM app_link_events WHERE link_id=?1 AND actor_kind='visitor' ORDER BY event_id DESC LIMIT 1 OFFSET ?2);",
		string(e.link_id), i64(APP_LINK_VISITS_KEPT))
	return err
}

app_link_event_read :: proc(stmt: sqlite3_stmt) -> (row: domain.App_Link_Event, ok: bool) {
	row = {
		link_id = domain.App_Link_ID(column_text(stmt, 0)), owner_user_id = domain.User_ID(column_text(stmt, 1)),
		actor_kind = column_text(stmt, 3), actor_id = column_text(stmt, 4), client_ip = column_text(stmt, 5), at = column_text(stmt, 6),
	}
	row.action = domain.app_enum_parse(domain.APP_LINK_ACTION_NAMES, column_text_unowned(stmt, 2)) or_return
	return row, true
}

app_link_event_list :: proc(ctx: rawptr, owner: domain.User_ID, env_id: domain.App_Env_ID, limit: int) -> ([]domain.App_Link_Event, domain.Domain_Error) {
	if err := app_require_env(ctx, owner, env_id); err.code != .None do return nil, err
	return app_query_all(ctx, "SELECT " + APP_LINK_EVENT_COLUMNS + " FROM app_link_events WHERE link_id IN (SELECT link_id FROM app_links WHERE env_id=? AND owner_user_id=?) ORDER BY event_id DESC LIMIT ?;",
		app_link_event_read, domain.app_link_event_destroy, string(env_id), string(owner), i64(limit))
}
