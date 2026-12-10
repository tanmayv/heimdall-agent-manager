package http

import "core:encoding/json"
import "core:encoding/base64"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import taskv2 "odin_test:hub/service/taskv2"

// Cursor paging for the grouped chain lists. A cursor is bound to its scope
// (owner, group and filters) so it cannot be replayed against another list.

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

work_delivery_read_unavailable :: proc(req: Request) -> Response {
	return respond_error(domain.domain_error(.Internal_Error,"chain lists are unavailable"),req.request_id)
}

work_list_invalid :: proc(message: string) -> domain.Domain_Error {
	return domain.domain_error(.Validation_Failed,message)
}

// work_delivery_owner_action_handler serves POST /tasks/{id}/owner-action: the
// owner's Send for review and Complete buttons, replayed by request ID.
work_delivery_owner_action_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth,req)
	if !ok do return refusal
	if !contracts.is_interactive_browser_auth(auth) {
		return respond_error(domain.domain_error(.Forbidden,"an interactive owner session is required"),req.request_id)
	}
	task := strings.trim_suffix(strings.trim_prefix(req.path,"/api/v1/tasks/"),"/owner-action")
	input: taskv2.Owner_Action_Input
	if len(req.body)>32_768 || json.unmarshal(transmute([]byte)req.body,&input,allocator=context.temp_allocator)!=nil ||
		!taskv2.owner_action_text_ok(task,128) || (input.action!="send_for_review" && input.action!="complete") {
		return respond_error(work_list_invalid("invalid ticket action"),req.request_id)
	}
	result, err := taskv2.owner_workflow_action(h.task_engine,auth,task,input)
	if err.code!=.None do return respond_error(err,req.request_id)
	body, enc_err := json.marshal(result,allocator=context.temp_allocator)
	if enc_err!=nil do return respond_error(domain.domain_error(.Internal_Error,"could not encode ticket action result"),req.request_id)
	return respond_success(string(body),req.request_id,auth_ctx_server_time(req))
}
