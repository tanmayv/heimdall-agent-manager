package sqlite

import "core:fmt"
import "core:strings"
import bootcache "odin_test:hub/bootcache"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Skill catalog repository (docs/plans/skills-catalog-and-usage.md §2.3).
// Every successful write to skills or skill_revisions bumps the bootstrap
// content epoch: the manifest cache is keyed on it (§4.1), and a missed bump
// would keep serving a bridge the stale manifest.

Skill_Repo_SQLite :: struct {
	conn: ^Conn,
}

new_skill_repository :: proc(impl: ^Skill_Repo_SQLite, conn: ^Conn) -> iface.Skill_Repository {
	impl.conn = conn
	return iface.Skill_Repository{
		ctx            = rawptr(impl),
		create         = skill_create_sqlite,
		get_by_slug    = skill_get_by_slug_sqlite,
		list           = skill_list_sqlite,
		add_revision   = skill_add_revision_sqlite,
		set_status     = skill_set_status_sqlite,
		get_revision   = skill_get_revision_sqlite,
		list_revisions = skill_list_revisions_sqlite,
	}
}

@(private = "file")
SKILL_COLUMNS :: `s.skill_id, s.owner_user_id, s.slug, s.source, s.source_ref, s.title, s.description,
	s.current_revision, s.status, s.created_by_instance_id, s.created_at, s.updated_at,
	(SELECT COUNT(*) FROM skill_installs i WHERE i.skill_id = s.skill_id) AS installs_total,
	(SELECT COUNT(*) FROM skill_installs i WHERE i.skill_id = s.skill_id AND i.enabled = 1) AS installs_enabled`

@(private = "file")
skill_repo_open :: proc(ctx: rawptr) -> (^Skill_Repo_SQLite, domain.Domain_Error) {
	impl := (^Skill_Repo_SQLite)(ctx)
	if impl == nil || impl.conn == nil || impl.conn.db == nil {
		return nil, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	}
	return impl, {}
}

@(private = "file")
skill_from_stmt :: proc(stmt: sqlite3_stmt) -> domain.Skill {
	return domain.Skill{
		skill_id               = column_text(stmt, 0),
		owner_user_id          = domain.User_ID(column_text(stmt, 1)),
		slug                   = column_text(stmt, 2),
		source                 = column_text(stmt, 3),
		source_ref             = column_text(stmt, 4),
		title                  = column_text(stmt, 5),
		description            = column_text(stmt, 6),
		current_revision       = sqlite3_column_int64(stmt, 7),
		status                 = column_text(stmt, 8),
		created_by_instance_id = column_text(stmt, 9),
		created_at             = column_text(stmt, 10),
		updated_at             = column_text(stmt, 11),
		installs_total         = int(sqlite3_column_int64(stmt, 12)),
		installs_enabled       = int(sqlite3_column_int64(stmt, 13)),
	}
}

@(private = "file")
skill_revision_from_stmt :: proc(stmt: sqlite3_stmt) -> domain.Skill_Revision {
	return domain.Skill_Revision{
		skill_id    = column_text(stmt, 0),
		revision    = sqlite3_column_int64(stmt, 1),
		title       = column_text(stmt, 2),
		description = column_text(stmt, 3),
		body        = column_text(stmt, 4),
		files       = column_text(stmt, 5),
		blob_hash   = column_text(stmt, 6),
		created_at  = column_text(stmt, 7),
	}
}

// skill_select_on reads one skill by a single-column predicate on an open conn.
@(private = "file")
skill_select_on :: proc(conn: ^Conn, owner: domain.User_ID, column, value: string) -> (domain.Skill, bool, domain.Domain_Error) {
	// Dynamic SQL is not NUL-terminated; hand SQLite a terminated copy.
	query := strings.clone_to_cstring(fmt.tprintf("SELECT %s FROM skills s WHERE s.owner_user_id = ? AND s.%s = ?;", SKILL_COLUMNS, column), context.temp_allocator)
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil) != SQLITE_OK {
		return {}, false, domain.domain_error(.Internal_Error, "failed to prepare skill get")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, value)
	switch sqlite3_step(stmt) {
	case SQLITE_ROW:
		return skill_from_stmt(stmt), true, {}
	case SQLITE_DONE:
		return {}, false, domain.domain_error(.Not_Found, "skill not found")
	}
	return {}, false, domain.domain_error(.Internal_Error, "failed to read skill")
}

