package http

import "core:encoding/json"
import "core:encoding/base64"
import contracts "odin_test:contracts"
import "core:strings"
import "core:strconv"
import domain "odin_test:hub/domain"
import work_delivery "odin_test:hub/service/work_delivery"

work_delivery_report_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refusal := require_bridge_bearer(h, req)
	if !ok do return refusal
	report: domain.Work_Report
	if json.unmarshal(transmute([]u8)req.body, &report, allocator=context.temp_allocator) != nil {
		return respond_error(work_delivery.invalid("invalid work delivery report"), req.request_id)
	}
	report.inventory_revision = 0
	if raw := header_value(req.headers, domain.WORK_REPORT_INVENTORY_HEADER); raw != "" {
		revision, valid := strconv.parse_i64(raw, 10)
		if !valid || revision < 0 {
			return respond_error(work_delivery.invalid("invalid work delivery inventory revision"), req.request_id)
		}
		report.inventory_revision = revision
	}
	if err := work_delivery.apply_report(h.work_delivery, auth, report); err.code != .None {
		return respond_error(err, req.request_id)
	}
	return respond_success(`{"accepted":true}`, req.request_id, auth_ctx_server_time(req))
}

work_delivery_created_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refusal := require_bridge_bearer(h, req)
	if !ok do return refusal
	wire: struct { task_id: string, registration: domain.Work_Registration }
	if json.unmarshal(transmute([]u8)req.body, &wire, allocator=context.temp_allocator) != nil {
		return respond_error(work_delivery.invalid("invalid created work branch"), req.request_id)
	}
	if err := work_delivery.register_created(h.work_delivery, auth, wire.task_id, wire.registration); err.code != .None {
		return respond_error(err, req.request_id)
	}
	return respond_success(`{"registered":true}`, req.request_id, auth_ctx_server_time(req))
}

work_delivery_register_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	task_id := strings.trim_suffix(strings.trim_prefix(req.path,"/api/v1/tasks/"),"/branch/register")
	branch: domain.Work_Registration
	if json.unmarshal(transmute([]u8)req.body, &branch, allocator=context.temp_allocator) != nil {
		return respond_error(work_delivery.invalid("invalid work branch registration"), req.request_id)
	}
	if err := work_delivery.register(h.work_delivery, auth, task_id, branch); err.code != .None {
		return respond_error(err, req.request_id)
	}
	return respond_success(`{"registered":true}`, req.request_id, auth_ctx_server_time(req))
}

// The original ID is in the path; the coordinator creates the integrate
// ticket with the ordinary task workflow and then supplies its ID here.
work_delivery_link_integration_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	original := path_part(req.path,4)
	link: struct { integrate_task_id: string }
	if json.unmarshal(transmute([]u8)req.body, &link, allocator=context.temp_allocator) != nil {
		return respond_error(work_delivery.invalid("invalid work integration link"), req.request_id)
	}
	if err := work_delivery.link_integration(h.work_delivery, auth, original, link.integrate_task_id); err.code != .None {
		return respond_error(err, req.request_id)
	}
	return respond_success(`{"linked":true}`, req.request_id, auth_ctx_server_time(req))
}

Work_Delivery_Cursor :: struct {
	scope: string,
	key: domain.Work_Page,
}

work_delivery_cursor_encode :: proc(scope: string, p: domain.Work_Page) -> string {
	if p.id=="" do return ""
	body, err := json.marshal(Work_Delivery_Cursor{scope,p},allocator=context.temp_allocator)
	if err!=nil do return ""
	encoded, enc_err := base64.encode(body,allocator=context.temp_allocator)
	if enc_err!=nil do return ""
	url_safe := transmute([]byte)encoded
	for &b in url_safe {
		if b=='+' do b='-'
		if b=='/' do b='_'
	}
	return encoded
}
work_delivery_page :: proc(req: Request, scope: string, default_limit := 50) -> (domain.Work_Page_Request, bool) {
	limit := clamp(query_int(req.query,"limit",default_limit),1,200)
	raw := query_value(req.query,"cursor")
	if raw=="" do return {limit=limit},true
	if len(raw)>2048 do return {},false
	wire := transmute([]byte)strings.clone(raw,context.temp_allocator)
	for &b in wire {
		if b=='-' do b='+'
		if b=='_' do b='/'
	}
	body, err := base64.decode(string(wire),allocator=context.temp_allocator)
	if err!=nil do return {},false
	cursor: Work_Delivery_Cursor
	if json.unmarshal(body,&cursor,allocator=context.temp_allocator)!=nil || cursor.scope!=scope || cursor.key.id=="" {
		return {},false
	}
	key := cursor.key
	return {limit=limit,at=key.at,id=key.id,branch=key.branch,clone_id=key.clone_id,total=key.total,label=key.label},true
}

