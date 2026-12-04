package sqlite

import "core:c"
import "core:strings"
import "core:encoding/json"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

new_work_delivery_repository :: proc(conn: ^Conn) -> iface.Work_Delivery_Repository {
	return {ctx=conn, report=wd_report, register=wd_register, link_integration=wd_link_integration, inventory=wd_inventory,
		find_worktree=wd_find_worktree, checkpoint=wd_checkpoint,
		action_placement=wd_action_placement, action_find=wd_action_find, action_reserve=wd_action_reserve, action_finish=wd_action_finish,
		chain_delivery=wd_chain_delivery, task_delivery=wd_task_delivery, directory_details=wd_directory_details,
		home_rollups=wd_home_rollups, chain_overview=wd_chain_overview,
		pending_chains=wd_pending_chains,pending_tasks=wd_pending_tasks,groups=wd_groups,group_page=wd_group_page}
}

WD_Arg :: union {string, i64}
wd_error :: proc(message: string) -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, message)
}
wd_missing :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Not_Found, "work delivery scope not found")
}
wd_prepare :: proc(conn: ^Conn, sql: cstring, args: []WD_Arg) -> (sqlite3_stmt, domain.Domain_Error) {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, sql, -1, &stmt, nil) != SQLITE_OK do return nil, wd_error("could not prepare work delivery query")
	for arg, i in args {
		switch v in arg {
		case string: bind_text(stmt, i+1, v)
		case i64: sqlite3_bind_int64(stmt, c.int(i+1), v)
		}
	}
	return stmt, {}
}
wd_exec :: proc(conn: ^Conn, sql: cstring, args: ..WD_Arg) -> (int, domain.Domain_Error) {
	stmt, err := wd_prepare(conn, sql, args)
	if err.code != .None do return 0, err
	defer sqlite3_finalize(stmt)
	rc, changes := step_changes(conn.db, stmt)
	if rc != SQLITE_DONE do return 0, wd_error("could not apply work delivery query")
	return changes, {}
}

wd_column :: proc(stmt: sqlite3_stmt, index: int) -> string {
	return strings.clone(column_text_unowned(stmt,index), context.temp_allocator)
}

WD_DIRECTORY :: `
SELECT d.chain_id, d.path, d.destination_ref, coalesce(c.clone_id,0),
       coalesce(r.repo_key,''), coalesce(r.provider,''), coalesce(k.revision,0)
FROM task_chain_directories d
JOIN task_chains ch ON ch.chain_id=d.chain_id AND ch.owner_user_id=d.owner_user_id
LEFT JOIN wd_inventory_keys k ON k.owner=d.owner_user_id AND k.bridge=d.bridge_id
  AND k.directory=d.directory_id AND k.task='' AND k.branch='' AND k.removed=0
LEFT JOIN vcs_clones c ON c.bridge_id=d.bridge_id AND c.path=d.path
LEFT JOIN vcs_repos r ON r.repo_id=c.repo_id AND r.owner_user_id=d.owner_user_id
WHERE d.directory_id=? AND d.owner_user_id=? AND d.bridge_id=?
`

// A path scope (migration 314) reports for explicit-path registrations of one
// chain on one clone. It has no directory row and no configured destination.
WD_PATH_SCOPE :: `
SELECT ch.chain_id, c.path, '', c.clone_id, r.repo_key, r.provider, k.revision
FROM wd_inventory_keys k
JOIN vcs_clones c ON c.clone_id=k.clone AND c.bridge_id=k.bridge
JOIN vcs_repos r ON r.repo_id=c.repo_id AND r.owner_user_id=k.owner
JOIN bridges b ON b.bridge_id=c.bridge_id AND b.owner_user_id=k.owner
JOIN task_chains ch ON ch.owner_user_id=k.owner AND ch.chain_id=substr(k.directory,length('wdpath:'||k.clone||':')+1)
WHERE k.directory=?1 AND k.owner=?2 AND k.bridge=?3 AND k.task='' AND k.branch='' AND k.removed=0
`

