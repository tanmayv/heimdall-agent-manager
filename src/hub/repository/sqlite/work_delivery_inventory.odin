package sqlite

import domain "odin_test:hub/domain"

WD_INVENTORY_CLOCK :: `SELECT revision FROM wd_inventory_clock WHERE owner=?1 AND bridge=?2`
WD_INVENTORY_FIELDS :: `
SELECT k.revision,k.directory,k.task,k.branch,k.removed,
       CASE WHEN k.task='' THEN coalesce(d.path,p.path) END,
       CASE WHEN k.task='' THEN d.destination_ref END,
       CASE WHEN k.task='' THEN coalesce(d.vcs_kind,CASE WHEN p.clone_id IS NOT NULL THEN 'git' END) END,
       w.base_sha,w.head_sha,w.bucket,w.manual,w.creation_id,w.submitted_event_id,
       CASE WHEN json_extract(s.submitted_commits,'$.state')='complete' THEN s.head_sha END
FROM wd_inventory_keys k
`
WD_INVENTORY_SCOPE :: `
LEFT JOIN task_chain_directories d ON k.removed=0 AND k.task=''
 AND d.directory_id=k.directory AND d.owner_user_id=k.owner AND d.bridge_id=k.bridge
-- A path scope (314) has no directory row: its key carries the clone.
LEFT JOIN vcs_clones p ON k.removed=0 AND k.directory GLOB 'wdpath:*'
 AND p.clone_id=k.clone AND p.bridge_id=k.bridge
LEFT JOIN vcs_repos pr ON pr.repo_id=p.repo_id AND pr.owner_user_id=k.owner
LEFT JOIN bridges pb ON pb.bridge_id=p.bridge_id AND pb.owner_user_id=k.owner
LEFT JOIN task_work_refs w ON k.removed=0 AND k.task<>''
 AND w.task_id=k.task AND w.clone_id=k.clone AND w.branch=k.branch
LEFT JOIN task_work_checkpoints s ON s.task_id=w.task_id AND s.event_id=w.submitted_event_id
 AND s.event_id>0 AND s.stage='done'
WHERE k.owner=?1 AND k.bridge=?2 AND k.revision>?3 AND k.revision<=?4
  AND (k.revision,k.directory,k.task,k.branch)>(?5,?6,?7,?8)
  AND (k.removed=1 OR k.directory NOT GLOB 'wdpath:*' OR
       (pr.repo_id IS NOT NULL AND pb.bridge_id IS NOT NULL AND
        (k.task='' OR EXISTS (SELECT 1 FROM wd_path_ref_bindings v
          WHERE v.task_id=k.task AND v.clone_id=k.clone AND v.branch=k.branch
            AND v.owner_user_id=k.owner AND v.bridge_id=k.bridge
            AND k.directory='wdpath:'||v.clone_id||':'||v.chain_id))))
`
WD_INVENTORY_ORDER :: ` ORDER BY k.revision,k.directory,k.task,k.branch LIMIT ?9`
WD_INVENTORY_FULL : cstring : WD_INVENTORY_FIELDS + ` INDEXED BY wd_inventory_full ` + WD_INVENTORY_SCOPE + ` AND k.removed=0 ` + WD_INVENTORY_ORDER
WD_INVENTORY_DELTA : cstring : WD_INVENTORY_FIELDS + ` INDEXED BY wd_inventory_delta ` + WD_INVENTORY_SCOPE + WD_INVENTORY_ORDER

wd_inventory :: proc(ctx: rawptr, owner, bridge: string, q: domain.Work_Inventory_Request) -> (value: domain.Work_Inventory, next: domain.Work_Inventory_Key, err: domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	args := [?]WD_Arg{owner,bridge}
	clock, clock_err := wd_prepare(conn,WD_INVENTORY_CLOCK,args[:])
	if clock_err.code!=.None do return {},{},clock_err
	rc := sqlite3_step(clock)
	current: i64
	if rc==SQLITE_ROW do current=sqlite3_column_int64(clock,0)
	sqlite3_finalize(clock)
	if rc!=SQLITE_ROW && rc!=SQLITE_DONE do return {},{},wd_error("could not read bridge inventory revision")
	through := current
	if q.after.directory_id!="" {
		through=q.after.through
		if q.after.revision>through do return {},{},domain.domain_error(.Validation_Failed,"invalid inventory watermark")
		if through!=current do return {},{},domain.domain_error(.Conflict,"inventory changed while paging")
	}
	if q.since>through do return {},{},domain.domain_error(.Validation_Failed,"inventory revision is ahead of the bridge")
	value.inventory_revision=through
	value.items=[]domain.Work_Inventory_Item{}
	if through==0 || q.since==through do return value,{},{}
	limit := clamp(q.limit,1,200)
	data_args := [?]WD_Arg{owner,bridge,max(0,q.since),through,q.after.revision,q.after.directory_id,q.after.task_id,q.after.branch,i64(limit+1)}
	query := WD_INVENTORY_FULL if q.since<0 else WD_INVENTORY_DELTA
	stmt, read_err := wd_prepare(conn,query,data_args[:])
	if read_err.code!=.None do return {},{},read_err
	defer sqlite3_finalize(stmt)
	rows := make([dynamic]domain.Work_Inventory_Item,0,limit,context.temp_allocator)
	last: domain.Work_Inventory_Key
	for rc=sqlite3_step(stmt); rc==SQLITE_ROW; rc=sqlite3_step(stmt) {
		if len(rows)==limit { next=last; break }
		item := domain.Work_Inventory_Item{
			directory_id=wd_column(stmt,1),task_id=wd_column(stmt,2),branch=wd_column(stmt,3),
			removed=sqlite3_column_int64(stmt,4)!=0,revision=sqlite3_column_int64(stmt,0),
			path=wd_column(stmt,5),destination_ref=wd_column(stmt,6),vcs_kind=wd_column(stmt,7),
			base_sha=wd_column(stmt,8),head_sha=wd_column(stmt,9),manual=sqlite3_column_int64(stmt,11)!=0,creation_id=wd_column(stmt,12),
			submitted_event_id=sqlite3_column_int64(stmt,13),submitted_head_sha=wd_column(stmt,14),
		}
		if !item.removed && item.task_id!="" do item.bucket=wd_bucket_text(int(sqlite3_column_int64(stmt,10)))
		append(&rows,item)
		last={revision=sqlite3_column_int64(stmt,0),through=through,directory_id=item.directory_id,task_id=item.task_id,branch=item.branch}
	}
	if rc!=SQLITE_ROW && rc!=SQLITE_DONE do return {},{},wd_error("could not read bridge inventory page")
	value.items=rows[:]
	return
}
