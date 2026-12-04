package sqlite

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"

WD_REPAIR_GROUP_ATTRIBUTES :: `
UPDATE task_chains SET work_project_id=p.project_id,work_live_agents=a.active_count,
  work_pending=coalesce(r.pending_tasks>0,0)
FROM work_chain_project p
JOIN work_chain_live_agents a ON a.chain_id=p.chain_id AND a.owner_user_id=p.owner_user_id
LEFT JOIN chain_work_rollup r ON r.chain_id=p.chain_id AND r.owner_user_id=p.owner_user_id
WHERE task_chains.owner_user_id=?1 AND task_chains.chain_id=?2
  AND p.owner_user_id=?1 AND p.chain_id=?2
  AND (task_chains.work_project_id<>p.project_id OR task_chains.work_live_agents<>a.active_count
       OR task_chains.work_pending<>coalesce(r.pending_tasks>0,0))
`
wd_repair_group_attributes :: proc(conn: ^Conn, owner, chain: string) -> domain.Domain_Error {
	_, err := wd_exec(conn,WD_REPAIR_GROUP_ATTRIBUTES,owner,chain)
	return err
}

wd_group_filter_sql :: proc(q: domain.Work_Group_Query) -> string {
	b:=strings.builder_make(context.temp_allocator)
	if q.open do strings.write_string(&b," AND t.work_open=1")
	if q.pending do strings.write_string(&b," AND t.work_pending=1")
	if q.active_agents do strings.write_string(&b," AND t.work_active_agents=1")
	return strings.to_string(b)
}

wd_group_totals_query :: proc(owner: string, q: domain.Work_Group_Query) -> (string, []WD_Arg) {
	args:=make([dynamic]WD_Arg,context.temp_allocator)
	append(&args,owner)
	project_filter: string
	if len(q.projects)>0 {
		params,_ := json.marshal(q.projects,allocator=context.temp_allocator)
		append(&args,string(params))
		project_filter=" AND t.work_project_id IN (SELECT value FROM json_each(?2))"
	}
	from_filtered := strings.concatenate({
		" FROM task_chains t INDEXED BY idx_work_chain_group_cover WHERE t.owner_user_id=?1",
		wd_group_filter_sql(q),project_filter,
	},context.temp_allocator)
	switch q.mode {
	case .none:
		return strings.concatenate({"SELECT 'all',count(*) AS total,''",from_filtered," HAVING count(*)>0"},context.temp_allocator),args[:]
	case .project:
		return strings.concatenate({
			"WITH g AS (SELECT t.work_project_id AS group_key,count(*) AS total",from_filtered," GROUP BY t.work_project_id)",
			" SELECT g.group_key,g.total,coalesce(p.name,'') FROM g",
			" LEFT JOIN projects p ON p.project_id=g.group_key AND p.owner_user_id=?1",
		},context.temp_allocator),args[:]
	case .pending,.active_agents:
		flag := "t.work_pending" if q.mode==.pending else "t.work_active_agents"
		positive := "'pending'" if q.mode==.pending else "'active_agents'"
		negative := "'no_pending'" if q.mode==.pending else "'no_active_agents'"
		return strings.concatenate({
			"WITH g AS MATERIALIZED (SELECT count(*) AS all_count,coalesce(sum(",flag,"),0) AS yes_count",from_filtered,")",
			" SELECT ",positive,",yes_count,'' FROM g WHERE yes_count>0",
			" UNION ALL SELECT ",negative,",all_count-yes_count,'' FROM g WHERE all_count>yes_count",
		},context.temp_allocator),args[:]
	}
	return "",nil
}

wd_group_label :: proc(mode: domain.Work_Group_Mode, key, project_name: string) -> string {
	switch mode {
	case .none: return ""
	case .project:
		if key=="project:" do return "Unassigned"
		if project_name!="" do return project_name
		return strings.trim_prefix(key,"project:")
	case .pending: return "Has pending work" if key=="pending" else "No pending work"
	case .active_agents: return "Has active agents" if key=="active_agents" else "No active agents"
	}
	return ""
}

