package http

import "core:encoding/json"
import "core:encoding/base64"
import "core:crypto/sha2"
import contracts "odin_test:contracts"
import "core:slice"
import "core:strings"
import domain "odin_test:hub/domain"
import work_delivery "odin_test:hub/service/work_delivery"

work_group_query :: proc(req: Request) -> (q: domain.Work_Group_Query, err: domain.Domain_Error) {
	switch query_value(req.query,"group_by") {
	case "", "none": q.mode=.none
	case "project": q.mode=.project
	case "pending": q.mode=.pending
	case "active_agents": q.mode=.active_agents
	case: return {},work_delivery.invalid("invalid group_by value")
	}
	if raw := query_value(req.query,"filter"); raw!="" {
		for filter in strings.split(raw,",",context.temp_allocator) {
			switch filter {
			case "open": q.open=true
			case "pending": q.pending=true
			case "active_agents": q.active_agents=true
			case: return {},work_delivery.invalid("invalid chain filter")
			}
		}
	}
	if query_bool(req.query,"pending",false) || query_value(req.query,"pending")=="1" do q.pending=true
	if raw := query_value(req.query,"project"); raw!="" {
		projects := strings.split(raw,",",context.temp_allocator)
		if len(projects)>200 do return {},work_delivery.invalid("too many project filters")
		for p in projects {
			if !work_delivery.valid_text(p,128) do return {},work_delivery.invalid("invalid project filter")
		}
		slice.sort(projects)
		n:=0
		for p in projects {
			if n>0 && projects[n-1]==p do continue
			projects[n]=p
			n+=1
		}
		q.projects=projects[:n]
	}
	return
}

work_group_cursor_scope :: proc(owner, group: string, q: domain.Work_Group_Query) -> string {
	// Encode structured scope so separators in filter data cannot alias any
	// other query. The repository always enforces owner and filter predicates.
	Scope :: struct {
		owner, group: string,
		version: int,
		query: domain.Work_Group_Query,
	}
	body,_ := json.marshal(Scope{owner,group,1,q},allocator=context.temp_allocator)
	hash: sha2.Context_256
	digest: [32]byte
	sha2.init_256(&hash)
	sha2.update(&hash,body)
	sha2.final(&hash,digest[:])
	encoded,_ := base64.encode(digest[:],allocator=context.temp_allocator)
	return encoded
}

work_group_key_valid :: proc(mode: domain.Work_Group_Mode, key: string) -> bool {
	switch mode {
	case .none: return key=="all"
	case .project:
		return key=="project:" || (strings.has_prefix(key,"project:") && work_delivery.valid_text(key[8:],128))
	case .pending: return key=="pending" || key=="no_pending"
	case .active_agents: return key=="active_agents" || key=="no_active_agents"
	}
	return false
}

work_delivery_grouped_chains :: proc(h: ^Taskchain_Handlers, auth: contracts.Auth_Context, req: Request) -> Response {
	query,err := work_group_query(req)
	if err.code!=.None do return respond_error(err,req.request_id)
	if h.work_delivery==nil || h.work_delivery.reads==nil do return work_delivery_read_unavailable(req)
	repo := h.work_delivery.reads
	limit:=clamp(query_int(req.query,"per_group",5),1,200)
	key:=query_value(req.query,"group")
	if key!="" {
		if !work_group_key_valid(query.mode,key) || query_value(req.query,"cursor")=="" {
			return respond_error(work_delivery.invalid("group pagination requires a matching group key and cursor"),req.request_id)
		}
		scope:=work_group_cursor_scope(auth.user_id,key,query)
		page,valid:=work_delivery_page(req,scope,limit)
		if !valid do return respond_error(work_delivery.invalid("cursor does not match the group and filters"),req.request_id)
		result,page_err:=repo.group_page(repo.ctx,auth.user_id,key,query,page)
		if page_err.code!=.None do return respond_error(page_err,req.request_id)
		if result.next.id!="" do result.group.next_cursor=work_delivery_cursor_encode(scope,result.next)
		return respond_success_typed(result.group,req.request_id,auth_ctx_server_time(req))
	}
	if query_value(req.query,"cursor")!="" {
		return respond_error(work_delivery.invalid("group pagination requires a group key"),req.request_id)
	}
	result,groups_err:=repo.groups(repo.ctx,auth.user_id,query,limit)
	if groups_err.code!=.None do return respond_error(groups_err,req.request_id)
	groups:=make([]domain.Work_Chain_Group,len(result),context.temp_allocator)
	for group,i in result {
		groups[i]=group.group
		if group.next.id!="" {
			scope:=work_group_cursor_scope(auth.user_id,group.group.group_key,query)
			groups[i].next_cursor=work_delivery_cursor_encode(scope,group.next)
		}
	}
	return respond_success_typed(groups,req.request_id,auth_ctx_server_time(req))
}
