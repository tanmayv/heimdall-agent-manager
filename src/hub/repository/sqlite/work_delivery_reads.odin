package sqlite

import "core:strconv"
import "core:encoding/json"

import domain "odin_test:hub/domain"

WD_CHAIN_ROLLUP :: `
SELECT r.chain_id,r.pending_tasks,r.needs_integration,r.unknown,r.landed
FROM task_chains ch LEFT JOIN chain_work_rollup r ON r.chain_id=ch.chain_id AND r.owner_user_id=ch.owner_user_id
WHERE ch.chain_id=?2 AND ch.owner_user_id=?1
`

WD_HOME_ROLLUPS :: `
SELECT r.chain_id,r.pending_tasks,r.needs_integration,r.unknown,r.landed
FROM task_chains ch JOIN chain_work_rollup r ON r.chain_id=ch.chain_id AND r.owner_user_id=ch.owner_user_id
WHERE ch.owner_user_id=?1
`

// Start from the indexed owner-scoped chain even when it has no destinations.
WD_CHAIN_OVERVIEW :: `
SELECT r.chain_id,r.pending_tasks,r.needs_integration,r.unknown,r.landed,
       d.directory_id,d.destination_ref,tip.sha,
       strftime('%Y-%m-%dT%H:%M:%SZ',tip.fetched_at/1000,'unixepoch'),c.clone_id
FROM task_chains ch
LEFT JOIN chain_work_rollup r ON r.chain_id=ch.chain_id AND r.owner_user_id=ch.owner_user_id
LEFT JOIN task_chain_directories d ON d.chain_id=ch.chain_id AND d.owner_user_id=ch.owner_user_id
LEFT JOIN vcs_clones c ON c.bridge_id=d.bridge_id AND c.path=d.path
LEFT JOIN vcs_repos repo ON repo.repo_id=c.repo_id AND repo.owner_user_id=ch.owner_user_id
LEFT JOIN vcs_origin_tips tip ON tip.repo_id=repo.repo_id AND tip.destination_ref=d.destination_ref
WHERE ch.owner_user_id=?1 AND ch.chain_id=?2
ORDER BY d.directory_id
`

wd_home_rollups :: proc(ctx: rawptr, owner: string) -> (map[string]domain.Work_Rollup, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare((^Conn)(ctx),WD_HOME_ROLLUPS,{owner})
	if err.code != .None do return nil,err
	defer sqlite3_finalize(stmt)
	rows := make(map[string]domain.Work_Rollup,context.temp_allocator)
	rc := sqlite3_step(stmt)
	for ; rc == SQLITE_ROW; rc = sqlite3_step(stmt) {
		rows[wd_column(stmt,0)] = wd_read_rollup(stmt,1)
	}
	if rc != SQLITE_DONE do return nil,wd_error("could not read Home work rollups")
	return rows,{}
}

wd_chain_overview :: proc(ctx: rawptr, owner, chain: string) -> (value: domain.Work_Chain_Overview, err: domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, read_err := wd_prepare((^Conn)(ctx),WD_CHAIN_OVERVIEW,{owner,chain})
	if read_err.code != .None do return {},read_err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {},wd_missing()
	dirs := make([dynamic]domain.Work_Read_Directory,context.temp_allocator)
	if rc == SQLITE_ROW && wd_column(stmt,0) != "" do value.rollup = wd_read_rollup(stmt,1)
	for ; rc == SQLITE_ROW; rc = sqlite3_step(stmt) {
		id := wd_column(stmt,5)
		if id == "" do continue
		append(&dirs, domain.Work_Read_Directory{
			directory_id=id, destination_ref=wd_column(stmt,6), origin_sha=wd_column(stmt,7),
			fetched_at=wd_column(stmt,8), clone_id=sqlite3_column_int64(stmt,9),
		})
	}
	if rc != SQLITE_DONE do return {},wd_error("could not read work delivery overview")
	value.directories = dirs[:]
	return
}

WD_TASK_STATE :: `
SELECT t.task_id,t.title,t.state,s.bucket,t.created_at,t.workflow_run_id,
       i.task_id,i.title,i.state,o.task_id,o.title,o.state
FROM tasks t LEFT JOIN task_work_state s ON s.task_id=t.task_id AND s.owner_user_id=t.owner_user_id
LEFT JOIN work_integration_links forward ON forward.original_task_id=t.task_id
LEFT JOIN tasks i ON i.task_id=forward.integrate_task_id AND i.owner_user_id=t.owner_user_id AND i.chain_id=t.chain_id
LEFT JOIN work_integration_links reverse ON reverse.integrate_task_id=t.task_id
LEFT JOIN tasks o ON o.task_id=reverse.original_task_id AND o.owner_user_id=t.owner_user_id AND o.chain_id=t.chain_id
WHERE t.task_id=?2 AND t.owner_user_id=?1
`