// Every row must name an explicit-path registration of that chain and clone.
WD_VALIDATE_PATH_SCOPE :: `
SELECT 1
FROM json_each(?1) j
LEFT JOIN wd_path_ref_bindings w ON w.task_id=j.value->>'task_id' AND w.owner_user_id=?2 AND w.chain_id=?3
 AND w.clone_id=?4 AND w.branch=j.value->>'branch'
WHERE w.task_id IS NULL
LIMIT 1
`

// A report is validated before it can write anything. Use the current
// managed ref's membership key, not the bridge-wide watermark, so unrelated
// inventory changes do not invalidate a pending batch.
WD_VALIDATE_SCOPE :: `
SELECT CASE WHEN w.directory_id=?5 AND (w.creation_id<>'' OR coalesce(j.value->>'submitted_event_id',0)>0) AND coalesce(k.revision>?6,1)
       THEN 2 ELSE 1 END
FROM json_each(?1) j
LEFT JOIN tasks t ON t.task_id=j.value->>'task_id' AND t.owner_user_id=?2 AND t.chain_id=?3
LEFT JOIN task_work_refs w ON w.task_id=t.task_id AND w.clone_id=?4 AND w.branch=j.value->>'branch'
LEFT JOIN wd_inventory_keys k ON (w.creation_id<>'' OR coalesce(j.value->>'submitted_event_id',0)>0)
  AND k.owner=?2 AND k.bridge=?7
  AND k.directory=?5 AND k.task=w.task_id AND k.branch=w.branch AND k.clone=w.clone_id AND k.removed=0
WHERE t.task_id IS NULL OR (w.directory_id IS NOT NULL AND w.directory_id<>?5)
 OR ((w.creation_id<>'' OR coalesce(j.value->>'submitted_event_id',0)>0) AND (coalesce(k.revision>?6,1)
     OR (j.value->>'base_sha'<>'' AND w.base_sha<>j.value->>'base_sha')))
LIMIT 1
`

WD_ORIGIN :: `
INSERT INTO vcs_origin_tips(repo_id,destination_ref,sha,fetched_at)
SELECT repo_id,?2,?3,?4 FROM vcs_clones WHERE clone_id=?1
ON CONFLICT(repo_id,destination_ref) DO UPDATE SET sha=excluded.sha,fetched_at=excluded.fetched_at
WHERE fetched_at<excluded.fetched_at
`

