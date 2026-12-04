package http

import "core:encoding/base64"
import "core:encoding/json"
import "core:strconv"
import "core:strings"
import domain "odin_test:hub/domain"
import work_delivery "odin_test:hub/service/work_delivery"

Work_Inventory_Cursor :: struct {
	owner, bridge: string,
	since: i64,
	after: domain.Work_Inventory_Key,
}

work_delivery_inventory_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refusal := require_bridge_bearer(h, req)
	if !ok do return refusal
	invalid := proc(req: Request) -> Response {
		return respond_error(work_delivery.invalid("invalid work inventory query"),req.request_id)
	}
	q := domain.Work_Inventory_Request{since=-1,limit=100}
	if raw := query_value(req.query,"since_revision"); raw!="" {
		revision, parsed := strconv.parse_i64(raw)
		if !parsed || revision<0 do return invalid(req)
		q.since=revision
	}
	if raw := query_value(req.query,"limit"); raw!="" {
		limit, parsed := strconv.parse_i64(raw)
		if !parsed || limit<1 || limit>200 do return invalid(req)
		q.limit=int(limit)
	}
	if raw := query_value(req.query,"cursor"); raw!="" {
		if len(raw)>2048 do return invalid(req)
		wire := transmute([]byte)strings.clone(raw,context.temp_allocator)
		for &b in wire {
			if b=='-' do b='+'
			if b=='_' do b='/'
		}
		body, err := base64.decode(string(wire),allocator=context.temp_allocator)
		cursor: Work_Inventory_Cursor
		if err!=nil || json.unmarshal(body,&cursor,allocator=context.temp_allocator)!=nil ||
			cursor.owner!=auth.user_id || cursor.bridge!=auth.bridge_id || cursor.since!=q.since ||
			cursor.after.directory_id=="" || cursor.after.revision<=max(0,q.since) ||
			cursor.after.revision>cursor.after.through { return invalid(req) }
		q.after=cursor.after
	}
	if h.work_delivery==nil || h.work_delivery.reads==nil || h.work_delivery.reads.inventory==nil do return work_delivery_read_unavailable(req)
	repo := h.work_delivery.reads
	value, next, err := repo.inventory(repo.ctx,auth.user_id,auth.bridge_id,q)
	if err.code!=.None do return respond_error(err,req.request_id)
	if next.directory_id!="" {
		body, marshal_err := json.marshal(Work_Inventory_Cursor{auth.user_id,auth.bridge_id,q.since,next},allocator=context.temp_allocator)
		if marshal_err!=nil do return work_delivery_read_unavailable(req)
		encoded, enc_err := base64.encode(body,allocator=context.temp_allocator)
		if enc_err!=nil do return work_delivery_read_unavailable(req)
		for &b in transmute([]byte)encoded {
			if b=='+' do b='-'
			if b=='/' do b='_'
		}
		value.next_cursor=encoded
	}
	return respond_success_typed(value,req.request_id,auth_ctx_server_time(req))
}