wd_group_totals :: proc(conn: ^Conn, owner: string, q: domain.Work_Group_Query) -> ([]domain.Work_Group_Row, domain.Domain_Error) {
	sql,args := wd_group_totals_query(owner,q)
	stmt,err := wd_prepare(conn,strings.clone_to_cstring(sql,context.temp_allocator),args)
	if err.code!=.None do return nil,err
	defer sqlite3_finalize(stmt)
	rows:=make([dynamic]domain.Work_Group_Row,context.temp_allocator)
	rc:i32
	for rc=sqlite3_step(stmt); rc==SQLITE_ROW; rc=sqlite3_step(stmt) {
		key:=wd_column(stmt,0)
		if q.mode==.project do key=strings.concatenate({"project:",key},context.temp_allocator)
		append(&rows,domain.Work_Group_Row{key,wd_group_label(q.mode,key,wd_column(stmt,2)),int(sqlite3_column_int64(stmt,1))})
	}
	if rc!=SQLITE_DONE do return nil,wd_error("could not read work group totals")
	return rows[:],{}
}

WD_GROUP_ITEM_FIELDS :: `
SELECT t.chain_id,t.title,t.status,t.created_at,t.updated_at,t.work_project_id,coalesce(p.name,''),t.work_active_agents,
       r.chain_id,r.pending_tasks,r.needs_integration,r.unknown,r.landed
FROM task_chains t INDEXED BY `
WD_GROUP_ITEM_LOOKUPS :: `
LEFT JOIN projects p ON p.project_id=t.work_project_id AND p.owner_user_id=t.owner_user_id
LEFT JOIN chain_work_rollup r ON r.chain_id=t.chain_id AND r.owner_user_id=t.owner_user_id
WHERE t.owner_user_id=?1 AND (t.updated_at,t.chain_id)<(?2,?3)
`
WD_GROUP_ITEM_SORT :: " ORDER BY t.updated_at DESC,t.chain_id DESC LIMIT ?4"

wd_group_page_query :: proc(owner,key: string,q: domain.Work_Group_Query,page: domain.Work_Page_Request) -> (string,[]WD_Arg) {
	args:=make([dynamic]WD_Arg,context.temp_allocator)
	append(&args,owner,page.at if page.id!="" else "\x7f",page.id,i64(page.limit+1))
	b:=strings.builder_make(context.temp_allocator)
	residual := wd_group_filter_sql(q)
	index := "idx_work_chains_by_owner"
	group_filter: string
	switch q.mode {
	case .none:
	case .project:
	case .pending:
		group_filter=" AND t.work_pending=1" if key=="pending" else " AND t.work_pending=0"
		index="idx_work_chain_group_pending"
	case .active_agents:
		group_filter=" AND t.work_active_agents=1" if key=="active_agents" else " AND t.work_active_agents=0"
		index="idx_work_chain_group_active"
	}
	project_seeks:=q.projects
	if q.mode==.project {
		project:=strings.trim_prefix(key,"project:")
		if len(q.projects)>0 {
			found:=false
			for selected in q.projects do if selected==project { found=true; break }
			if !found do return "",nil
		}
		project_seeks=make([]string,1,context.temp_allocator)
		project_seeks[0]=project
	}
	if len(project_seeks)==0 {
		if index=="idx_work_chains_by_owner" {
			if q.pending do index="idx_work_chain_group_pending"
			else if q.active_agents do index="idx_work_chain_group_active"
			else if q.open do index="idx_work_chain_group_open"
		}
		strings.write_string(&b,WD_GROUP_ITEM_FIELDS)
		strings.write_string(&b,index)
		for frag in ([?]string{WD_GROUP_ITEM_LOOKUPS,group_filter,residual,WD_GROUP_ITEM_SORT}) do strings.write_string(&b,frag)
		return strings.to_string(b),args[:]
	}
	for project,i in project_seeks {
		if i>0 do strings.write_string(&b," UNION ALL ")
		if len(project_seeks)>1 do strings.write_string(&b,"SELECT * FROM (")
		append(&args,project)
		for frag in ([?]string{
			WD_GROUP_ITEM_FIELDS,"idx_work_chain_group_project",WD_GROUP_ITEM_LOOKUPS,
			fmt.tprintf(" AND t.work_project_id=?%d",len(args)),
			group_filter,residual,WD_GROUP_ITEM_SORT,
		}) {
			strings.write_string(&b,frag)
		}
		if len(project_seeks)>1 do strings.write_byte(&b,')')
	}
	return strings.to_string(b),args[:]
}

