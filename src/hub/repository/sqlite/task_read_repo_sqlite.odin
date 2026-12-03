package sqlite

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

taskchain_comment_rollups_sqlite :: proc(ctx: rawptr, chain: domain.Task_Chain_ID, owner: domain.User_ID, with_preview: bool) -> (map[domain.Task_ID]domain.Task_Comment_Summary, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	query := "SELECT task_id, COUNT(*) FROM task_comments WHERE task_id IN (SELECT task_id FROM tasks WHERE chain_id=? AND owner_user_id=?2) AND owner_user_id=?2 GROUP BY task_id;"
	if with_preview {
		// One indexed newest-row lookup per task with comments, inside the
		// statement. Preserve the single-task tie breaker without loading bodies
		// of older comments or ranking rows by their body.
		query = `WITH counts AS (
			SELECT task_id, COUNT(*) AS n FROM task_comments WHERE task_id IN (SELECT task_id FROM tasks WHERE chain_id=?1 AND owner_user_id=?2) AND owner_user_id=?2 GROUP BY task_id
		)
		SELECT counts.task_id, counts.n, c.author_agent_instance_id, c.body, c.created_at
		FROM counts JOIN task_comments c ON c.comment_id=(
			SELECT comment_id FROM task_comments latest WHERE latest.task_id=counts.task_id AND latest.owner_user_id=?2
			ORDER BY created_at DESC, comment_id DESC LIMIT 1
		);`
	}
	stmt, err := prepare(impl, query, "chain comment rollups")
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(chain)); bind_text(stmt, 2, string(owner))
	out := make(map[domain.Task_ID]domain.Task_Comment_Summary)
	for sqlite3_step(stmt) == SQLITE_ROW {
		row := domain.Task_Comment_Summary{count = int(sqlite3_column_int64(stmt, 1))}
		if with_preview {
			row.last_comment_author = column_text(stmt, 2)
			row.last_comment_preview = comment_preview(column_text(stmt, 3))
			row.last_comment_at = column_text(stmt, 4)
		}
		out[domain.Task_ID(column_text(stmt, 0))] = row
	}
	return out, {}
}

taskchain_read_members_sqlite :: proc(ctx: rawptr, chain: domain.Task_Chain_ID, owner: domain.User_ID) -> ([]iface.Chain_Member_Read_Row, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	// A member can be attached to another chain or have no live instance.
	// The owner predicates preserve the checks in get_instance/get_agent.
	stmt, err := prepare(impl, `SELECT m.chain_id, m.agent_instance_id, m.agent_id, m.owner_user_id, m.role, m.created_at,
			i.display_name, a.name, i.runtime_status, i.activity_status
		FROM task_chain_members m
		LEFT JOIN agent_instances i ON i.agent_instance_id=m.agent_instance_id AND i.owner_user_id=m.owner_user_id
		LEFT JOIN agents a ON a.agent_id=m.agent_id AND a.owner_user_id=m.owner_user_id
		WHERE m.chain_id=? AND m.owner_user_id=? ORDER BY m.created_at ASC;`, "chain member read")
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(chain)); bind_text(stmt, 2, string(owner))
	out := make([dynamic]iface.Chain_Member_Read_Row)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, iface.Chain_Member_Read_Row{
			member = member_from_stmt(stmt), instance_name = column_text(stmt, 6), agent_name = column_text(stmt, 7),
			runtime_status = column_text(stmt, 8), activity_status = column_text(stmt, 9),
		})
	}
	return out[:], {}
}

workflow_current_states_sqlite :: proc(ctx: rawptr, chain: domain.Task_Chain_ID, owner: domain.User_ID) -> (map[domain.Workflow_Run_ID]string, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	stmt, err := prepare(impl, `SELECT r.run_id, e.state
		FROM workflow_runs r JOIN workflow_run_executions e ON e.run_id=r.run_id AND e.owner_user_id=r.owner_user_id
			AND e.execution_no=r.current_execution_no
		WHERE r.chain_id=? AND r.owner_user_id=?;`, "current workflow states")
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(chain)); bind_text(stmt, 2, string(owner))
	out := make(map[domain.Workflow_Run_ID]string)
	for sqlite3_step(stmt) == SQLITE_ROW do out[domain.Workflow_Run_ID(column_text(stmt, 0))] = column_text(stmt, 1)
	return out, {}
}

taskchain_coordinator_summaries_sqlite :: proc(ctx: rawptr, owner: domain.User_ID) -> (map[string]iface.Chain_Coordinator_Summary, domain.Domain_Error) {
	impl := (^Taskchain_Repo_SQLite)(ctx)
	stmt, err := prepare(impl, `SELECT c.chain_id, COALESCE(NULLIF(c.coordinator_agent_instance_id,''),m.agent_instance_id,''),
			CASE WHEN trim(COALESCE(i.display_name,'')) <> '' THEN i.display_name ELSE a.name END
		FROM task_chains c
		LEFT JOIN task_chain_members m ON m.rowid=(
			SELECT rowid FROM task_chain_members WHERE chain_id=c.chain_id AND owner_user_id=c.owner_user_id AND role='coordinator'
				AND substr(agent_instance_id,1,4)<>'agt_' ORDER BY created_at LIMIT 1
		)
		LEFT JOIN agent_instances i ON i.agent_instance_id=COALESCE(NULLIF(c.coordinator_agent_instance_id,''),m.agent_instance_id)
			AND i.owner_user_id=c.owner_user_id
		LEFT JOIN agents a ON a.agent_id=COALESCE(NULLIF(m.agent_id,''),i.agent_id) AND a.owner_user_id=c.owner_user_id
		WHERE c.owner_user_id=?;`, "chain coordinator summaries")
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	out := make(map[string]iface.Chain_Coordinator_Summary)
	for sqlite3_step(stmt) == SQLITE_ROW {
		out[column_text(stmt, 0)] = {instance_id = column_text(stmt, 1), name = column_text(stmt, 2)}
	}
	return out, {}
}