WD_CHAIN_DIRECTORIES :: `
SELECT d.directory_id,d.destination_ref,tip.sha,
       strftime('%Y-%m-%dT%H:%M:%SZ',tip.fetched_at/1000,'unixepoch'),c.clone_id
FROM task_chain_directories d
LEFT JOIN vcs_clones c ON c.bridge_id=d.bridge_id AND c.path=d.path
LEFT JOIN vcs_repos r ON r.repo_id=c.repo_id AND r.owner_user_id=d.owner_user_id
LEFT JOIN vcs_origin_tips tip ON tip.repo_id=r.repo_id AND tip.destination_ref=d.destination_ref
WHERE d.chain_id=?2 AND d.owner_user_id=?1
ORDER BY d.directory_id
`

WD_REF_COLUMNS :: `
 w.clone_id,w.branch,w.base_sha,w.head_sha,w.effective_bucket,CASE WHEN NOT w.offline THEN w.cause END,
 CASE WHEN w.offline THEN w.flags & 2 ELSE w.flags END,w.offline,
 CASE WHEN w.reported_at>0 THEN strftime('%Y-%m-%dT%H:%M:%SZ',w.reported_at,'unixepoch') END,
 c.bridge_id,coalesce(nullif(b.label,''),c.bridge_id),d.destination_ref,r.provider,w.directory_id,
 tip.sha,strftime('%Y-%m-%dT%H:%M:%SZ',tip.fetched_at/1000,'unixepoch'),w.base_source,p.head_sha,w.submitted_dest_sha
`

// A directory can move without moving the work ref. Its saved clone owns
// the repo association for this ref; only the directory header uses the
// current bridge/path. The configured destination survives a path/bridge move.
WD_REF_LOOKUPS :: `
LEFT JOIN task_work_refs w ON w.task_id=t.task_id
LEFT JOIN vcs_clones c ON c.clone_id=w.clone_id
LEFT JOIN bridges b ON b.bridge_id=c.bridge_id AND b.owner_user_id=t.owner_user_id
LEFT JOIN task_chain_directories d ON d.directory_id=w.directory_id AND d.owner_user_id=t.owner_user_id AND d.chain_id=t.chain_id
LEFT JOIN vcs_repos r ON r.repo_id=c.repo_id AND r.owner_user_id=t.owner_user_id
LEFT JOIN vcs_origin_tips tip ON tip.repo_id=r.repo_id AND tip.destination_ref=d.destination_ref
LEFT JOIN task_work_checkpoints p ON p.task_id=w.task_id AND p.event_id=w.submitted_event_id
 AND p.event_id>0 AND p.stage='done'
`

WD_DELIVERY_ROWS :: "SELECT t.task_id,t.title,t.state,s.bucket,t.created_at,t.workflow_run_id," + WD_REF_COLUMNS + `
FROM tasks t
LEFT JOIN task_work_state s ON s.task_id=t.task_id AND s.owner_user_id=t.owner_user_id
` + WD_REF_LOOKUPS + `
WHERE t.owner_user_id=?1 AND t.chain_id=?2 AND t.task_id>=?3
  AND (t.task_id>?3 OR (w.clone_id,w.branch)>(?4,?5))
ORDER BY t.task_id,w.clone_id,w.branch LIMIT ?6
`

WD_TASK_REFS :: "SELECT " + WD_REF_COLUMNS + `
FROM tasks t
` + WD_REF_LOOKUPS + `
WHERE t.owner_user_id=?1 AND t.task_id=?2 AND (w.clone_id,w.branch)>(?3,?4)
ORDER BY w.clone_id,w.branch LIMIT ?5
`

WD_CHECKPOINTS :: `
SELECT p.stage,coalesce(nullif(b.label,''),c.bridge_id),p.clone_id,p.branch,p.head_sha,p.bucket,
       strftime('%Y-%m-%dT%H:%M:%SZ',p.recorded_at/1000,'unixepoch'),p.submitted_commits
FROM task_work_checkpoints p
JOIN tasks t ON t.task_id=p.task_id AND t.owner_user_id=?1
JOIN vcs_clones c ON c.clone_id=p.clone_id
JOIN bridges b ON b.bridge_id=c.bridge_id AND b.owner_user_id=?1
WHERE p.task_id=?2 ORDER BY p.recorded_at DESC,p.event_id DESC,p.release_id DESC,p.stage DESC,p.clone_id DESC,p.branch DESC LIMIT 200
`

