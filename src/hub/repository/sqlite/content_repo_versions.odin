package sqlite

import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Artifact versions (REQ-ART-V1..V6; schema and storage layout in
// migrations/artifacts_001_versions.sql).
//
// The head payload stays in artifacts.content. A version is served from the
// head when it is the current version or its content_hash equals the head's;
// otherwise from artifact_blobs (owner_user_id, content_hash), stored once per
// owner however many versions share it. Writing a new head moves the old head
// payload into artifact_blobs (unless the new payload is byte-identical) and
// drops any blob the new head now serves, so a rollback to an older payload
// stores and charges it once.

// ARTIFACT_VERSION_SERVED_FROM_HEAD is true when version v of artifact a is
// served from artifacts.content (SQL over aliases v and a).
ARTIFACT_VERSION_SERVED_FROM_HEAD :: "(v.version_no = a.current_version OR (v.content_hash <> '' AND v.content_hash = a.content_hash))"

ARTIFACT_VERSION_FIELDS :: "v.artifact_id, v.version_no, v.owner_user_id, v.size_bytes, v.sha256, v.mime, v.content_type, v.ext, v.change_summary, v.author_kind, v.author_id, v.author_instance_id, v.rollback_of, v.created_at"

ARTIFACT_VERSIONS_LIST_MAX :: 200

// artifact_content_hash is the server-side SHA-256 (hex) of stored bytes, the
// dedupe key of artifact_blobs. It never trusts the client-declared sha256.
artifact_content_hash :: proc(content: string, allocator := context.temp_allocator) -> string {
	return contracts.bot_channel_vault_sha256_hex(transmute([]byte)content, allocator)
}

@(private = "file")
version_db_error :: proc(what: string) -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, what)
}

@(private = "file")
version_prepare :: proc(conn: ^Conn, query: string) -> (sqlite3_stmt, bool) {
	stmt: sqlite3_stmt
	rc := sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil)
	return stmt, rc == SQLITE_OK
}

// version_write runs one write with text args then integer args.
@(private = "file")
version_write :: proc(conn: ^Conn, query: string, args: []string, numbers: []i64 = nil) -> bool {
	stmt, ok := version_prepare(conn, query)
	if !ok do return false
	defer sqlite3_finalize(stmt)
	for arg, i in args do bind_text(stmt, i + 1, arg)
	for n, i in numbers do sqlite3_bind_int64(stmt, i32(len(args) + i + 1), n)
	rc, _ := step_changes(conn.db, stmt)
	return rc == SQLITE_DONE
}

artifact_version_from_stmt :: proc(s: sqlite3_stmt) -> domain.Artifact_Version {
	return domain.Artifact_Version{
		artifact_id        = column_text(s, 0),
		version_no         = int(sqlite3_column_int64(s, 1)),
		owner_user_id      = domain.User_ID(column_text(s, 2)),
		size_bytes         = int(sqlite3_column_int64(s, 3)),
		sha256             = column_text(s, 4),
		mime               = column_text(s, 5),
		content_type       = column_text(s, 6),
		ext                = column_text(s, 7),
		change_summary     = column_text(s, 8),
		author_kind        = column_text(s, 9),
		author_id          = column_text(s, 10),
		author_instance_id = column_text(s, 11),
		rollback_of        = int(sqlite3_column_int64(s, 12)),
		created_at         = column_text(s, 13),
	}
}

// version_conflict is the REQ-ART-V2 refusal: 409 version_conflict carrying the
// artifact's current_version so the client can rebase.
version_conflict :: proc(current: int) -> domain.Domain_Error {
	return domain.domain_error(.Version_Conflict,
		fmt.tprintf("artifact changed: base_version is stale, current_version is %d", current),
		// Not tprintf: fmt reads '{' as an argument index.
		strings.concatenate({`{"current_version":`, fmt.tprint(current), "}"}, context.temp_allocator))
}

@(private = "file")
Version_Head :: struct {
	owner:           string,
	current_version: int,
	content_hash:    string,
	mime:            string,
	content_type:    string,
	ext:             string,
}