@(private = "file")
skill_insert_revision_on :: proc(conn: ^Conn, rev: domain.Skill_Revision) -> domain.Domain_Error {
	query := `INSERT INTO skill_revisions (skill_id, revision, title, description, body, files, blob_hash, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?);`
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return domain.domain_error(.Internal_Error, "failed to prepare skill revision insert")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, rev.skill_id)
	sqlite3_bind_int64(stmt, 2, rev.revision)
	bind_text(stmt, 3, rev.title)
	bind_text(stmt, 4, rev.description)
	bind_text(stmt, 5, rev.body)
	bind_text(stmt, 6, rev.files)
	bind_text(stmt, 7, rev.blob_hash)
	bind_text(stmt, 8, rev.created_at)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}
	if rc & 0xff == SQLITE_CONSTRAINT do return domain.skill_error(.Conflict, domain.SKILL_ERROR_REVISION_CONFLICT, "skill revision already exists")
	return domain.domain_error(.Internal_Error, "failed to insert skill revision")
}

// skill_begin_write opens a write transaction on the shared connection, the
// same way the bot repository does: the repository write gate, then the
// connection mutex, then BEGIN IMMEDIATE. The returned guard and mutex must be
// released with skill_end_write.
@(private = "file")
Skill_Write_Scope :: struct {
	guard:     Repository_Tx_Guard,
	mutex:     rawptr,
	conn:      ^Conn,
	began:     bool,
	committed: bool,
}

@(private = "file")
skill_begin_write :: proc(conn: ^Conn) -> (scope: Skill_Write_Scope, err: domain.Domain_Error) {
	scope.guard = tx_repository_enter(.Write)
	scope.conn = conn
	scope.mutex = sqlite3_db_mutex(conn.db)
	sqlite3_mutex_enter(scope.mutex)
	if !exec(conn, "BEGIN IMMEDIATE;") do return scope, domain.domain_error(.Internal_Error, "failed to begin skill write")
	scope.began = true
	return scope, {}
}

@(private = "file")
skill_commit :: proc(scope: ^Skill_Write_Scope) -> domain.Domain_Error {
	if !exec(scope.conn, "COMMIT;") do return domain.domain_error(.Internal_Error, "failed to commit skill write")
	scope.committed = true
	return {}
}

@(private = "file")
skill_end_write :: proc(scope: ^Skill_Write_Scope) {
	if scope.began && !scope.committed do _ = exec(scope.conn, "ROLLBACK;")
	if scope.mutex != nil do sqlite3_mutex_leave(scope.mutex)
	tx_repository_leave(scope.guard)
}

skill_create_sqlite :: proc(ctx: rawptr, skill: domain.Skill, first: domain.Skill_Revision, max_per_owner: int) -> (domain.Skill, bool, domain.Domain_Error) {
	impl, open_err := skill_repo_open(ctx)
	if open_err.code != .None do return {}, false, open_err
	scope, begin_err := skill_begin_write(impl.conn)
	defer skill_end_write(&scope)
	if begin_err.code != .None do return {}, false, begin_err

	// Count and insert under one write transaction so concurrent creates cannot
	// both pass the cap. Archived skills count: archive is not delete (§5.5).
	if max_per_owner > 0 {
		count_sql := "SELECT COUNT(*) FROM skills WHERE owner_user_id = ?;"
		cs: sqlite3_stmt = nil
		if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(count_sql)), -1, &cs, nil) != SQLITE_OK {
			return {}, false, domain.domain_error(.Internal_Error, "failed to prepare skill count")
		}
		bind_text(cs, 1, string(skill.owner_user_id))
		count: i64 = -1
		if sqlite3_step(cs) == SQLITE_ROW do count = sqlite3_column_int64(cs, 0)
		sqlite3_finalize(cs)
		if count < 0 do return {}, false, domain.domain_error(.Internal_Error, "failed to count skills")
		if count >= i64(max_per_owner) {
			return {}, false, domain.skill_error(.Conflict, domain.SKILL_ERROR_LIMIT, fmt.tprintf("an owner can hold at most %d catalog skills", max_per_owner))
		}
	}

	query := `INSERT INTO skills (skill_id, owner_user_id, slug, source, source_ref, title, description,
		current_revision, status, created_by_instance_id, created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);`
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return {}, false, domain.domain_error(.Internal_Error, "failed to prepare skill insert")
	}
	bind_text(stmt, 1, skill.skill_id)
	bind_text(stmt, 2, string(skill.owner_user_id))
	bind_text(stmt, 3, skill.slug)
	bind_text(stmt, 4, skill.source)
	bind_text(stmt, 5, skill.source_ref)
	bind_text(stmt, 6, skill.title)
	bind_text(stmt, 7, skill.description)
	sqlite3_bind_int64(stmt, 8, skill.current_revision)
	bind_text(stmt, 9, skill.status)
	bind_text(stmt, 10, skill.created_by_instance_id)
	bind_text(stmt, 11, skill.created_at)
	bind_text(stmt, 12, skill.updated_at)
	rc := sqlite3_step(stmt)
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE {
		if rc & 0xff == SQLITE_CONSTRAINT do return {}, false, domain.skill_error(.Conflict, domain.SKILL_ERROR_SLUG_TAKEN, "a skill with this name already exists")
		return {}, false, domain.domain_error(.Internal_Error, "failed to insert skill")
	}
	if err := skill_insert_revision_on(impl.conn, first); err.code != .None do return {}, false, err
	saved, found, get_err := skill_select_on(impl.conn, skill.owner_user_id, "skill_id", skill.skill_id)
	if !found do return {}, false, get_err
	if err := skill_commit(&scope); err.code != .None do return {}, false, err
	bootcache.bump_content_epoch()
	return saved, true, {}
}

