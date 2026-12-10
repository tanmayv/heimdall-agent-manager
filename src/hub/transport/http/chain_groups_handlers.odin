package http

import "core:encoding/json"
import "core:encoding/base64"
import "core:crypto/sha2"
import contracts "odin_test:contracts"
import "core:slice"
import "core:strings"
import domain "odin_test:hub/domain"
import taskv2 "odin_test:hub/service/taskv2"

work_group_query :: proc(req: Request) -> (q: domain.Work_Group_Query, err: domain.Domain_Error) {
	switch query_value(req.query,"group_by") {
	case "", "none": q.mode=.none
	case "project": q.mode=.project
	case "pending": q.mode=.pending
	case "active_agents": q.mode=.active_agents
	case: return {},work_list_invalid("invalid group_by value")
	}
	if raw := query_value(req.query,"filter"); raw!="" {
		for filter in strings.split(raw,",",context.temp_allocator) {
			switch filter {
			case "open": q.open=true
			case "pending": q.pending=true
			case "active_agents": q.active_agents=true
			case: return {},work_list_invalid("invalid chain filter")
			}
		}
	}
	if query_bool(req.query,"pending",false) || query_value(req.query,"pending")=="1" do q.pending=true
	if raw := query_value(req.query,"project"); raw!="" {
		projects := strings.split(raw,",",context.temp_allocator)
		if len(projects)>200 do return {},work_list_invalid("too many project filters")
		for p in projects {
			if !taskv2.owner_action_text_ok(p,128) do return {},work_list_invalid("invalid project filter")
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
		return key=="project:" || (strings.has_prefix(key,"project:") && taskv2.owner_action_text_ok(key[8:],128))
	case .pending: return key=="pending" || key=="no_pending"
	case .active_agents: return key=="active_agents" || key=="no_active_agents"
	}
	return false
}

work_delivery_grouped_chains :: proc(h: ^Taskchain_Handlers, auth: contracts.Auth_Context, req: Request) -> Response {
	query,err := work_group_query(req)
	if err.code!=.None do return respond_error(err,req.request_id)
	if h.chain_lists==nil do return work_delivery_read_unavailable(req)
	repo := h.chain_lists
	limit:=clamp(query_int(req.query,"per_group",5),1,200)
	key:=query_value(req.query,"group")
	if key!="" {
		if !work_group_key_valid(query.mode,key) || query_value(req.query,"cursor")=="" {
			return respond_error(work_list_invalid("group pagination requires a matching group key and cursor"),req.request_id)
		}
		scope:=work_group_cursor_scope(auth.user_id,key,query)
		page,valid:=work_delivery_page(req,scope,limit)
		if !valid do return respond_error(work_list_invalid("cursor does not match the group and filters"),req.request_id)
		result,page_err:=repo.group_page(repo.ctx,auth.user_id,key,query,page)
		if page_err.code!=.None do return respond_error(page_err,req.request_id)
		if result.next.id!="" do result.group.next_cursor=work_delivery_cursor_encode(scope,result.next)
		return respond_success_typed(result.group,req.request_id,auth_ctx_server_time(req))
	}
	if query_value(req.query,"cursor")!="" {
		return respond_error(work_list_invalid("group pagination requires a group key"),req.request_id)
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

// chain_indicators_handler serves GET /api/v1/chain-indicators?ids=a,b,…: the
// row indicators of the listed chains the caller owns, in the given order.
// The sidebar refreshes its visible rows with it after activity events.
chain_indicators_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.chain_lists == nil || h.chain_lists.indicators == nil do return work_delivery_read_unavailable(req)
	raw := query_value(req.query, "ids")
	ids := make([dynamic]string, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	for part in strings.split(raw, ",", context.temp_allocator) {
		id := strings.trim_space(part)
		if id == "" || id in seen do continue
		if !taskv2.owner_action_text_ok(id, 128) do return respond_error(work_list_invalid("invalid chain id"), req.request_id)
		seen[id] = true
		append(&ids, id)
	}
	if len(ids) == 0 do return respond_error(work_list_invalid("ids is required"), req.request_id)
	if len(ids) > domain.CHAIN_INDICATORS_MAX do return respond_error(work_list_invalid("too many chain ids"), req.request_id)
	rows, err := h.chain_lists.indicators(h.chain_lists.ctx, auth.user_id, ids[:])
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(rows, req.request_id, auth_ctx_server_time(req))
}

// chain_sidebar_agents_handler serves GET /api/v1/task-chains/{id}/sidebar-agents:
// the chain's instances for the sidebar's expanded row.
chain_sidebar_agents_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.chain_lists == nil || h.chain_lists.sidebar_agents == nil do return work_delivery_read_unavailable(req)
	chain_id := path_part(req.path, 4)
	if !taskv2.owner_action_text_ok(chain_id, 128) do return respond_error(work_list_invalid("invalid chain id"), req.request_id)
	rows, err := h.chain_lists.sidebar_agents(h.chain_lists.ctx, auth.user_id, chain_id)
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(rows, req.request_id, auth_ctx_server_time(req))
}