// version_head reads the head under the caller's lock and computes (and
// returns) its content_hash when it was never computed (legacy/backfilled).
@(private = "file")
version_head :: proc(conn: ^Conn, artifact_id: string, owner: domain.User_ID) -> (Version_Head, domain.Domain_Error) {
	stmt, ok := version_prepare(conn, "SELECT owner_user_id, current_version, content_hash, mime, content_type, ext, content, COALESCE(deleted_at, '') FROM artifacts WHERE artifact_id = ?1;")
	if !ok do return {}, version_db_error("artifact lookup failed")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, artifact_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, domain.domain_error(.Not_Found, "artifact not found")
	if rc != SQLITE_ROW do return {}, version_db_error("artifact lookup failed")
	head := Version_Head{
		owner           = strings.clone(column_text_unowned(stmt, 0), context.temp_allocator),
		current_version = int(sqlite3_column_int64(stmt, 1)),
		content_hash    = strings.clone(column_text_unowned(stmt, 2), context.temp_allocator),
		mime            = strings.clone(column_text_unowned(stmt, 3), context.temp_allocator),
		content_type    = strings.clone(column_text_unowned(stmt, 4), context.temp_allocator),
		ext             = strings.clone(column_text_unowned(stmt, 5), context.temp_allocator),
	}
	if head.owner != string(owner) || column_text_unowned(stmt, 7) != "" do return {}, domain.domain_error(.Not_Found, "artifact not found")
	if head.current_version < 1 do head.current_version = 1
	// Hash the stored bytes in place (no copy of a payload up to ~20 MiB).
	if head.content_hash == "" do head.content_hash = artifact_content_hash(column_text_unowned(stmt, 6))
	return head, {}
}

// Version_Source is the payload a rollback copies.
@(private = "file")
Version_Source :: struct {
	content:      string,
	content_hash: string,
	size:         int,
	sha256:       string,
	mime:         string,
	content_type: string,
	ext:          string,
}

@(private = "file")
version_source :: proc(conn: ^Conn, artifact_id: string, version_no: int, head: Version_Head) -> (Version_Source, domain.Domain_Error) {
	q := strings.concatenate({"SELECT v.content_hash, v.size_bytes, v.sha256, v.mime, v.content_type, v.ext, CASE WHEN ", ARTIFACT_VERSION_SERVED_FROM_HEAD,
		" THEN a.content ELSE (SELECT b.content FROM artifact_blobs b WHERE b.owner_user_id = v.owner_user_id AND b.content_hash = v.content_hash) END, CASE WHEN ",
		ARTIFACT_VERSION_SERVED_FROM_HEAD, " THEN 1 ELSE EXISTS (SELECT 1 FROM artifact_blobs b WHERE b.owner_user_id = v.owner_user_id AND b.content_hash = v.content_hash) END",
		" FROM artifact_versions v JOIN artifacts a ON a.artifact_id = v.artifact_id WHERE v.artifact_id = ?1 AND v.version_no = ?2;"}, context.temp_allocator)
	stmt, ok := version_prepare(conn, q)
	if !ok do return {}, version_db_error("artifact version lookup failed")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, artifact_id)
	sqlite3_bind_int64(stmt, 2, i64(version_no))
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, domain.domain_error(.Not_Found, fmt.tprintf("artifact version %d not found", version_no))
	if rc != SQLITE_ROW do return {}, version_db_error("artifact version lookup failed")
	if sqlite3_column_int64(stmt, 7) == 0 do return {}, version_db_error("artifact version content is unavailable")
	src := Version_Source{
		content_hash = strings.clone(column_text_unowned(stmt, 0), context.temp_allocator),
		size         = int(sqlite3_column_int64(stmt, 1)),
		sha256       = strings.clone(column_text_unowned(stmt, 2), context.temp_allocator),
		mime         = strings.clone(column_text_unowned(stmt, 3), context.temp_allocator),
		content_type = strings.clone(column_text_unowned(stmt, 4), context.temp_allocator),
		ext          = strings.clone(column_text_unowned(stmt, 5), context.temp_allocator),
		content      = strings.clone(column_text_unowned(stmt, 6), context.temp_allocator),
	}
	// Only the legacy current version can have no hash; it is the head's payload.
	if src.content_hash == "" do src.content_hash = head.content_hash
	return src, {}
}