wd_group_item :: proc(stmt: sqlite3_stmt) -> domain.Work_Chain_Item {
	item := domain.Work_Chain_Item{
		chain_id=wd_column(stmt,0),title=wd_column(stmt,1),status=wd_column(stmt,2),created_at=wd_column(stmt,3),
		updated_at=wd_column(stmt,4),project_id=wd_column(stmt,5),project_name=wd_column(stmt,6),
		active_agents=sqlite3_column_int64(stmt,7)!=0,
	}
	if wd_column(stmt,8)!="" do item.rollup=wd_read_rollup(stmt,9)
	return item
}

wd_group_page_inner :: proc(conn: ^Conn, owner,key: string, q: domain.Work_Group_Query, page: domain.Work_Page_Request) -> (result: domain.Work_Group_Result, err: domain.Domain_Error) {
	result.group={group_key=key,label=page.label,total=page.total,items=make([]domain.Work_Chain_Item,0,context.temp_allocator)}
	sql,args := wd_group_page_query(owner,key,q,page)
	if sql=="" do return
	stmt, prep_err := wd_prepare(conn,strings.clone_to_cstring(sql,context.temp_allocator),args)
	if prep_err.code!=.None do return {},prep_err
	defer sqlite3_finalize(stmt)
	items:=make([dynamic]domain.Work_Chain_Item,context.temp_allocator)
	rc:i32
	if len(q.projects)<=1 || q.mode==.project {
		for rc=sqlite3_step(stmt); rc==SQLITE_ROW; rc=sqlite3_step(stmt) do append(&items,wd_group_item(stmt))
	} else {
		streams:=make([][dynamic]domain.Work_Chain_Item,len(q.projects),context.temp_allocator)
		positions:=make([]int,len(streams),context.temp_allocator)
		project_index:=make(map[string]int,len(q.projects),context.temp_allocator)
		for project,i in q.projects {
			project_index[project]=i
			streams[i]=make([dynamic]domain.Work_Chain_Item,context.temp_allocator)
		}
		for rc=sqlite3_step(stmt); rc==SQLITE_ROW; rc=sqlite3_step(stmt) {
			candidate:=wd_group_item(stmt)
			append(&streams[project_index[candidate.project_id]],candidate)
		}
		// Each stream is already sorted by its seek. A simple P-way merge is
		// O(P*N), with no sorting of all owner rows or all candidates.
		for _ in 0..=page.limit {
			best:=-1
			for stream,i in streams {
				if positions[i]==len(stream) do continue
				candidate:=stream[positions[i]]
				if best<0 {
					best=i
				} else {
					prev:=streams[best][positions[best]]
					if candidate.updated_at>prev.updated_at ||
					  (candidate.updated_at==prev.updated_at && candidate.chain_id>prev.chain_id) {
						best=i
					}
				}
			}
			if best<0 do break
			append(&items,streams[best][positions[best]])
			positions[best]+=1
		}
	}
	if rc!=SQLITE_DONE do return {},wd_error("could not read work group page")
	if len(items)>page.limit {
		last:=items[page.limit-1]
		result.next={id=last.chain_id,at=last.updated_at,total=page.total,label=page.label}
	}
	result.group.items=items[:min(page.limit,len(items))]
	return
}

wd_groups :: proc(ctx: rawptr,owner: string,q: domain.Work_Group_Query, limit: int) -> ([]domain.Work_Group_Result,domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard:=tx_repository_enter()
	defer tx_repository_leave(guard)
	totals,err:=wd_group_totals(conn,owner,q)
	if err.code!=.None do return nil,err
	groups:=make([]domain.Work_Group_Result,len(totals),context.temp_allocator)
	for total,i in totals {
		groups[i],err=wd_group_page_inner(conn,owner,total.group_key,q,{limit=limit,total=total.total,label=total.label})
		if err.code!=.None do return nil,err
	}
	return groups,{}
}

wd_group_page :: proc(ctx: rawptr, owner,key: string,q: domain.Work_Group_Query,page: domain.Work_Page_Request) -> (domain.Work_Group_Result,domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard:=tx_repository_enter()
	defer tx_repository_leave(guard)
	return wd_group_page_inner(conn,owner,key,q,page)
}
