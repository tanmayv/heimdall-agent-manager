package sqlite

import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"

WD_REGISTER_PATH_CLONE :: `
INSERT INTO vcs_clones(repo_id,bridge_id,path)
SELECT r.repo_id,?2,?3 FROM vcs_repos r
WHERE r.owner_user_id=?1 AND r.repo_key=?4 AND r.provider='git'
ON CONFLICT(bridge_id,path) DO NOTHING
`

WD_REGISTER_PATH :: `
INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,manual,base_source,bridge_id)
SELECT t.task_id,c.clone_id,NULL,?5,?6,'',2,0,0,0,1,0,c.bridge_id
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
JOIN task_work_refs w INDEXED BY idx_work_refs_task_bridge_manual ON w.task_id=t.task_id AND w.bridge_id=?3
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

// Probe candidate identities using the clone key and the ref PK. Each
// path/branch spelling contributes at most one row. Without either key, cap
// the task/bridge index at two before touching the clone or directory tables.
// An unresolved historical sibling is not proof that another copy is current.
WD_CHECKPOINT_PROBE_CLONE :: `
  SELECT w.* FROM vcs_clones c
  CROSS JOIN task_work_refs w ON w.task_id=?2 AND w.clone_id=c.clone_id
  WHERE c.bridge_id=?3 AND c.path IN (?4,?9)
`
WD_CHECKPOINT_PROBE_BRIDGE :: `
  SELECT w.* FROM task_work_refs w INDEXED BY idx_work_refs_task_bridge_branch
  WHERE w.task_id=?2 AND w.bridge_id=?3
`
WD_CHECKPOINT_BRANCH :: " AND w.branch IN (?5,'refs/heads/'||?5)"
WD_CHECKPOINT_PREFIX :: "WITH eligible AS MATERIALIZED ("
WD_CHECKPOINT_SUFFIX :: `
  LIMIT 2
)
INSERT INTO task_work_checkpoints(task_id,clone_id,branch,stage,recorded_at,head_sha,bucket,event_id,release_id,submitted_commits,creation_id)
SELECT candidate.task_id,candidate.clone_id,candidate.branch,?6,?7,coalesce(nullif(?8,''),candidate.head_sha),candidate.effective_bucket,?10,?11,
       CASE WHEN ?12='' THEN NULL WHEN ?13=candidate.base_sha OR ?13='' THEN ?12
            ELSE '{"state":"unavailable","base_sha":"","commits":[]}' END,
       candidate.creation_id
FROM eligible candidate
JOIN tasks t ON t.task_id=candidate.task_id AND t.owner_user_id=?1
JOIN vcs_clones c ON c.clone_id=candidate.clone_id AND c.bridge_id=?3
JOIN bridges b ON b.bridge_id=c.bridge_id AND b.owner_user_id=?1
LEFT JOIN task_chain_directories d ON d.directory_id=candidate.directory_id
WHERE (SELECT count(*) FROM eligible)=1
  AND (candidate.directory_id IS NULL OR (d.path=c.path AND d.bridge_id=?3))
ON CONFLICT DO NOTHING
`
WD_CHECKPOINT_EXACT :: WD_CHECKPOINT_PREFIX + WD_CHECKPOINT_PROBE_CLONE + WD_CHECKPOINT_BRANCH + WD_CHECKPOINT_SUFFIX
WD_CHECKPOINT_CLONE :: WD_CHECKPOINT_PREFIX + WD_CHECKPOINT_PROBE_CLONE + WD_CHECKPOINT_SUFFIX
WD_CHECKPOINT_BRANCH_ONLY :: WD_CHECKPOINT_PREFIX + WD_CHECKPOINT_PROBE_BRIDGE + WD_CHECKPOINT_BRANCH + WD_CHECKPOINT_SUFFIX
WD_CHECKPOINT_BRIDGE :: WD_CHECKPOINT_PREFIX + WD_CHECKPOINT_PROBE_BRIDGE + WD_CHECKPOINT_SUFFIX

// Missing evidence for the approved event is intentionally missing history,
// never evidence inherited from an earlier submission.
WD_CHECKPOINT_DONE :: `
INSERT INTO task_work_checkpoints(task_id,clone_id,branch,stage,recorded_at,head_sha,bucket,event_id,submitted_commits,creation_id)
SELECT p.task_id,p.clone_id,p.branch,'done',?3,p.head_sha,coalesce(w.effective_bucket,p.bucket),p.event_id,
       p.submitted_commits,p.creation_id