// JSON is produced by the validated, typed report, never copied from the wire.
// Materializing the affected rows keeps a snapshot of pre-report terminal state.
WD_OBSERVATIONS :: `
WITH observed AS MATERIALIZED (
  SELECT t.task_id,j.value->>'branch' AS branch,j.value->>'base_sha' AS base_sha,
         j.value->>'head_sha' AS head_sha,
         CASE WHEN w.submitted_event_id>0 THEN
           CASE WHEN j.value->>'submitted_bucket'='landed' THEN 0
                WHEN j.value->>'submitted_bucket'='not_landed' THEN 3 ELSE 2 END
         ELSE CASE j.value->>'bucket'
           WHEN 'landed' THEN 0 WHEN 'no_work' THEN 1 WHEN 'unknown' THEN 2
           WHEN 'not_landed' THEN 3 WHEN 'unpushed' THEN 4 WHEN 'uncommitted' THEN 5 ELSE 6 END END AS bucket,
         CASE WHEN w.submitted_event_id>0 THEN 0 ELSE CASE j.value->>'cause'
           WHEN 'conflict' THEN 1 WHEN 'diverged' THEN 2 WHEN 'push_rejected' THEN 3
           WHEN 'stale_base' THEN 4 WHEN 'wrong_base' THEN 5 ELSE 0 END END AS cause,
         CASE WHEN w.submitted_event_id>0 THEN 0 ELSE (j.value->>'landed_local')+2*(j.value->>'stale_base_possible') END AS flags,
         coalesce(j.value->>'submitted_dest_sha','') AS submitted_dest_sha
  FROM json_each(?1) j
  CROSS JOIN tasks t ON t.task_id=j.value->>'task_id' AND t.owner_user_id=?2 AND t.chain_id=?3
  LEFT JOIN task_work_state s ON s.task_id=t.task_id
  LEFT JOIN task_work_refs w ON w.task_id=t.task_id AND w.clone_id=?4 AND w.branch=j.value->>'branch'
  WHERE coalesce(w.submitted_event_id,0)=coalesce(j.value->>'submitted_event_id',0)
  AND (w.submitted_event_id>0 OR s.bucket IS NULL OR (s.bucket<>0 AND (s.bucket<>1 OR t.state<>'done')))
  AND (coalesce(j.value->>'submitted_dest_sha','')='' OR EXISTS (
    SELECT 1 FROM task_work_checkpoints p
    WHERE p.task_id=w.task_id AND p.event_id=w.submitted_event_id AND p.event_id>0 AND p.stage='done'
      AND json_extract(p.submitted_commits,'$.state')='complete'
  ))
)
INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,bridge_id,submitted_dest_sha)
SELECT task_id,?4,nullif(?5,''),branch,base_sha,head_sha,bucket,cause,flags,unixepoch(),(SELECT bridge_id FROM vcs_clones WHERE clone_id=?4),submitted_dest_sha
FROM observed WHERE true
ON CONFLICT(task_id,clone_id,branch) DO UPDATE SET
  base_sha=coalesce(nullif(task_work_refs.base_sha,''),excluded.base_sha),
  head_sha=excluded.head_sha,bucket=excluded.bucket,cause=excluded.cause,flags=excluded.flags,offline=0,submitted_dest_sha=excluded.submitted_dest_sha,
  reported_at=CASE WHEN
    task_work_refs.reported_at=0 OR (task_work_refs.base_sha='' AND excluded.base_sha<>'') OR task_work_refs.head_sha<>excluded.head_sha
    OR task_work_refs.bucket<>excluded.bucket OR task_work_refs.cause<>excluded.cause OR task_work_refs.flags<>excluded.flags
    OR task_work_refs.submitted_dest_sha<>excluded.submitted_dest_sha
    THEN excluded.reported_at ELSE task_work_refs.reported_at END
WHERE task_work_refs.directory_id IS excluded.directory_id AND (
  task_work_refs.reported_at=0 OR (task_work_refs.base_sha='' AND excluded.base_sha<>'') OR task_work_refs.head_sha<>excluded.head_sha
  OR task_work_refs.bucket<>excluded.bucket OR task_work_refs.cause<>excluded.cause
  OR task_work_refs.flags<>excluded.flags OR task_work_refs.offline<>0
  OR task_work_refs.submitted_dest_sha<>excluded.submitted_dest_sha)
RETURNING task_id
`

// Exactly one indexed worst-ref seek for each distinct task changed by the
// report. No task or rollup is updated for intermediate per-ref buckets.
WD_REFRESH_TASK_STATES :: `
INSERT INTO task_work_state(task_id,owner_user_id,chain_id,bucket)
SELECT t.task_id,t.owner_user_id,t.chain_id,
       (SELECT effective_bucket FROM task_work_refs WHERE task_id=t.task_id ORDER BY effective_bucket DESC LIMIT 1)
FROM json_each(?1) ids CROSS JOIN tasks t
WHERE t.task_id=ids.value AND t.owner_user_id=?2 AND (?3='' OR t.chain_id=?3)
ON CONFLICT(task_id) DO UPDATE SET bucket=excluded.bucket
WHERE task_work_state.bucket<>excluded.bucket
`

wd_refresh_task_states :: proc(conn: ^Conn, owner, chain: string, tasks: []string) -> domain.Domain_Error {
	if len(tasks)==0 do return {}
	data, marshal_err:=json.marshal(tasks,allocator=context.temp_allocator)
	if marshal_err!=nil do return wd_error("could not encode changed delivery tasks")
	_,err:=wd_exec(conn,WD_REFRESH_TASK_STATES,string(data),owner,chain)
	return err
}

