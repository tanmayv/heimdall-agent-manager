package sqlite

import domain "odin_test:hub/domain"

WD_LINK_INTEGRATION :: `
INSERT INTO work_integration_links(original_task_id, integrate_task_id)
SELECT t.task_id, i.task_id
FROM tasks t CROSS JOIN tasks i
WHERE t.task_id=?3 AND i.task_id=?4
  AND t.owner_user_id=?1 AND i.owner_user_id=?1 AND t.chain_id=?2 AND i.chain_id=?2
ON CONFLICT DO NOTHING
`

WD_LINK_INTEGRATION_REPLAY :: `
SELECT l.integrate_task_id
FROM tasks i LEFT JOIN work_integration_links l ON l.original_task_id=?3
WHERE i.task_id=?4 AND i.owner_user_id=?1 AND i.chain_id=?2
`

wd_link_integration :: proc(ctx: rawptr, owner, chain, original, integrate: string) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	if !outbox_uow_owns(conn) do return wd_error("integration link requires a unit of work")
	changed, err := wd_exec(conn, WD_LINK_INTEGRATION, owner, chain, original, integrate)
	if err.code != .None || changed != 0 do return err

	args := [?]WD_Arg{owner, chain, original, integrate}
	stmt, read_err := wd_prepare(conn, WD_LINK_INTEGRATION_REPLAY, args[:])
	if read_err.code != .None do return read_err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return wd_missing()
	case SQLITE_ROW:
		if column_text_unowned(stmt,0) == integrate do return {}
		return domain.domain_error(.Conflict, "one of the tasks already has a different integration link")
	}
	return wd_error("could not check integration link")
}