WD_PENDING_CHAINS :: `
SELECT c.chain_id,c.title,c.status,c.updated_at,r.pending_tasks,r.needs_integration,r.unknown,r.landed,r.updated_at
FROM chain_work_rollup r INDEXED BY idx_chain_work_pending
JOIN task_chains c ON c.chain_id=r.chain_id AND c.owner_user_id=r.owner_user_id
WHERE r.owner_user_id=?1 AND r.pending_tasks>0 AND (r.updated_at,r.chain_id)<(?2,?3)
ORDER BY r.updated_at DESC,r.chain_id DESC LIMIT ?4
`

WD_PENDING_TASKS :: `
SELECT t.task_id,t.title,t.state,s.bucket,t.created_at,t.workflow_run_id
FROM task_work_state s INDEXED BY idx_task_work_state_pending
JOIN tasks t ON t.task_id=s.task_id AND t.owner_user_id=s.owner_user_id AND t.chain_id=s.chain_id
WHERE s.owner_user_id=?1 AND s.chain_id=?2 AND s.bucket>1 AND s.task_id>?3
ORDER BY s.task_id LIMIT ?4
`

wd_read_rollup :: proc(stmt: sqlite3_stmt, offset: i32) -> domain.Work_Rollup {
	return {
		pending_tasks=int(sqlite3_column_int64(stmt,offset)),
		needs_integration=int(sqlite3_column_int64(stmt,offset+1)),
		unknown=int(sqlite3_column_int64(stmt,offset+2)),
		landed=int(sqlite3_column_int64(stmt,offset+3)),
	}
}

wd_bucket_text :: proc(bucket: int) -> string {
	labels := [?]string{"landed","no_work","unknown","not_landed","unpushed","uncommitted","needs_integration"}
	if bucket >= 0 && bucket < len(labels) do return labels[bucket]
	return "unknown"
}
wd_cause_text :: proc(cause: int) -> string {
	labels := [?]string{"","conflict","diverged","push_rejected","stale_base","wrong_base"}
	if cause >= 0 && cause < len(labels) do return labels[cause]
	return ""
}
wd_read_task :: proc(stmt: sqlite3_stmt) -> domain.Work_Read_Task {
	id := wd_column(stmt,0)
	bucket := ""
	if wd_column(stmt,3)!="" do bucket = wd_bucket_text(int(sqlite3_column_int64(stmt,3)))
	return {task_id=id,title=wd_column(stmt,1),state=wd_column(stmt,2),bucket=bucket,created_at=wd_column(stmt,4),workflow_run_id=wd_column(stmt,5)}
}
wd_read_ref :: proc(stmt: sqlite3_stmt, i: i32) -> domain.Work_Read_Ref {
	flags := sqlite3_column_int64(stmt,i+6)
	return {
		clone_id=sqlite3_column_int64(stmt,i),branch=wd_column(stmt,int(i+1)),
		base_sha=wd_column(stmt,int(i+2)),head_sha=wd_column(stmt,int(i+3)),
		bucket=wd_bucket_text(int(sqlite3_column_int64(stmt,i+4))),cause=wd_cause_text(int(sqlite3_column_int64(stmt,i+5))),
		landed_local=flags&1 != 0,stale_base_possible=flags&2 != 0,offline=sqlite3_column_int64(stmt,i+7)!=0,
		reported_at=wd_column(stmt,int(i+8)),bridge_id=wd_column(stmt,int(i+9)),
		device=wd_column(stmt,int(i+10)),destination_ref=wd_column(stmt,int(i+11)),provider=wd_column(stmt,int(i+12)),directory_id=wd_column(stmt,int(i+13)),
		origin_sha=wd_column(stmt,int(i+14)),origin_fetched_at=wd_column(stmt,int(i+15)),
		base_source=wd_base_source_text(sqlite3_column_int64(stmt,i+16)),
		submitted_head_sha=wd_column(stmt,int(i+17)),submitted_dest_sha=wd_column(stmt,int(i+18)),
	}
}