wd_apply_observations :: proc(conn: ^Conn, rows, owner, chain: string, clone: i64, directory: string) -> domain.Domain_Error {
	args := [?]WD_Arg{rows,owner,chain,clone,directory}
	stmt,err:=wd_prepare(conn,WD_OBSERVATIONS,args[:])
	if err.code!=.None do return err
	tasks:=make([dynamic]string,context.temp_allocator)
	seen:=make(map[string]bool,context.temp_allocator)
	rc:=sqlite3_step(stmt)
	for rc==SQLITE_ROW {
		task:=wd_column(stmt,0)
		if !(task in seen) {
			seen[task]=true
			append(&tasks,task)
		}
		rc=sqlite3_step(stmt)
	}
	sqlite3_finalize(stmt)
	if rc!=SQLITE_DONE do return wd_error("could not apply work delivery observations")
	return wd_refresh_task_states(conn,owner,chain,tasks[:])
}

WD_INTEGRATION_EVENTS :: `
INSERT OR IGNORE INTO work_integration_events(task_id,head_sha,dest_sha,cause)
SELECT t.task_id,j.value->>'head_sha',j.value->>'dest_sha',
       CASE j.value->>'cause' WHEN 'conflict' THEN 1 WHEN 'diverged' THEN 2
         WHEN 'push_rejected' THEN 3 WHEN 'stale_base' THEN 4 ELSE 5 END
FROM json_each(?1) j
CROSS JOIN tasks t ON t.task_id=j.value->>'task_id' AND t.owner_user_id=?2 AND t.chain_id=?3
LEFT JOIN task_work_state s ON s.task_id=t.task_id
WHERE j.value->>'bucket'='needs_integration' AND coalesce(j.value->>'submitted_event_id',0)=0
  AND NOT EXISTS (SELECT 1 FROM task_work_refs w WHERE w.task_id=t.task_id AND w.clone_id=?4
                  AND w.branch=j.value->>'branch' AND w.submitted_event_id>0)
  AND (s.bucket IS NULL OR (s.bucket<>0 AND (s.bucket<>1 OR t.state<>'done')))
RETURNING task_id, head_sha, dest_sha, cause
`

wd_integration_events :: proc(conn: ^Conn, rows, owner, chain: string, clone: i64, batch: ^domain.Work_Integration_Batch) -> domain.Domain_Error {
	args := [?]WD_Arg{rows, owner, chain, clone}
	stmt, err := wd_prepare(conn, WD_INTEGRATION_EVENTS, args[:])
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	events := make([dynamic]domain.Work_Integration_Event, context.temp_allocator)
	rc := sqlite3_step(stmt)
	for ; rc == SQLITE_ROW; rc = sqlite3_step(stmt) {
		append(&events, domain.Work_Integration_Event{
			task_id=wd_column(stmt,0), head_sha=wd_column(stmt,1), dest_sha=wd_column(stmt,2),
			cause=wd_cause_text(int(sqlite3_column_int64(stmt,3))),
		})
	}
	if rc != SQLITE_DONE do return wd_error("could not record work integration events")
	batch^ = {chain_id=chain, events=events[:]}
	return {}
}

WD_RECOUNT :: `
SELECT coalesce(sum(bucket>1),0),coalesce(sum(bucket=6),0),coalesce(sum(bucket=2),0),coalesce(sum(bucket=0),0),count(*)
FROM task_work_state WHERE owner_user_id=? AND chain_id=?
`