// content_save_artifact_version_sqlite appends version current+1 in one
// SAVEPOINT under the database lock: the head row, the history blob, the new
// version row and the storage total move together or not at all. The storage
// check sees the exact total after the write (the triggers keep it), so a
// rollback or an identical re-upload that stores nothing new is never refused.
content_save_artifact_version_sqlite :: proc(ctx: rawptr, w: domain.Artifact_Version_Write, check: iface.Storage_Check) -> (domain.Artifact, domain.Artifact_Version, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	if !exec(conn, "SAVEPOINT artifact_version_save;") do return {}, {}, version_db_error("could not begin artifact version write")
	committed := false
	defer if !committed do _ = exec(conn, "ROLLBACK TO artifact_version_save; RELEASE artifact_version_save;")

	head, head_err := version_head(conn, w.artifact_id, w.owner_user_id)
	if head_err.code != .None do return {}, {}, head_err
	if w.base_version != 0 && w.base_version != head.current_version do return {}, {}, version_conflict(head.current_version)
	if w.rollback_of < 0 || w.rollback_of > head.current_version do return {}, {}, domain.domain_error(.Not_Found, fmt.tprintf("artifact version %d not found", w.rollback_of))

	content, content_hash, sha := w.content, "", w.sha256
	mime, content_type, ext := w.mime, w.content_type, w.ext
	if w.rollback_of > 0 {
		src, src_err := version_source(conn, w.artifact_id, w.rollback_of, head)
		if src_err.code != .None do return {}, {}, src_err
		content, content_hash, sha = src.content, src.content_hash, src.sha256
		mime, content_type, ext = src.mime, src.content_type, src.ext
	} else {
		content_hash = artifact_content_hash(content)
		// An upload that names no type keeps the artifact's.
		if mime == "" && content_type == "" do mime, content_type = head.mime, head.content_type
		if ext == "" do ext = head.ext
	}
	size := len(content)
	used_before, used_err := usage_ensure(conn, head.owner, iface.USAGE_STORAGE_ARTIFACTS)
	if used_err.code != .None do return {}, {}, used_err

	now := w.created_at
	next := head.current_version + 1
	// The outgoing head keeps its hash on its version row (legacy rows had none).
	if !version_write(conn, "UPDATE artifact_versions SET content_hash = ?1 WHERE artifact_id = ?2 AND version_no = ?3 AND content_hash = '';", {head.content_hash, w.artifact_id}, {i64(head.current_version)}) do return {}, {}, version_db_error("could not record artifact version hash")
	// The outgoing payload becomes history unless the new head serves it.
	if content_hash != head.content_hash {
		if !version_write(conn, "INSERT INTO artifact_blobs (owner_user_id, content_hash, size_bytes, content, created_at) SELECT owner_user_id, ?1, length(CAST(content AS BLOB)), content, ?2 FROM artifacts WHERE artifact_id = ?3 ON CONFLICT (owner_user_id, content_hash) DO NOTHING;", {head.content_hash, now, w.artifact_id}) do return {}, {}, version_db_error("could not store artifact history")
	}
	// Text parameters bind first (?1..), then the integers (version_write).
	if !version_write(conn, "UPDATE artifacts SET content = ?1, sha256 = ?2, mime = ?3, content_type = ?4, ext = ?5, content_hash = ?6, updated_at = ?7, size_bytes = ?9, current_version = ?10, version_count = ?10 WHERE artifact_id = ?8 AND current_version = ?11;",
		{content, sha, mime, content_type, ext, content_hash, now, w.artifact_id}, {i64(size), i64(next), i64(head.current_version)}) {
		return {}, {}, version_db_error("could not update artifact head")
	}
	if sqlite3_changes(conn.db) != 1 do return {}, {}, version_conflict(head.current_version)
	if !version_write(conn, "INSERT INTO artifact_versions (artifact_id, version_no, owner_user_id, size_bytes, sha256, content_hash, mime, content_type, ext, change_summary, author_kind, author_id, author_instance_id, rollback_of, created_at) VALUES (?1, ?13, ?2, ?14, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?15, ?12);",
		{w.artifact_id, head.owner, sha, content_hash, mime, content_type, ext, w.change_summary, w.author_kind, w.author_id, w.author_instance_id, now}, {i64(next), i64(size), i64(w.rollback_of)}) {
		return {}, {}, version_db_error("could not store artifact version")
	}
	// A blob the new head now serves is no longer needed by this owner unless a
	// version elsewhere still reads it outside its head.
	if !version_write(conn, strings.concatenate({"DELETE FROM artifact_blobs WHERE owner_user_id = ?1 AND content_hash = ?2 AND NOT EXISTS (SELECT 1 FROM artifact_versions v JOIN artifacts a ON a.artifact_id = v.artifact_id WHERE v.owner_user_id = ?1 AND v.content_hash = ?2 AND NOT ", ARTIFACT_VERSION_SERVED_FROM_HEAD, ");"}, context.temp_allocator), {head.owner, content_hash}) do return {}, {}, version_db_error("could not release artifact history")

	used_after, found, read_ok := version_query_i64(conn, "SELECT used FROM account_usage WHERE user_id = ?1 AND resource = ?2;", {head.owner, iface.USAGE_STORAGE_ARTIFACTS})
	if !read_ok || !found do return {}, {}, version_db_error("could not read storage usage")
	if used_after > i64(used_before) && check.check != nil {
		if refused := check.check(check.ctx, head.owner, int(used_after)); refused.code != .None do return {}, {}, refused
	}
	if !exec(conn, "RELEASE artifact_version_save;") do return {}, {}, version_db_error("could not commit artifact version")
	committed = true

	saved, _, get_err := content_get_artifact_meta_sqlite(conn, w.artifact_id)
	if get_err.code != .None do return {}, {}, get_err
	version, version_err := content_get_artifact_version_sqlite(ctx, w.artifact_id, w.owner_user_id, next, false)
	if version_err.code != .None do return {}, {}, version_err
	return saved, version, {}
}

