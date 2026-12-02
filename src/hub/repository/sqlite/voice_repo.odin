package sqlite

import "core:encoding/json"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

new_voice_repository :: proc(conn: ^Conn) -> iface.Voice_Repository {
	return {ctx = conn, list = voice_list, get = voice_get, put = voice_put, remove = voice_remove,
		profile = voice_profile, profile_put = voice_profile_put, profile_remove = voice_profile_remove}
}

voice_record_error :: proc() -> d.Domain_Error {
	return d.domain_error(.Internal_Error, "could not read or write voice record")
}

voice_missing :: proc() -> d.Domain_Error {
	return d.domain_error(.Not_Found, "voice record not found")
}

// Reuse SQLite bound arguments and the transaction fence, not app tables.
voice_query :: proc(ctx: rawptr, sql: cstring, $T: typeid, args: ..App_Arg) -> ([]T, d.Domain_Error) {
	db := App_Repo_SQLite{conn = (^Conn)(ctx)}
	stmt, err := app_prepare(&db, sql, args)
	if err.code != .None do return nil, voice_record_error()
	defer sqlite3_finalize(stmt)
	rows := make([dynamic]T, context.temp_allocator)
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_DONE: return rows[:], {}
		case SQLITE_ROW:
			row: T
			if json.unmarshal_string(column_text_unowned(stmt, 0), &row, allocator = context.temp_allocator) != nil do return nil, voice_record_error()
			append(&rows, row)
		case: return nil, voice_record_error()
		}
	}
}

voice_write :: proc(ctx: rawptr, sql: cstring, args: ..App_Arg) -> (int, d.Domain_Error) {
	db := App_Repo_SQLite{conn = (^Conn)(ctx)}
	count, err := app_exec(&db, sql, ..args)
	if err.code != .None && err.code != .Conflict do return 0, voice_record_error()
	return count, err
}

voice_list :: proc(ctx: rawptr, owner: string) -> ([]c.Voice_Provider, d.Domain_Error) {
	return voice_query(ctx, "SELECT record_json FROM voice_providers WHERE owner_user_id=? ORDER BY id;", c.Voice_Provider, owner)
}

voice_get :: proc(ctx: rawptr, owner, id: string) -> (c.Voice_Provider, d.Domain_Error) {
	rows, err := voice_query(ctx, "SELECT record_json FROM voice_providers WHERE owner_user_id=? AND id=?;", c.Voice_Provider, owner, id)
	if err.code != .None do return {}, err
	if len(rows) == 0 do return {}, voice_missing()
	return rows[0], {}
}

voice_put :: proc(ctx: rawptr, row: c.Voice_Provider, create: bool) -> d.Domain_Error {
	bytes, jerr := json.marshal(row, allocator = context.temp_allocator)
	if jerr != nil do return voice_record_error()
	if create {
		_, err := voice_write(ctx, "INSERT INTO voice_providers(owner_user_id,id,record_json) VALUES(?,?,?);", row.owner_user_id, row.id, string(bytes))
		return err
	}
	n, err := voice_write(ctx, "UPDATE voice_providers SET record_json=? WHERE owner_user_id=? AND id=?;", string(bytes), row.owner_user_id, row.id)
	if err.code == .None && n == 0 do return voice_missing()
	return err
}

voice_remove :: proc(ctx: rawptr, owner, id: string) -> d.Domain_Error {
	n, err := voice_write(ctx, "DELETE FROM voice_providers WHERE owner_user_id=? AND id=?;", owner, id)
	if err.code == .None && n == 0 do return voice_missing()
	return err
}

voice_profile :: proc(ctx: rawptr, owner: string) -> (c.Voice_Profile, d.Domain_Error) {
	rows, err := voice_query(ctx, "SELECT record_json FROM voice_profiles WHERE owner_user_id=?;", c.Voice_Profile, owner)
	if err.code != .None do return {}, err
	if len(rows) == 0 do return {}, voice_missing()
	return rows[0], {}
}

voice_profile_put :: proc(ctx: rawptr, owner: string, row: c.Voice_Profile) -> d.Domain_Error {
	bytes, jerr := json.marshal(row, allocator = context.temp_allocator)
	if jerr != nil do return voice_record_error()
	_, err := voice_write(ctx, "INSERT INTO voice_profiles(owner_user_id,record_json) VALUES(?,?) ON CONFLICT(owner_user_id) DO UPDATE SET record_json=excluded.record_json;", owner, string(bytes))
	return err
}

voice_profile_remove :: proc(ctx: rawptr, owner: string) -> d.Domain_Error {
	n, err := voice_write(ctx, "DELETE FROM voice_profiles WHERE owner_user_id=?;", owner)
	if err.code == .None && n == 0 do return voice_missing()
	return err
}