WD_REPAIR :: `
INSERT INTO chain_work_rollup(owner_user_id,chain_id,pending_tasks,needs_integration,unknown,landed,updated_at)
SELECT ?1,?2,?3,?4,?5,?6,unixepoch()
WHERE ?7>0 OR EXISTS(SELECT 1 FROM chain_work_rollup WHERE chain_id=?2 AND owner_user_id=?1)
ON CONFLICT(chain_id) DO UPDATE SET
  pending_tasks=excluded.pending_tasks,needs_integration=excluded.needs_integration,
  unknown=excluded.unknown,landed=excluded.landed,updated_at=excluded.updated_at
WHERE owner_user_id=?1 AND (pending_tasks,needs_integration,unknown,landed)<>(?3,?4,?5,?6)
`

wd_recount :: proc(conn: ^Conn, owner, chain: string) -> domain.Domain_Error {
	args := [?]WD_Arg{owner,chain}
	stmt, err := wd_prepare(conn, WD_RECOUNT, args[:])
	if err.code != .None do return err
	if sqlite3_step(stmt) != SQLITE_ROW {
		sqlite3_finalize(stmt)
		return wd_error("could not recount work delivery")
	}
	pending, integration := sqlite3_column_int64(stmt,0), sqlite3_column_int64(stmt,1)
	unknown, landed := sqlite3_column_int64(stmt,2), sqlite3_column_int64(stmt,3)
	tracked := sqlite3_column_int64(stmt,4)
	sqlite3_finalize(stmt)
	_, err = wd_exec(conn, WD_REPAIR, owner,chain,pending,integration,unknown,landed,tracked)
	return err
}

wd_report :: proc(ctx: rawptr, owner, bridge: string, r: domain.Work_Report, fetched_at: i64, integration: ^domain.Work_Integration_Batch) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	if !outbox_uow_owns(conn) do return wd_error("work delivery report requires a unit of work")
	path_scope := strings.has_prefix(r.directory_id, domain.WORK_PATH_SCOPE_PREFIX)
	args := [?]WD_Arg{r.directory_id,owner,bridge}
	scope: cstring = WD_PATH_SCOPE if path_scope else WD_DIRECTORY
	stmt, err := wd_prepare(conn, scope, args[:])
	if err.code != .None do return err
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		sqlite3_finalize(stmt)
		if rc == SQLITE_DONE do return wd_missing()
		return wd_error("could not read work delivery directory")
	}
	chain := wd_column(stmt,0)
	path := wd_column(stmt,1)
	destination := wd_column(stmt,2)
	clone := sqlite3_column_int64(stmt,3)
	stored_key := wd_column(stmt,4)
	stored_provider := wd_column(stmt,5)
	binding_revision := sqlite3_column_int64(stmt,6)
	sqlite3_finalize(stmt)
	// Fence the directory itself even when this checkout has not reported
	// anything or the affected ref is absent at the new path.
	if r.inventory_revision > 0 && r.inventory_revision < binding_revision {
		return domain.domain_error(.Conflict, "work delivery report predates the current directory binding")
	}
	key := r.repo.remote_url_norm if r.repo.remote_url_norm != "" else r.repo.root_sha
	if (destination != "" && destination != r.destination_ref) || (clone != 0 && (stored_key != key || stored_provider != r.repo.provider)) {
		return domain.domain_error(.Conflict, "work delivery repo or destination differs from the configured directory")
	}
	rows: string
	if len(r.rows) > 0 {
		body, marshal_err := json.marshal(r.rows, allocator=context.temp_allocator)
		if marshal_err != nil do return wd_error("could not encode work delivery rows")
		rows = string(body)
		row_args := [?]WD_Arg{rows,owner,chain,clone,r.directory_id,r.inventory_revision,bridge}
		validate: cstring = WD_VALIDATE_PATH_SCOPE if path_scope else WD_VALIDATE_SCOPE
		check, check_err := wd_prepare(conn, validate, row_args[:4] if path_scope else row_args[:])
		if check_err.code != .None do return check_err
		rc = sqlite3_step(check)
		stale := rc == SQLITE_ROW && sqlite3_column_int64(check,0)==2
		sqlite3_finalize(check)
		if stale do return domain.domain_error(.Conflict,"work delivery report predates the current ref inventory")
		if rc == SQLITE_ROW do return wd_missing()
		if rc != SQLITE_DONE do return wd_error("could not validate work delivery scope")
	}
	if clone == 0 {
		_, err = wd_exec(conn, "INSERT OR IGNORE INTO vcs_repos(owner_user_id,repo_key,provider) VALUES(?,?,?)",owner,key,r.repo.provider)
		if err.code != .None do return err
		clone_args := [?]WD_Arg{owner,key,r.repo.provider,bridge,path}
		insert, insert_err := wd_prepare(conn,`INSERT INTO vcs_clones(repo_id,bridge_id,path)
		  SELECT repo_id,?4,?5 FROM vcs_repos WHERE owner_user_id=?1 AND repo_key=?2 AND provider=?3
		  RETURNING clone_id`,clone_args[:])
		if insert_err.code != .None do return insert_err
		if sqlite3_step(insert) != SQLITE_ROW {
			sqlite3_finalize(insert)
			return wd_error("could not create work delivery clone")
		}
		clone = sqlite3_column_int64(insert,0)
		rc = sqlite3_step(insert)
		sqlite3_finalize(insert)
		if rc != SQLITE_DONE do return wd_error("could not finish work delivery clone")
	}
	if destination == "" && !path_scope {
		_, err = wd_exec(conn,"UPDATE task_chain_directories SET destination_ref=?1 WHERE directory_id=?2 AND owner_user_id=?3 AND bridge_id=?4",r.destination_ref,r.directory_id,owner,bridge)
		if err.code != .None do return err
	}
	if tip, has_tip := r.origin_tip.?; has_tip {
		_, err = wd_exec(conn, WD_ORIGIN,clone,r.destination_ref,tip.sha,fetched_at)
		if err.code != .None do return err
	}
	if len(r.rows) > 0 {
		err = wd_integration_events(conn,rows,owner,chain,clone,integration)
		if err.code != .None do return err
		err = wd_apply_observations(conn,rows,owner,chain,clone,"" if path_scope else r.directory_id)
		if err.code != .None do return err
	}
	if r.kind == "full_snapshot" {
		if recount_err := wd_recount(conn,owner,chain); recount_err.code != .None do return recount_err
		return wd_repair_group_attributes(conn,owner,chain)
	}
	return {}
}