wd_chain_delivery :: proc(ctx: rawptr, owner, chain: string, page: domain.Work_Page_Request) -> (value: domain.Work_Chain_Delivery, next: domain.Work_Page, err: domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	args := [?]WD_Arg{owner,chain}
	rollup, read_err := wd_prepare(conn, WD_CHAIN_ROLLUP, args[:])
	if read_err.code != .None do return {},{},read_err
	rc := sqlite3_step(rollup)
	if rc != SQLITE_ROW {
		sqlite3_finalize(rollup)
		if rc == SQLITE_DONE do return {},{},wd_missing()
		return {},{},wd_error("could not read work delivery rollup")
	}
	if wd_column(rollup,0)!="" do value.rollup=wd_read_rollup(rollup,1)
	sqlite3_finalize(rollup)

	dirs, dirs_err := wd_prepare(conn, WD_CHAIN_DIRECTORIES, args[:])
	if dirs_err.code != .None do return {},{},dirs_err
	defer sqlite3_finalize(dirs)
	directories := make([dynamic]domain.Work_Read_Directory,context.temp_allocator)
	for rc=sqlite3_step(dirs); rc==SQLITE_ROW; rc=sqlite3_step(dirs) {
		append(&directories,domain.Work_Read_Directory{
			directory_id=wd_column(dirs,0),destination_ref=wd_column(dirs,1),origin_sha=wd_column(dirs,2),
			fetched_at=wd_column(dirs,3),clone_id=sqlite3_column_int64(dirs,4),
		})
	}
	if rc!=SQLITE_DONE do return {},{},wd_error("could not read work delivery directories")
	value.directories=directories[:]

	row_args := [?]WD_Arg{owner,chain,page.id,page.clone_id,page.branch,i64(page.limit+1)}
	stmt, rows_err := wd_prepare(conn,WD_DELIVERY_ROWS,row_args[:])
	if rows_err.code!=.None do return {},{},rows_err
	defer sqlite3_finalize(stmt)
	items := make([dynamic]domain.Work_Read_Task,context.temp_allocator)
	refs := make([dynamic]domain.Work_Read_Ref,context.temp_allocator)
	last: domain.Work_Page
	n := 0
	for rc=sqlite3_step(stmt); rc==SQLITE_ROW; rc=sqlite3_step(stmt) {
		if n==page.limit {
			next=last
			break
		}
		id := wd_column(stmt,0)
		if len(items)==0 || items[len(items)-1].task_id!=id {
			if len(items)>0 do items[len(items)-1].refs=refs[:]
			append(&items,wd_read_task(stmt))
			refs=make([dynamic]domain.Work_Read_Ref,context.temp_allocator)
		}
		last={id=id}
		if sqlite3_column_int64(stmt,6)!=0 {
			ref := wd_read_ref(stmt,6)
			append(&refs,ref)
			last.clone_id=ref.clone_id
			last.branch=ref.branch
		}
		n+=1
	}
	if rc!=SQLITE_DONE && rc!=SQLITE_ROW do return {},{},wd_error("could not read work delivery rows")
	if len(items)>0 do items[len(items)-1].refs=refs[:]
	value.items=items[:]
	return
}