work_delivery_chain_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth,req)
	if !ok do return refusal
	chain := path_part(req.path,4)
	scope := strings.concatenate({auth.user_id,"/chain_delivery/",chain},context.temp_allocator)
	page, valid := work_delivery_page(req,scope)
	if !valid do return respond_error(work_delivery.invalid("invalid chain delivery cursor"),req.request_id)
	if h.work_delivery==nil || h.work_delivery.reads==nil do return work_delivery_read_unavailable(req)
	repo := h.work_delivery.reads
	value,next,err := repo.chain_delivery(repo.ctx,auth.user_id,chain,page)
	if err.code!=.None do return respond_error(err,req.request_id)
	value.next_cursor=work_delivery_cursor_encode(scope,next)
	return respond_success_typed(value,req.request_id,auth_ctx_server_time(req))
}
work_delivery_task_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth,req)
	if !ok do return refusal
	task := path_part(req.path,4)
	scope := strings.concatenate({auth.user_id,"/task_delivery/",task},context.temp_allocator)
	page, valid := work_delivery_page(req,scope)
	if !valid do return respond_error(work_delivery.invalid("invalid task delivery cursor"),req.request_id)
	if h.work_delivery==nil || h.work_delivery.reads==nil do return work_delivery_read_unavailable(req)
	repo := h.work_delivery.reads
	value,next,err := repo.task_delivery(repo.ctx,auth.user_id,task,page)
	if err.code!=.None do return respond_error(err,req.request_id)
	value.next_cursor=work_delivery_cursor_encode(scope,next)
	return respond_success_typed(value,req.request_id,auth_ctx_server_time(req))
}
work_delivery_read_unavailable :: proc(req: Request) -> Response {
	return respond_error(domain.domain_error(.Internal_Error,"work delivery reads are not configured"),req.request_id)
}
work_delivery_pending_chains :: proc(h: ^Taskchain_Handlers,auth: contracts.Auth_Context,req: Request) -> Response {
	scope := strings.concatenate({auth.user_id,"/pending_chains"},context.temp_allocator)
	page, valid := work_delivery_page(req,scope)
	if !valid do return respond_error(work_delivery.invalid("invalid pending chain cursor"),req.request_id)
	if h.work_delivery==nil || h.work_delivery.reads==nil do return work_delivery_read_unavailable(req)
	repo := h.work_delivery.reads
	rows,next,err := repo.pending_chains(repo.ctx,auth.user_id,page)
	if err.code!=.None do return respond_error(err,req.request_id)
	body,_ := json.marshal(rows,JSON_MARSHAL_OPT,allocator=context.temp_allocator)
	return respond_list(string(body),contracts.API_Page{limit=page.limit,next_cursor=work_delivery_cursor_encode(scope,next),has_more=next.id!=""},req.request_id,auth_ctx_server_time(req))
}
work_delivery_pending_tasks_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth,req)
	if !ok do return refusal
	chain := query_value(req.query,"chain_id")
	if (!query_bool(req.query,"pending",false) && query_value(req.query,"pending")!="1") || chain=="" {
		return respond_error(work_delivery.invalid("pending task listing needs pending=1 and a chain_id"),req.request_id)
	}
	return work_delivery_pending_tasks(h,auth,req,chain)
}

work_delivery_pending_tasks :: proc(h: ^Taskchain_Handlers,auth: contracts.Auth_Context,req: Request,chain_id: string = "") -> Response {
	chain := chain_id if chain_id!="" else path_part(req.path,4)
	scope := strings.concatenate({auth.user_id,"/pending_tasks/",chain},context.temp_allocator)
	page, valid := work_delivery_page(req,scope)
	if !valid do return respond_error(work_delivery.invalid("invalid pending task cursor"),req.request_id)
	if h.work_delivery==nil || h.work_delivery.reads==nil do return work_delivery_read_unavailable(req)
	repo := h.work_delivery.reads
	rows,next,err := repo.pending_tasks(repo.ctx,auth.user_id,chain,page)
	if err.code!=.None do return respond_error(err,req.request_id)
	body,_ := json.marshal(rows,JSON_MARSHAL_OPT,allocator=context.temp_allocator)
	return respond_list(string(body),contracts.API_Page{limit=page.limit,next_cursor=work_delivery_cursor_encode(scope,next),has_more=next.id!=""},req.request_id,auth_ctx_server_time(req))
}