// Resolve the current directory mapping identically for a registration and
// its no-op check. Historical clones on the same bridge are not candidates.
WD_REGISTER_SCOPE :: `
FROM tasks t
JOIN task_chain_directories d ON d.directory_id=?4 AND d.chain_id=t.chain_id AND d.owner_user_id=t.owner_user_id
JOIN vcs_clones c ON c.bridge_id=d.bridge_id AND c.path=d.path
JOIN vcs_repos r ON r.repo_id=c.repo_id AND r.owner_user_id=t.owner_user_id
`

WD_REGISTER :: `
INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,manual,base_source,bridge_id)
SELECT t.task_id,c.clone_id,d.directory_id,?5,?6,?7,2,0,CASE WHEN ?9=2 THEN 2 ELSE 0 END,0,?8,?9,c.bridge_id
` + WD_REGISTER_SCOPE + `
LEFT JOIN task_work_state s ON s.task_id=t.task_id
WHERE t.task_id=?3 AND t.owner_user_id=?1 AND d.bridge_id=?2
  AND (s.bucket IS NULL OR (s.bucket<>0 AND (s.bucket<>1 OR t.state<>'done')))
ON CONFLICT(task_id,clone_id,branch) DO UPDATE SET base_sha=coalesce(nullif(excluded.base_sha,''),task_work_refs.base_sha),manual=1
WHERE task_work_refs.directory_id=excluded.directory_id
  AND (excluded.base_sha='' OR task_work_refs.base_sha IN ('',excluded.base_sha))
  AND excluded.manual=1
  AND (task_work_refs.manual=0 OR (task_work_refs.base_sha='' AND excluded.base_sha<>''))
`