skill_get_by_slug_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, slug: string) -> (domain.Skill, bool, domain.Domain_Error) {
	// Mutations decide on this row; do not read another thread's uncommitted write.
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, open_err := skill_repo_open(ctx)
	if open_err.code != .None do return {}, false, open_err
	return skill_select_on(impl.conn, owner_user_id, "slug", slug)
}

skill_list_sqlite :: proc(ctx: rawptr, filter: domain.Skill_Filter) -> ([]domain.Skill, domain.Domain_Error) {
	impl, open_err := skill_repo_open(ctx)
	if open_err.code != .None do return nil, open_err
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "SELECT %s FROM skills s WHERE s.owner_user_id = ?", SKILL_COLUMNS)
	if filter.status != "" do strings.write_string(&b, " AND s.status = ?")
	if filter.source != "" do strings.write_string(&b, " AND s.source = ?")
	// Bounded by the per-owner cap (SKILL_CATALOG_PER_OWNER_MAX); no paging here.
	strings.write_string(&b, " ORDER BY s.slug ASC;")
	query := strings.clone_to_cstring(strings.to_string(b), context.temp_allocator)
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK {
		return nil, domain.domain_error(.Internal_Error, "failed to prepare skill list")
	}
	defer sqlite3_finalize(stmt)
	idx := 1
	bind_text(stmt, idx, string(filter.owner_user_id)); idx += 1
	if filter.status != "" { bind_text(stmt, idx, filter.status); idx += 1 }
	if filter.source != "" { bind_text(stmt, idx, filter.source); idx += 1 }
	out := make([dynamic]domain.Skill)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, domain.domain_error(.Internal_Error, "failed to list skills")
		append(&out, skill_from_stmt(stmt))
	}
	return out[:], {}
}

skill_add_revision_sqlite :: proc(ctx: rawptr, write: domain.Skill_Revision_Write) -> (domain.Skill, bool, domain.Domain_Error) {
	impl, open_err := skill_repo_open(ctx)
	if open_err.code != .None do return {}, false, open_err
	if write.revision.revision != write.expected_revision + 1 || write.revision.skill_id != write.skill_id {
		return {}, false, domain.domain_error(.Internal_Error, "skill revision write is inconsistent")
	}
	scope, begin_err := skill_begin_write(impl.conn)
	defer skill_end_write(&scope)
	if begin_err.code != .None do return {}, false, begin_err

	// Compare-and-set on current_revision: a concurrent edit makes this a no-op.
	query := `UPDATE skills SET current_revision = ?, title = ?, description = ?, updated_at = ?
		WHERE skill_id = ? AND owner_user_id = ? AND current_revision = ?;`
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return {}, false, domain.domain_error(.Internal_Error, "failed to prepare skill update")
	}
	sqlite3_bind_int64(stmt, 1, write.revision.revision)
	bind_text(stmt, 2, write.revision.title)
	bind_text(stmt, 3, write.revision.description)
	bind_text(stmt, 4, write.updated_at)
	bind_text(stmt, 5, write.skill_id)
	bind_text(stmt, 6, string(write.owner_user_id))
	sqlite3_bind_int64(stmt, 7, write.expected_revision)
	rc := sqlite3_step(stmt)
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE do return {}, false, domain.domain_error(.Internal_Error, "failed to update skill")
	if sqlite3_changes(impl.conn.db) == 0 {
		_, exists, _ := skill_select_on(impl.conn, write.owner_user_id, "skill_id", write.skill_id)
		if !exists do return {}, false, domain.domain_error(.Not_Found, "skill not found")
		return {}, false, domain.skill_error(.Conflict, domain.SKILL_ERROR_REVISION_CONFLICT, "the skill changed since expected_revision; reload and retry")
	}
	if err := skill_insert_revision_on(impl.conn, write.revision); err.code != .None do return {}, false, err
	saved, found, get_err := skill_select_on(impl.conn, write.owner_user_id, "skill_id", write.skill_id)
	if !found do return {}, false, get_err
	if err := skill_commit(&scope); err.code != .None do return {}, false, err
	bootcache.bump_content_epoch()
	return saved, true, {}
}