@(private = "file")
version_query_i64 :: proc(conn: ^Conn, query: string, args: []string) -> (value: i64, found: bool, ok: bool) {
	stmt, prepared := version_prepare(conn, query)
	if !prepared do return 0, false, false
	defer sqlite3_finalize(stmt)
	for arg, i in args do bind_text(stmt, i + 1, arg)
	switch sqlite3_step(stmt) {
	case SQLITE_ROW: return sqlite3_column_int64(stmt, 0), true, true
	case SQLITE_DONE: return 0, false, true
	}
	return 0, false, false
}

// content_list_artifact_versions_sqlite: metadata only, newest first.
content_list_artifact_versions_sqlite :: proc(ctx: rawptr, artifact_id: string, owner: domain.User_ID, before_version, limit: int) -> ([]domain.Artifact_Version, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	if !artifact_live_owned(conn, artifact_id, owner) do return nil, domain.domain_error(.Not_Found, "artifact not found")
	eff := limit
	if eff <= 0 do eff = 50
	if eff > ARTIFACT_VERSIONS_LIST_MAX do eff = ARTIFACT_VERSIONS_LIST_MAX
	q := strings.concatenate({"SELECT ", ARTIFACT_VERSION_FIELDS, " FROM artifact_versions v WHERE v.artifact_id = ?1 AND (?2 <= 0 OR v.version_no < ?2) ORDER BY v.version_no DESC LIMIT ?3;"}, context.temp_allocator)
	stmt, ok := version_prepare(conn, q)
	if !ok do return nil, version_db_error("artifact version list failed")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, artifact_id)
	sqlite3_bind_int64(stmt, 2, i64(before_version))
	sqlite3_bind_int64(stmt, 3, i64(eff + 1))
	out := make([dynamic]domain.Artifact_Version)
	rc := sqlite3_step(stmt)
	for ; rc == SQLITE_ROW; rc = sqlite3_step(stmt) do append(&out, artifact_version_from_stmt(stmt))
	if rc != SQLITE_DONE {
		domain.artifact_versions_destroy(out[:])
		return nil, version_db_error("artifact version list failed")
	}
	return out[:], {}
}

