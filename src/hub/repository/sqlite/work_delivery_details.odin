package sqlite

import "core:encoding/json"
import domain "odin_test:hub/domain"

// The directory binding selects the current clone, not a historical ref left
// behind by a move. Only this task and exact branch can supply peer heads.
WD_DIRECTORY_DETAILS_QUERY : cstring : `
WITH scope AS MATERIALIZED (
 SELECT d.directory_id, c.clone_id, r.repo_id, r.repo_key
 FROM task_chain_directories d
 JOIN bridges b ON b.bridge_id=d.bridge_id AND b.owner_user_id=?1
 LEFT JOIN vcs_clones c ON c.bridge_id=d.bridge_id AND c.path=d.path
 LEFT JOIN vcs_repos r ON r.repo_id=c.repo_id AND r.owner_user_id=?1
 WHERE d.owner_user_id=?1 AND d.chain_id=?2 AND d.directory_id=?3 AND d.bridge_id=?4
 AND (?5='' OR EXISTS (SELECT 1 FROM tasks t WHERE t.task_id=?5 AND t.chain_id=?2 AND t.owner_user_id=?1))
), own AS MATERIALIZED (
 SELECT w.task_id,w.branch,w.head_sha,w.reported_at,w.clone_id
 FROM scope s JOIN task_work_refs w ON w.task_id=?5 AND w.clone_id=s.clone_id
 WHERE s.repo_id IS NOT NULL AND w.directory_id=s.directory_id
 ORDER BY w.branch LIMIT ?6
)
SELECT CAST(s.clone_id AS TEXT), own.branch, own.head_sha,
       CASE WHEN own.reported_at>0 THEN strftime('%Y-%m-%dT%H:%M:%SZ',own.reported_at,'unixepoch') END,
       CASE WHEN own.head_sha<>'' AND s.repo_key LIKE '%://%' THEN (
         SELECT json_group_array(CASE WHEN different THEN CAST(clone_id AS TEXT) ELSE '' END)
         FROM (
           SELECT p.clone_id, p.head_sha<>own.head_sha AS different
           FROM task_work_refs p INDEXED BY idx_work_refs_task_branch_peer
           JOIN vcs_clones pc ON pc.clone_id=p.clone_id AND pc.repo_id=s.repo_id
           JOIN bridges pb ON pb.bridge_id=pc.bridge_id AND pb.owner_user_id=?1
           WHERE p.task_id=own.task_id AND p.branch=own.branch AND p.head_sha<>'' AND p.clone_id<>own.clone_id
           ORDER BY different DESC, p.clone_id LIMIT ?6
         )
       ) END
FROM scope s LEFT JOIN own ON true
ORDER BY own.branch
`

wd_directory_details :: proc(ctx: rawptr, owner, chain, directory, bridge, task: string) -> (out: domain.Work_Detail_Saved, err: domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	args := [?]WD_Arg{owner,chain,directory,bridge,task,i64(domain.WORK_DETAILS_REF_LIMIT)}
	stmt, read_err := wd_prepare(conn,WD_DIRECTORY_DETAILS_QUERY,args[:])
	if read_err.code!=.None do return {},read_err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc==SQLITE_DONE do return {},wd_missing()
	refs := make([dynamic]domain.Work_Detail_Saved_Ref,0,domain.WORK_DETAILS_REF_LIMIT,context.temp_allocator)
	for ; rc==SQLITE_ROW; rc=sqlite3_step(stmt) {
		out.clone_id=wd_column(stmt,0)
		branch := wd_column(stmt,1)
		if branch=="" do continue
		ref := domain.Work_Detail_Saved_Ref{branch=branch,head_sha=wd_column(stmt,2),reported_at=wd_column(stmt,3)}
		if text := wd_column(stmt,4); text!="" {
			peers: []string
			if json.unmarshal_string(text,&peers,allocator=context.temp_allocator)!=nil do return {},wd_error("could not read delivery peer heads")
			if len(peers)>0 {
				ids := make([dynamic]string,0,len(peers),context.temp_allocator)
				for id in peers do if id!="" do append(&ids,id)
				ref.cross_copy=domain.Work_Detail_Cross_Copy{
					state="different" if len(ids)>0 else "same",
					other_clone_ids=ids[:],
				}
			}
		}
		append(&refs,ref)
	}
	if rc!=SQLITE_DONE do return {},wd_error("could not read directory delivery refs")
	out.refs=refs[:]
	return
}