skill_set_status_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, skill_id, status, updated_at: string) -> (domain.Skill, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, open_err := skill_repo_open(ctx)
	if open_err.code != .None do return {}, false, open_err
	query := "UPDATE skills SET status = ?, updated_at = ? WHERE skill_id = ? AND owner_user_id = ?;"
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return {}, false, domain.domain_error(.Internal_Error, "failed to prepare skill status update")
	}
	bind_text(stmt, 1, status)
	bind_text(stmt, 2, updated_at)
	bind_text(stmt, 3, skill_id)
	bind_text(stmt, 4, string(owner_user_id))
	rc := sqlite3_step(stmt)
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE {
		if rc & 0xff == SQLITE_CONSTRAINT do return {}, false, domain.domain_error(.Validation_Failed, "invalid skill status")
		return {}, false, domain.domain_error(.Internal_Error, "failed to update skill status")
	}
	if sqlite3_changes(impl.conn.db) == 0 do return {}, false, domain.domain_error(.Not_Found, "skill not found")
	bootcache.bump_content_epoch()
	return skill_select_on(impl.conn, owner_user_id, "skill_id", skill_id)
}

skill_get_revision_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, skill_id: string, revision: i64) -> (domain.Skill_Revision, bool, domain.Domain_Error) {
	impl, open_err := skill_repo_open(ctx)
	if open_err.code != .None do return {}, false, open_err
	// The join keeps the read owner-scoped: a revision is only visible through
	// a skill its caller owns.
	query := `SELECT r.skill_id, r.revision, r.title, r.description, r.body, r.files, r.blob_hash, r.created_at
		FROM skill_revisions r JOIN skills s ON s.skill_id = r.skill_id
		WHERE r.skill_id = ? AND s.owner_user_id = ? AND r.revision = ?;`
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return {}, false, domain.domain_error(.Internal_Error, "failed to prepare skill revision get")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, skill_id)
	bind_text(stmt, 2, string(owner_user_id))
	sqlite3_bind_int64(stmt, 3, revision)
	switch sqlite3_step(stmt) {
	case SQLITE_ROW:
		return skill_revision_from_stmt(stmt), true, {}
	case SQLITE_DONE:
		return {}, false, domain.domain_error(.Not_Found, "skill revision not found")
	}
	return {}, false, domain.domain_error(.Internal_Error, "failed to read skill revision")
}

skill_list_revisions_sqlite :: proc(ctx: rawptr, owner_user_id: domain.User_ID, skill_id: string) -> ([]domain.Skill_Revision, domain.Domain_Error) {
	impl, open_err := skill_repo_open(ctx)
	if open_err.code != .None do return nil, open_err
	// Metadata only: the sealed text of each revision is read per revision.
	query := `SELECT r.skill_id, r.revision, '', '', '', '', r.blob_hash, r.created_at
		FROM skill_revisions r JOIN skills s ON s.skill_id = r.skill_id
		WHERE r.skill_id = ? AND s.owner_user_id = ? ORDER BY r.revision DESC;`
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return nil, domain.domain_error(.Internal_Error, "failed to prepare skill revision list")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, skill_id)
	bind_text(stmt, 2, string(owner_user_id))
	out := make([dynamic]domain.Skill_Revision)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, domain.domain_error(.Internal_Error, "failed to list skill revisions")
		append(&out, skill_revision_from_stmt(stmt))
	}
	return out[:], {}
}