// content_get_artifact_version_sqlite reads version_no (0 = current) of a live
// artifact the owner holds, with its exact stored bytes when with_content.
content_get_artifact_version_sqlite :: proc(ctx: rawptr, artifact_id: string, owner: domain.User_ID, version_no: int, with_content: bool) -> (domain.Artifact_Version, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	payload := "NULL, 1"
	if with_content {
		payload = strings.concatenate({"CASE WHEN ", ARTIFACT_VERSION_SERVED_FROM_HEAD,
			" THEN a.content ELSE (SELECT b.content FROM artifact_blobs b WHERE b.owner_user_id = v.owner_user_id AND b.content_hash = v.content_hash) END, CASE WHEN ",
			ARTIFACT_VERSION_SERVED_FROM_HEAD, " THEN 1 ELSE EXISTS (SELECT 1 FROM artifact_blobs b WHERE b.owner_user_id = v.owner_user_id AND b.content_hash = v.content_hash) END"}, context.temp_allocator)
	}
	q := strings.concatenate({"SELECT ", ARTIFACT_VERSION_FIELDS, ", ", payload,
		" FROM artifact_versions v JOIN artifacts a ON a.artifact_id = v.artifact_id WHERE v.artifact_id = ?1 AND a.owner_user_id = ?2 AND COALESCE(a.deleted_at, '') = '' AND v.version_no = CASE WHEN ?3 <= 0 THEN a.current_version ELSE ?3 END;"}, context.temp_allocator)
	stmt, ok := version_prepare(conn, q)
	if !ok do return {}, version_db_error("artifact version lookup failed")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, artifact_id)
	bind_text(stmt, 2, string(owner))
	sqlite3_bind_int64(stmt, 3, i64(version_no))
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		if version_no > 0 && artifact_live_owned(conn, artifact_id, owner) do return {}, domain.domain_error(.Not_Found, fmt.tprintf("artifact version %d not found", version_no))
		return {}, domain.domain_error(.Not_Found, "artifact not found")
	}
	if rc != SQLITE_ROW do return {}, version_db_error("artifact version lookup failed")
	if sqlite3_column_int64(stmt, 15) == 0 do return {}, version_db_error("artifact version content is unavailable")
	v := artifact_version_from_stmt(stmt)
	if with_content do v.content = column_text(stmt, 14)
	return v, {}
}

@(private = "file")
artifact_live_owned :: proc(conn: ^Conn, artifact_id: string, owner: domain.User_ID) -> bool {
	_, found, ok := version_query_i64(conn, "SELECT 1 FROM artifacts WHERE artifact_id = ?1 AND owner_user_id = ?2 AND COALESCE(deleted_at, '') = '';", {artifact_id, string(owner)})
	return ok && found
}

// content_get_artifact_meta_sqlite reads an artifact row without its payload.
@(private = "file")
content_get_artifact_meta_sqlite :: proc(conn: ^Conn, artifact_id: string) -> (domain.Artifact, bool, domain.Domain_Error) {
	q := strings.concatenate({"SELECT ", ARTIFACT_SUMMARY_FIELDS, " FROM artifacts WHERE artifact_id = ?1;"}, context.temp_allocator)
	stmt, ok := version_prepare(conn, q)
	if !ok do return {}, false, version_db_error("artifact lookup failed")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, artifact_id)
	if sqlite3_step(stmt) != SQLITE_ROW do return {}, false, domain.domain_error(.Not_Found, "artifact not found")
	return artifact_summary_from_stmt(stmt), true, {}
}