FROM task_work_checkpoints p
JOIN tasks t ON t.task_id=p.task_id AND t.owner_user_id=?1
LEFT JOIN task_work_refs w ON w.task_id=p.task_id AND w.clone_id=p.clone_id AND w.branch=p.branch
WHERE p.task_id=?2 AND p.stage='submit' AND p.event_id=?4 AND p.event_id>0
ON CONFLICT DO NOTHING
RETURNING submitted_commits IS NOT NULL
`

WD_ACCEPT_SUBMISSION :: `
UPDATE task_work_refs AS w
SET submitted_event_id=?2,submitted_dest_sha='',bucket=2,cause=0,flags=0,reported_at=0
FROM task_work_checkpoints p
WHERE p.task_id=?1 AND p.event_id=?2 AND p.stage='done' AND p.submitted_commits IS NOT NULL
  AND w.task_id=p.task_id AND w.clone_id=p.clone_id AND w.branch=p.branch AND w.creation_id=p.creation_id
  AND w.submitted_event_id<>?2
`

wd_checkpoint :: proc(ctx: rawptr, input: domain.Work_Checkpoint_Input) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	if !outbox_uow_owns(conn) do return wd_error("work checkpoint requires a unit of work")
	if input.stage == "done" {
		if input.event_id<=0 do return {}
		stmt,err := wd_prepare(conn,WD_CHECKPOINT_DONE,{input.owner,input.task,input.at,input.event_id})
		if err.code!=.None do return err
		rc := sqlite3_step(stmt)
		has_evidence := rc==SQLITE_ROW && sqlite3_column_int64(stmt,0)!=0
		if rc==SQLITE_ROW do rc=sqlite3_step(stmt)
		sqlite3_finalize(stmt)
		if rc!=SQLITE_DONE do return wd_error("could not record accepted delivery checkpoint")
		if !has_evidence do return {}
		accepted,accept_err := wd_exec(conn,WD_ACCEPT_SUBMISSION,input.task,input.event_id)
		if accept_err.code!=.None || accepted==0 do return accept_err
		return wd_refresh_task_states(conn,input.owner,"",{input.task})
	}
	if input.stage=="lease_end" && input.release_id=="" do return wd_error("work-claim release requires its claim ID")
	branch := strings.trim_prefix(input.branch,"refs/heads/")
	// The submit event may be valid even without a usable Git worktree.
	// Only a head tied to an identified ref can become approved evidence.
	if input.stage=="submit" && (input.head=="" || input.path=="" || branch=="") do return {}
	alternate := ""
	if branch==fmt.tprintf("heimdall/%s",input.task) {
		suffix := fmt.tprintf("/.heimdall/worktrees/%s",input.task)
		if strings.has_suffix(input.path,suffix) do alternate=strings.trim_suffix(input.path,suffix)
	}
	sql: cstring
	if input.path!="" {
		sql=WD_CHECKPOINT_EXACT if branch!="" else WD_CHECKPOINT_CLONE
	} else {
		sql=WD_CHECKPOINT_BRANCH_ONLY if branch!="" else WD_CHECKPOINT_BRIDGE
	}
	_,err := wd_exec(conn,sql,input.owner,input.task,input.bridge,input.path,branch,input.stage,input.at,input.head,alternate,input.event_id,input.release_id,input.submitted_commits_json,input.submitted_base)
	return err
}