wd_task_delivery :: proc(ctx: rawptr, owner, task: string, page: domain.Work_Page_Request) -> (value: domain.Work_Task_Delivery, next: domain.Work_Page, err: domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	args := [?]WD_Arg{owner,task}
	stmt, read_err := wd_prepare(conn,WD_TASK_STATE,args[:])
	if read_err.code!=.None do return {},{},read_err
	rc := sqlite3_step(stmt)
	if rc!=SQLITE_ROW {
		sqlite3_finalize(stmt)
		if rc==SQLITE_DONE do return {},{},wd_missing()
		return {},{},wd_error("could not read task work state")
	}
	value.task=wd_read_task(stmt)
	if id := wd_column(stmt,6); id != "" {
		value.integrate_task = domain.Work_Linked_Task{id, wd_column(stmt,7), wd_column(stmt,8)}
	}
	if id := wd_column(stmt,9); id != "" {
		value.original_task = domain.Work_Linked_Task{id, wd_column(stmt,10), wd_column(stmt,11)}
	}
	sqlite3_finalize(stmt)
	ref_args := [?]WD_Arg{owner,task,page.clone_id,page.branch,i64(page.limit+1)}
	refs_stmt, refs_err := wd_prepare(conn,WD_TASK_REFS,ref_args[:])
	if refs_err.code!=.None do return {},{},refs_err
	defer sqlite3_finalize(refs_stmt)
	refs := make([dynamic]domain.Work_Read_Ref,context.temp_allocator)
	for rc=sqlite3_step(refs_stmt); rc==SQLITE_ROW; rc=sqlite3_step(refs_stmt) {
		if len(refs)==page.limit {
			last := refs[len(refs)-1]
			next={id=task,clone_id=last.clone_id,branch=last.branch}
			break
		}
		append(&refs,wd_read_ref(refs_stmt,0))
	}
	if rc!=SQLITE_DONE && rc!=SQLITE_ROW do return {},{},wd_error("could not read task work refs")
	value.task.refs=refs[:]

	history_stmt, history_err := wd_prepare(conn,WD_CHECKPOINTS,args[:])
	if history_err.code!=.None do return {},{},history_err
	defer sqlite3_finalize(history_stmt)
	history := make([dynamic]domain.Work_Read_Checkpoint,context.temp_allocator)
	for rc=sqlite3_step(history_stmt); rc==SQLITE_ROW; rc=sqlite3_step(history_stmt) {
		evidence: Maybe(domain.Work_Submitted_Commits)
		if raw := wd_column(history_stmt,7); raw!="" {
			parsed: domain.Work_Submitted_Commits
			if json.unmarshal_string(raw,&parsed,allocator=context.temp_allocator)==nil do evidence=parsed
		}
		append(&history,domain.Work_Read_Checkpoint{
			submitted_commits=evidence,
			stage=wd_column(history_stmt,0),device=wd_column(history_stmt,1),clone_id=sqlite3_column_int64(history_stmt,2),
			branch=wd_column(history_stmt,3),head_sha=wd_column(history_stmt,4),
			bucket=wd_bucket_text(int(sqlite3_column_int64(history_stmt,5))),recorded_at=wd_column(history_stmt,6),
		})
	}
	if rc!=SQLITE_DONE do return {},{},wd_error("could not read work delivery checkpoints")
	value.checkpoints=history[:]
	return
}

wd_pending_chains :: proc(ctx: rawptr, owner: string, page: domain.Work_Page_Request) -> ([]domain.Work_Pending_Chain, domain.Work_Page, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	at: i64 = max(i64)
	if page.at!="" {
		parsed, ok := strconv.parse_i64(page.at)
		if !ok do return nil,{},domain.domain_error(.Validation_Failed,"invalid pending chain cursor")
		at=parsed
	}
	args := [?]WD_Arg{owner,at,page.id,i64(page.limit+1)}
	stmt, err := wd_prepare(conn,WD_PENDING_CHAINS,args[:])
	if err.code!=.None do return nil,{},err
	defer sqlite3_finalize(stmt)
	rows := make([dynamic]domain.Work_Pending_Chain,context.temp_allocator)
	next: domain.Work_Page
	last: domain.Work_Page
	rc: i32
	for rc=sqlite3_step(stmt); rc==SQLITE_ROW; rc=sqlite3_step(stmt) {
		if len(rows)==page.limit {
			next=last
			break
		}
		id := wd_column(stmt,0)
		append(&rows,domain.Work_Pending_Chain{id,wd_column(stmt,1),wd_column(stmt,2),wd_column(stmt,3),wd_read_rollup(stmt,4)})
		last={id=id,at=wd_column(stmt,8)}
	}
	if rc!=SQLITE_DONE && rc!=SQLITE_ROW do return nil,{},wd_error("could not read pending chains")
	return rows[:],next,{}
}
wd_pending_tasks :: proc(ctx: rawptr, owner, chain: string, page: domain.Work_Page_Request) -> ([]domain.Work_Read_Task, domain.Work_Page, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	args := [?]WD_Arg{owner,chain,page.id,i64(page.limit+1)}
	stmt, err := wd_prepare(conn,WD_PENDING_TASKS,args[:])
	if err.code!=.None do return nil,{},err
	defer sqlite3_finalize(stmt)
	rows := make([dynamic]domain.Work_Read_Task,context.temp_allocator)
	next: domain.Work_Page
	rc: i32
	for rc=sqlite3_step(stmt); rc==SQLITE_ROW; rc=sqlite3_step(stmt) {
		if len(rows)==page.limit {
			next={id=rows[len(rows)-1].task_id}
			break
		}
		append(&rows,wd_read_task(stmt))
	}
	if rc!=SQLITE_DONE && rc!=SQLITE_ROW do return nil,{},wd_error("could not read pending tasks")
	return rows[:],next,{}
}

wd_base_source_text :: proc(source: i64) -> string {
	switch source {
	case 1: return "origin_fetched"
	case 2: return "remote_tracking_fallback"
	}
	return "manual"
}
