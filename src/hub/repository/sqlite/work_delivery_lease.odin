package sqlite

import domain "odin_test:hub/domain"

WD_REGISTER_PATH_CLONE :: `
INSERT INTO vcs_clones(repo_id,bridge_id,path)
SELECT r.repo_id,?2,?3 FROM vcs_repos r
WHERE r.owner_user_id=?1 AND r.repo_key=?4 AND r.provider='git'
ON CONFLICT(bridge_id,path) DO NOTHING
`

WD_REGISTER_PATH :: `
INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,manual,base_source)
SELECT t.task_id,c.clone_id,NULL,?5,?6,'',2,0,0,0,1,0
FROM tasks t
JOIN vcs_clones c ON c.bridge_id=?2 AND c.path=?3
JOIN vcs_repos r ON r.repo_id=c.repo_id AND r.owner_user_id=t.owner_user_id AND r.repo_key=?4 AND r.provider='git'
LEFT JOIN task_work_state s ON s.task_id=t.task_id
WHERE t.task_id=?7 AND t.owner_user_id=?1
  AND (s.bucket IS NULL OR (s.bucket<>0 AND (s.bucket<>1 OR t.state<>'done')))
ON CONFLICT(task_id,clone_id,branch) DO UPDATE SET base_sha=excluded.base_sha
WHERE task_work_refs.base_sha='' AND excluded.base_sha<>'' AND task_work_refs.manual=1
`

WD_REGISTER_PATH_REPLAY :: `
SELECT ?6='' OR w.base_sha=?6
FROM tasks t
JOIN vcs_clones c ON c.bridge_id=?2 AND c.path=?3
JOIN vcs_repos r ON r.repo_id=c.repo_id AND r.owner_user_id=t.owner_user_id AND r.repo_key=?4 AND r.provider='git'
JOIN task_work_refs w ON w.task_id=t.task_id AND w.clone_id=c.clone_id AND w.branch=?5
WHERE t.task_id=?7 AND t.owner_user_id=?1
`

wd_register_path :: proc(conn: ^Conn, owner, bridge, task: string, r: domain.Work_Registration) -> domain.Domain_Error {
	key := r.repo.remote_url_norm if r.repo.remote_url_norm != "" else r.repo.root_sha
	if _, err := wd_exec(conn,"INSERT OR IGNORE INTO vcs_repos(owner_user_id,repo_key,provider) VALUES(?,?,'git')",owner,key); err.code!=.None do return err
	if _, err := wd_exec(conn,WD_REGISTER_PATH_CLONE,owner,bridge,r.path,key); err.code!=.None do return err
	changes, err := wd_exec(conn,WD_REGISTER_PATH,owner,bridge,r.path,key,r.branch,r.base_sha,task)
	if err.code != .None do return err
	if changes > 0 do return wd_refresh_task_states(conn,owner,"",[]string{task})
	args := [?]WD_Arg{owner,bridge,r.path,key,r.branch,r.base_sha,task}
	stmt, check := wd_prepare(conn,WD_REGISTER_PATH_REPLAY,args[:])
	if check.code != .None do return check
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_ROW:
		if sqlite3_column_int64(stmt,0)!=0 do return {}
		return domain.domain_error(.Conflict,"branch already has a different base")
	case SQLITE_DONE: return wd_missing()
	}
	return wd_error("could not verify explicit-path registration")
}

// An ambiguous registration is not evidence of the actual worktree.
// The caller continues down the submit precedence ladder in that case.
WD_FIND_WORKTREE :: `
SELECT c.path,w.branch,w.base_sha
FROM tasks t
JOIN task_work_refs w ON w.task_id=t.task_id
JOIN vcs_clones c ON c.clone_id=w.clone_id AND c.bridge_id=?3
JOIN bridges b ON b.bridge_id=c.bridge_id AND b.owner_user_id=?1
WHERE t.owner_user_id=?1 AND t.task_id=?2 AND w.manual=1
LIMIT 2
`

wd_find_worktree :: proc(ctx: rawptr, owner, task, bridge: string) -> (domain.Work_Ref_Placement, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	args := [?]WD_Arg{owner,task,bridge}
	stmt, err := wd_prepare((^Conn)(ctx),WD_FIND_WORKTREE,args[:])
	if err.code!=.None do return {},err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return {},{}
	case SQLITE_ROW:
		value := domain.Work_Ref_Placement{wd_column(stmt,0),wd_column(stmt,1),wd_column(stmt,2)}
		switch sqlite3_step(stmt) {
		case SQLITE_DONE: return value,{}
		case SQLITE_ROW: return {},{}
		}
	}
	return {},wd_error("could not resolve registered worktree")
}

// One statement, operating on the selected task and bridge's ref only.
// Without a path (e.g. a process disappeared), capture the latest known ref
// rather than probing Git. An explicit worktree head supersedes scanner lag.
WD_CHECKPOINT_REF :: `
WITH eligible AS MATERIALIZED (
  SELECT w.task_id,w.clone_id,w.branch,w.head_sha,w.effective_bucket AS bucket
  FROM tasks t
  JOIN task_work_refs w ON w.task_id=t.task_id
  JOIN vcs_clones c ON c.clone_id=w.clone_id AND c.bridge_id=?3
  JOIN bridges b ON b.bridge_id=c.bridge_id AND b.owner_user_id=?1
  LEFT JOIN task_chain_directories d ON d.directory_id=w.directory_id
  WHERE t.task_id=?2 AND t.owner_user_id=?1
  AND ((w.directory_id IS NULL AND (?4='' OR ?4=c.path))
       OR (d.path=c.path AND d.bridge_id=?3 AND
           (?4='' OR ?4=c.path OR ?4=rtrim(c.path,'/')||'/.heimdall/worktrees/'||t.task_id)))
  AND (?5='' OR w.branch=?5 OR w.branch='refs/heads/'||?5)
  LIMIT 2
)
INSERT INTO task_work_checkpoints(task_id,clone_id,branch,stage,recorded_at,head_sha,bucket)
SELECT task_id,clone_id,branch,?6,?7,coalesce(nullif(?8,''),head_sha),bucket
FROM eligible WHERE (SELECT count(*) FROM eligible)=1
ON CONFLICT DO NOTHING
`

// Done may be decided by a reviewer on a different bridge. Use the submit
// checkpoint's provenance, not the review lease's placement.
WD_CHECKPOINT_DONE :: `
INSERT INTO task_work_checkpoints(task_id,clone_id,branch,stage,recorded_at,head_sha,bucket)
SELECT p.task_id,p.clone_id,p.branch,'done',?3,p.head_sha,coalesce(w.effective_bucket,p.bucket)
FROM task_work_checkpoints p
JOIN tasks t ON t.task_id=p.task_id AND t.owner_user_id=?1
LEFT JOIN task_work_refs w ON w.task_id=p.task_id AND w.clone_id=p.clone_id AND w.branch=p.branch
WHERE p.task_id=?2 AND p.stage='submit'
ORDER BY p.recorded_at DESC,p.clone_id,p.branch LIMIT 1
ON CONFLICT DO NOTHING
`

wd_checkpoint :: proc(ctx: rawptr, input: domain.Work_Checkpoint_Input) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	if !outbox_uow_owns(conn) do return wd_error("work checkpoint requires a unit of work")
	if input.stage == "done" {
		_,err := wd_exec(conn,WD_CHECKPOINT_DONE,input.owner,input.task,input.at)
		return err
	}
	_,err := wd_exec(conn,WD_CHECKPOINT_REF,input.owner,input.task,input.bridge,input.path,input.branch,input.stage,input.at,input.head)
	return err
}