// An authenticated bridge can roll a managed ref to a new lifetime only
// by naming the immediately preceding creation. Later scanner reports still
// cannot alter the base or provenance inside that lifetime.
WD_REGISTER_CREATED :: `
INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,base_source,bridge_id,creation_id)
SELECT t.task_id,c.clone_id,d.directory_id,?5,?6,?6,2,0,CASE WHEN ?7=2 THEN 2 ELSE 0 END,0,?7,c.bridge_id,?9
` + WD_REGISTER_SCOPE + `
WHERE t.task_id=?3 AND t.owner_user_id=?1 AND d.bridge_id=?2 AND t.state NOT IN ('done','cancelled')
  AND (?8='' OR EXISTS(SELECT 1 FROM task_work_refs prior
       WHERE prior.task_id=t.task_id AND prior.clone_id=c.clone_id AND prior.branch=?5
         AND prior.directory_id=d.directory_id AND prior.creation_id=?8))
ON CONFLICT(task_id,clone_id,branch) DO UPDATE SET
  base_sha=excluded.base_sha,head_sha=excluded.head_sha,bucket=2,cause=0,flags=excluded.flags,offline=0,
  reported_at=0,base_source=excluded.base_source,creation_id=excluded.creation_id
WHERE task_work_refs.directory_id=excluded.directory_id AND task_work_refs.creation_id=?8
  AND (?8<>'' OR task_work_refs.base_sha IN ('',excluded.base_sha))
`

WD_REGISTER_CREATED_REPLAY :: `
SELECT w.creation_id=?7 AND w.base_sha=?6
` + WD_REGISTER_SCOPE + `
JOIN task_work_refs w ON w.task_id=t.task_id AND w.clone_id=c.clone_id AND w.branch=?5 AND w.directory_id=d.directory_id
WHERE t.task_id=?3 AND t.owner_user_id=?1 AND d.bridge_id=?2
`

WD_REGISTER_REPLAY :: `
SELECT ?6='' OR w.base_sha=?6
` + WD_REGISTER_SCOPE + `
JOIN task_work_refs w ON w.task_id=t.task_id AND w.clone_id=c.clone_id AND w.branch=?5 AND w.directory_id=d.directory_id
WHERE t.task_id=?3 AND t.owner_user_id=?1 AND d.bridge_id=?2
`

wd_register :: proc(ctx: rawptr, owner, bridge, task: string, r: domain.Work_Registration) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	if !outbox_uow_owns(conn) do return wd_error("work branch registration requires a unit of work")
	if r.path != "" do return wd_register_path(conn, owner, bridge, task, r)
	source: i64
	switch r.base_source {
	case "origin_fetched": source = 1
	case "remote_tracking_fallback": source = 2
	}
	automatic := r.creation_id != ""
	changes: int
	err: domain.Domain_Error
	if automatic {
		changes,err=wd_exec(conn,WD_REGISTER_CREATED,owner,bridge,task,r.directory_id,r.branch,r.base_sha,source,r.previous_creation_id,r.creation_id)
	} else {
		changes,err=wd_exec(conn,WD_REGISTER,owner,bridge,task,r.directory_id,r.branch,r.base_sha,"",i64(1),i64(0))
	}
	if err.code != .None do return err
	if changes > 0 do return wd_refresh_task_states(conn,owner,"",[]string{task})
	args := [?]WD_Arg{owner,bridge,task,r.directory_id,r.branch,r.base_sha,r.creation_id}
	replay: cstring = WD_REGISTER_CREATED_REPLAY if automatic else WD_REGISTER_REPLAY
	stmt, check_err := wd_prepare(conn,replay,args[:] if automatic else args[:6])
	if check_err.code != .None do return check_err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_ROW:
		if sqlite3_column_int64(stmt,0)!=0 do return {}
		return domain.domain_error(.Conflict,"branch already has a different base or creation identity")
	case SQLITE_DONE: return wd_missing()
	}
	return wd_error("could not verify work branch registration")
}
