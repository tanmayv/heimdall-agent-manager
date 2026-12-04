package sqlite

import domain "odin_test:hub/domain"

// Match only the live directory/clone binding, not a historical work ref
// carried across a directory move. Two eligible rows mean no safe default.
WD_ACTION_PLACEMENT :: `
SELECT d.bridge_id, d.path, w.branch, d.destination_ref
FROM tasks t
JOIN task_work_refs w ON w.task_id=t.task_id
JOIN task_chain_directories d ON d.directory_id=w.directory_id AND d.chain_id=t.chain_id
    AND d.owner_user_id=t.owner_user_id AND d.bridge_id=w.bridge_id
JOIN vcs_clones c ON c.clone_id=w.clone_id AND c.bridge_id=d.bridge_id AND c.path=d.path
JOIN vcs_repos r ON r.repo_id=c.repo_id AND r.owner_user_id=t.owner_user_id AND r.provider='git'
JOIN bridges b ON b.bridge_id=d.bridge_id AND b.owner_user_id=t.owner_user_id
WHERE t.task_id=?2 AND t.owner_user_id=?1
LIMIT 2
`

wd_action_placement :: proc(ctx: rawptr, owner, task: string) -> (domain.Work_Action_Placement, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare((^Conn)(ctx),WD_ACTION_PLACEMENT,{owner,task})
	if err.code!=.None do return {},err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return {},wd_missing()
	case SQLITE_ROW:
		value := domain.Work_Action_Placement{wd_column(stmt,0),wd_column(stmt,1),wd_column(stmt,2),wd_column(stmt,3)}
		switch sqlite3_step(stmt) {
		case SQLITE_DONE: return value,{}
		case SQLITE_ROW: return {},domain.domain_error(.Conflict,"more than one ticket worktree is eligible")
		}
	}
	return {},wd_error("could not resolve ticket worktree")
}

wd_action_find :: proc(ctx: rawptr, key: domain.Work_Action_Receipt) -> (domain.Work_Action_Receipt, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare((^Conn)(ctx),`SELECT action,fingerprint,bridge_id,branch,target,requested_at,result_code,result_code IS NOT NULL
		FROM task_owner_actions WHERE task_id=? AND owner_user_id=? AND request_id=?`,{key.task,key.owner,key.request_id})
	if err.code!=.None do return {},false,err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return {},false,{}
	case SQLITE_ROW:
		value := key
		value.action,value.fingerprint=wd_column(stmt,0),wd_column(stmt,1)
		value.bridge,value.branch,value.target=wd_column(stmt,2),wd_column(stmt,3),wd_column(stmt,4)
		value.requested_at=sqlite3_column_int64(stmt,5)
		if sqlite3_column_int64(stmt,7)!=0 do value.result=wd_column(stmt,6)
		return value,true,{}
	}
	return {},false,wd_error("could not read ticket action receipt")
}

wd_action_reserve :: proc(ctx: rawptr, r: domain.Work_Action_Receipt) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	n, err := wd_exec((^Conn)(ctx),`INSERT INTO task_owner_actions
		(task_id,owner_user_id,request_id,action,fingerprint,bridge_id,branch,target,requested_at)
		SELECT task_id,owner_user_id,?,?,?,?,?,?,? FROM tasks WHERE task_id=? AND owner_user_id=?
		ON CONFLICT(task_id,owner_user_id,request_id) DO NOTHING`,
		r.request_id,r.action,r.fingerprint,r.bridge,r.branch,r.target,r.requested_at,r.task,r.owner)
	return n==1,err
}

wd_action_finish :: proc(ctx: rawptr, r: domain.Work_Action_Receipt, result: string) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	n, err := wd_exec((^Conn)(ctx),`UPDATE task_owner_actions SET result_code=?
		WHERE task_id=? AND owner_user_id=? AND request_id=? AND fingerprint=? AND result_code IS NULL`,
		result,r.task,r.owner,r.request_id,r.fingerprint)
	if err.code!=.None do return err
	if n!=1 do return wd_error("ticket action reservation could not be completed")
	return {}
}
