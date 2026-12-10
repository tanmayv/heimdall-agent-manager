package sqlite

import domain "odin_test:hub/domain"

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
