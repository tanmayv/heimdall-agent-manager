package http

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import content_service "odin_test:hub/service/content"
import events "odin_test:hub/service/events"

// ---- Artifact comment threads & review batches (REQ-ART-C1..C4) ------------
//
//   GET    /api/v1/artifacts/:id/threads?status=open|resolved&version=N
//   POST   /api/v1/artifacts/:id/threads                  {artifact_version?, anchor?, body, mentions?}
//   POST   /api/v1/artifacts/:id/threads/:tid/replies     {body, mentions?, artifact_version?}
//   PATCH  /api/v1/artifacts/:id/threads/:tid             {status, resolved_in_version?}
//   POST   /api/v1/artifacts/:id/threads/:tid/status      (alias of PATCH)
//   DELETE /api/v1/artifacts/:id/threads/:tid/comments/:cid
//   POST   /api/v1/artifacts/:id/review-batch             {threads:[...], replies:[...]}
//
// Agent actions (POST {"params":{...}}):
//   /api/v1/agent-actions/artifacts/threads/list     {artifact_id, status?, open_only?, version?}
//   /api/v1/agent-actions/artifacts/threads/create   {artifact_id, artifact_version?, anchor?, body, mentions?}
//   /api/v1/agent-actions/artifacts/threads/reply    {artifact_id, thread_id, body, mentions?, artifact_version?}
//   /api/v1/agent-actions/artifacts/threads/resolve  {artifact_id, thread_id, resolved_in_version?, reopen?}
//
// body and the anchor quote fields are vault-sealed by the client; the Hub
// stores and returns them verbatim. mentions: [{kind: instance|agent|user, id}].
// Writes publish resource_changed("artifact_thread") after the commit; the
// response carries each mention's routing outcome (deliveries).

ARTIFACT_THREAD_RESOURCE :: "artifact_thread"

// ---- JSON input -------------------------------------------------------------

@(private = "file")
acmt_obj_int :: proc(obj: json.Object, key: string) -> (int, domain.Domain_Error) {
	value, present := obj[key]
	if !present do return 0, {}
	#partial switch v in value {
	case json.Integer: if v >= 0 do return int(v), {}
	case json.Null: return 0, {}
	case json.String: return artifact_version_number(string(v))
	}
	return 0, domain.domain_error(.Validation_Failed, fmt.tprintf("%s must be a version number", key))
}

@(private = "file")
acmt_obj_text :: proc(obj: json.Object, key: string) -> string {
	if v, ok := obj[key].(json.String); ok do return string(v)
	return ""
}

// acmt_parse_mentions reads [{kind, id}] (the service validates them).
@(private = "file")
acmt_parse_mentions :: proc(obj: json.Object) -> ([]domain.Artifact_Mention, domain.Domain_Error) {
	raw, present := obj["mentions"]
	if !present do return nil, {}
	if _, is_null := raw.(json.Null); is_null do return nil, {}
	arr, is_arr := raw.(json.Array)
	if !is_arr do return nil, domain.domain_error(.Validation_Failed, "mentions must be an array of {kind, id}")
	if len(arr) > content_service.ARTIFACT_MENTIONS_PER_COMMENT_MAX do return nil, domain.domain_error(.Validation_Failed, fmt.tprintf("a comment may mention at most %d targets", content_service.ARTIFACT_MENTIONS_PER_COMMENT_MAX))
	out := make([]domain.Artifact_Mention, len(arr), context.temp_allocator)
	for item, i in arr {
		m, is_obj := item.(json.Object)
		if !is_obj do return nil, domain.domain_error(.Validation_Failed, "mentions must be an array of {kind, id}")
		out[i] = {kind = acmt_obj_text(m, "kind"), id = acmt_obj_text(m, "id")}
	}
	return out, {}
}

@(private = "file")
acmt_parse_comment :: proc(obj: json.Object) -> (content_service.Artifact_Comment_Input, domain.Domain_Error) {
	mentions, err := acmt_parse_mentions(obj)
	if err.code != .None do return {}, err
	return {body = acmt_obj_text(obj, "body"), mentions = mentions}, {}
}

// acmt_parse_thread reads one new thread: anchor {kind, ...} (or anchor_kind +
// anchor), the first comment and its mentions.
@(private = "file")
acmt_parse_thread :: proc(obj: json.Object) -> (content_service.Artifact_Thread_Input, domain.Domain_Error) {
	in_: content_service.Artifact_Thread_Input
	version, v_err := acmt_obj_int(obj, "artifact_version")
	if v_err.code != .None do return {}, v_err
	in_.artifact_version = version
	in_.anchor_kind = acmt_obj_text(obj, "anchor_kind")
	if anchor, present := obj["anchor"]; present {
		#partial switch a in anchor {
		case json.Null:
		case json.Object:
			if in_.anchor_kind == "" do in_.anchor_kind = acmt_obj_text(a, "kind")
			encoded, merr := json.marshal(anchor, allocator = context.temp_allocator)
			if merr != nil do return {}, domain.domain_error(.Validation_Failed, "anchor must be a JSON object")
			in_.anchor_json = string(encoded)
		case:
			return {}, domain.domain_error(.Validation_Failed, "anchor must be a JSON object")
		}
	}
	comment, c_err := acmt_parse_comment(obj)
	if c_err.code != .None do return {}, c_err
	in_.comment = comment
	return in_, {}
}

@(private = "file")
acmt_parse_reply :: proc(obj: json.Object, thread_id: string) -> (content_service.Artifact_Reply_Input, domain.Domain_Error) {
	version, v_err := acmt_obj_int(obj, "artifact_version")
	if v_err.code != .None do return {}, v_err
	comment, c_err := acmt_parse_comment(obj)
	if c_err.code != .None do return {}, c_err
	tid := thread_id if thread_id != "" else acmt_obj_text(obj, "thread_id")
	return {thread_id = tid, artifact_version = version, comment = comment}, {}
}

@(private = "file")
acmt_parse_object :: proc(raw: string) -> (json.Object, domain.Domain_Error) {
	parsed, perr := json.parse_string(raw, allocator = context.temp_allocator, parse_integers = true)
	if perr != nil do return nil, domain.domain_error(.Validation_Failed, "request body must be a JSON object")
	obj, is_obj := parsed.(json.Object)
	if !is_obj do return nil, domain.domain_error(.Validation_Failed, "request body must be a JSON object")
	return obj, {}
}

@(private = "file")
acmt_parse_batch :: proc(obj: json.Object) -> (content_service.Artifact_Review_Batch_Input, domain.Domain_Error) {
	read_array :: proc(obj: json.Object, key: string) -> (json.Array, domain.Domain_Error) {
		raw, present := obj[key]
		if !present do return nil, {}
		if _, is_null := raw.(json.Null); is_null do return nil, {}
		arr, is_arr := raw.(json.Array)
		if !is_arr do return nil, domain.domain_error(.Validation_Failed, fmt.tprintf("%s must be an array", key))
		if len(arr) > content_service.ARTIFACT_REVIEW_BATCH_MAX_ITEMS do return nil, domain.domain_error(.Validation_Failed, fmt.tprintf("a review batch may hold at most %d comments", content_service.ARTIFACT_REVIEW_BATCH_MAX_ITEMS))
		return arr, {}
	}
	threads_raw, t_err := read_array(obj, "threads")
	if t_err.code != .None do return {}, t_err
	replies_raw, r_err := read_array(obj, "replies")
	if r_err.code != .None do return {}, r_err
	batch: content_service.Artifact_Review_Batch_Input
	batch.threads = make([]content_service.Artifact_Thread_Input, len(threads_raw), context.temp_allocator)
	batch.replies = make([]content_service.Artifact_Reply_Input, len(replies_raw), context.temp_allocator)
	for item, i in threads_raw {
		o, is_obj := item.(json.Object)
		if !is_obj do return {}, domain.domain_error(.Validation_Failed, "threads must be an array of objects")
		th, err := acmt_parse_thread(o)
		if err.code != .None do return {}, err
		batch.threads[i] = th
	}
	for item, i in replies_raw {
		o, is_obj := item.(json.Object)
		if !is_obj do return {}, domain.domain_error(.Validation_Failed, "replies must be an array of objects")
		r, err := acmt_parse_reply(o, "")
		if err.code != .None do return {}, err
		batch.replies[i] = r
	}
	return batch, {}
}

// ---- JSON output ------------------------------------------------------------

// acmt_qstr writes s as a quoted, escaped JSON string
// (write_handler_json_string escapes only; it adds no quotes).
@(private = "file")
acmt_qstr :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	write_handler_json_string(b, s)
	strings.write_byte(b, '"')
}

write_artifact_mentions_json :: proc(b: ^strings.Builder, mentions: []domain.Artifact_Mention) {
	strings.write_byte(b, '[')
	for m, i in mentions {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_string(b, `{"kind":`); acmt_qstr(b, m.kind)
		strings.write_string(b, `,"id":`); acmt_qstr(b, m.id)
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, ']')
}

@(private = "file")
acmt_write_fields :: proc(b: ^strings.Builder, fields: [][2]string) {
	for f in fields {
		strings.write_string(b, ",\""); strings.write_string(b, f[0]); strings.write_string(b, "\":")
		acmt_qstr(b, f[1])
	}
}

write_artifact_comment_json :: proc(b: ^strings.Builder, c: domain.Artifact_Comment) {
	strings.write_string(b, `{"comment_id":`); acmt_qstr(b, c.comment_id)
	acmt_write_fields(b, {{"thread_id", c.thread_id}, {"artifact_id", c.artifact_id}, {"body", c.body}, {"author_kind", c.author_kind}, {"author_id", c.author_id}, {"author_instance_id", c.author_instance_id}, {"batch_id", c.batch_id}, {"created_at", c.created_at}, {"updated_at", c.updated_at}})
	strings.write_string(b, `,"artifact_version":`); strings.write_int(b, c.artifact_version)
	strings.write_string(b, `,"mentions":`); write_artifact_mentions_json(b, c.mentions)
	strings.write_byte(b, '}')
}

// write_artifact_thread_json writes one thread with its comments. anchor is
// the server-normalized anchor object (sealed quote fields verbatim).
write_artifact_thread_json :: proc(b: ^strings.Builder, t: domain.Artifact_Comment_Thread) {
	strings.write_string(b, `{"thread_id":`); acmt_qstr(b, t.thread_id)
	acmt_write_fields(b, {{"artifact_id", t.artifact_id}, {"status", t.status}, {"anchor_kind", t.anchor_kind}, {"resolved_by", t.resolved_by}, {"resolved_at", t.resolved_at}, {"created_by_kind", t.created_by_kind}, {"created_by_id", t.created_by_id}, {"created_by_instance_id", t.created_by_instance_id}, {"batch_id", t.batch_id}, {"created_at", t.created_at}, {"updated_at", t.updated_at}})
	strings.write_string(b, `,"artifact_version":`); strings.write_int(b, t.artifact_version)
	strings.write_string(b, `,"resolved_in_version":`); strings.write_int(b, t.resolved_in_version)
	strings.write_string(b, `,"anchor":`); strings.write_string(b, json_or_empty_object(t.anchor_json))
	strings.write_string(b, `,"comment_count":`); strings.write_int(b, len(t.comments) if len(t.comments) > 0 else t.comment_count)
	strings.write_string(b, `,"comments":[`)
	for c, i in t.comments {
		if i > 0 do strings.write_byte(b, ',')
		write_artifact_comment_json(b, c)
	}
	strings.write_string(b, "]}")
}

write_artifact_threads_json :: proc(b: ^strings.Builder, threads: []domain.Artifact_Comment_Thread) {
	strings.write_byte(b, '[')
	for t, i in threads {
		if i > 0 do strings.write_byte(b, ',')
		write_artifact_thread_json(b, t)
	}
	strings.write_byte(b, ']')
}

@(private = "file")
acmt_write_result_tail :: proc(b: ^strings.Builder, r: content_service.Artifact_Comment_Result) {
	strings.write_string(b, `,"batch_id":`); acmt_qstr(b, r.batch_id)
	strings.write_string(b, `,"comment_ids":[`)
	for id, i in r.comment_ids {
		if i > 0 do strings.write_byte(b, ',')
		acmt_qstr(b, id)
	}
	strings.write_string(b, `],"deliveries":[`)
	for d, i in r.deliveries {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_string(b, `{"kind":`); acmt_qstr(b, d.kind)
		strings.write_string(b, `,"id":`); acmt_qstr(b, d.id)
		strings.write_string(b, `,"target_instance_id":`); acmt_qstr(b, d.target_instance_id)
		strings.write_string(b, `,"delivery":`); acmt_qstr(b, d.delivery)
		strings.write_byte(b, '}')
	}
	strings.write_string(b, `],"wakes":`); strings.write_int(b, r.wakes)
}

// publish_artifact_thread_event tells open viewers a thread changed. ids and
// status only; never bodies or quotes.
publish_artifact_thread_event :: proc(bus: ^events.User_Event_Bus, owner, artifact_id, thread_id, change, status, batch_id: string) {
	if bus == nil || owner == "" || thread_id == "" do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"artifact_id":`); acmt_qstr(&b, artifact_id)
	strings.write_string(&b, `,"thread_id":`); acmt_qstr(&b, thread_id)
	strings.write_string(&b, `,"status":`); acmt_qstr(&b, status)
	strings.write_string(&b, `,"batch_id":`); acmt_qstr(&b, batch_id)
	strings.write_byte(&b, '}')
	events.publish_resource_changed(bus, owner, ARTIFACT_THREAD_RESOURCE, thread_id, change, strings.to_string(b))
}

// acmt_respond_write re-reads the touched threads (post-commit) and answers
// {threads:[...], thread?:{...}, batch_id, comment_ids, deliveries, wakes};
// it also publishes one resource_changed per touched thread.
@(private = "file")
acmt_respond_write :: proc(content: ^content_service.Content_Service, bus: ^events.User_Event_Bus, auth: contracts.Auth_Context, artifact_id: string, r: content_service.Artifact_Comment_Result, change: string, single: bool, req: Request) -> Response {
	b := strings.builder_make()
	strings.write_string(&b, `{"threads":[`)
	first_thread: domain.Artifact_Comment_Thread
	have_first := false
	n := 0
	for tid in r.thread_ids {
		th, err := content_service.get_artifact_thread(content, auth, artifact_id, tid)
		if err.code != .None do continue
		if n > 0 do strings.write_byte(&b, ',')
		write_artifact_thread_json(&b, th)
		n += 1
		publish_artifact_thread_event(bus, auth.user_id, artifact_id, tid, change, th.status, r.batch_id)
		if !have_first {
			first_thread = th
			have_first = true
		} else {
			domain.artifact_comment_thread_destroy(&th)
		}
	}
	strings.write_byte(&b, ']')
	if single && have_first {
		strings.write_string(&b, `,"thread":`)
		write_artifact_thread_json(&b, first_thread)
	}
	if have_first do domain.artifact_comment_thread_destroy(&first_thread)
	acmt_write_result_tail(&b, r)
	strings.write_byte(&b, '}')
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req), 201)
}

@(private = "file")
acmt_respond_thread :: proc(content: ^content_service.Content_Service, auth: contracts.Auth_Context, artifact_id, thread_id: string, req: Request) -> Response {
	th, err := content_service.get_artifact_thread(content, auth, artifact_id, thread_id)
	if err.code != .None do return respond_error(err, req.request_id)
	defer domain.artifact_comment_thread_destroy(&th)
	b := strings.builder_make()
	strings.write_string(&b, `{"thread":`)
	write_artifact_thread_json(&b, th)
	strings.write_byte(&b, '}')
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req), 200)
}

@(private = "file")
acmt_list_response :: proc(threads: []domain.Artifact_Comment_Thread, req: Request) -> Response {
	open := 0
	for t in threads do if t.status == domain.ARTIFACT_THREAD_STATUS_OPEN do open += 1
	b := strings.builder_make()
	strings.write_string(&b, `{"threads":`)
	write_artifact_threads_json(&b, threads)
	strings.write_string(&b, `,"count":`); strings.write_int(&b, len(threads))
	strings.write_string(&b, `,"open_count":`); strings.write_int(&b, open)
	strings.write_byte(&b, '}')
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req), 200)
}

// ---- REST handlers -----------------------------------------------------------

list_artifact_threads_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req); if !ok do return resp
	filter := domain.Artifact_Thread_Filter{status = query_value(req.query, "status")}
	version, v_err := artifact_version_number(query_value(req.query, "version"))
	if v_err.code != .None do return respond_error(v_err, req.request_id)
	filter.version = version
	if raw := query_value(req.query, "limit"); raw != "" {
		n, parsed := strconv.parse_int(raw, 10)
		if !parsed || n < 1 do return respond_error(domain.domain_error(.Validation_Failed, "limit must be a positive integer"), req.request_id)
		filter.limit = n
	}
	threads, err := content_service.list_artifact_threads(h.content, auth, path_part(req.path, 4), filter)
	if err.code != .None do return respond_error(err, req.request_id)
	defer domain.artifact_comment_threads_destroy(threads)
	return acmt_list_response(threads, req)
}

create_artifact_thread_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req); if !ok do return resp
	obj, perr := acmt_parse_object(req.body)
	if perr.code != .None do return respond_error(perr, req.request_id)
	input, in_err := acmt_parse_thread(obj)
	if in_err.code != .None do return respond_error(in_err, req.request_id)
	id := path_part(req.path, 4)
	r, err := content_service.create_artifact_thread(h.content, auth, id, input, content_service.artifact_author_user(auth))
	if err.code != .None do return respond_error(err, req.request_id)
	return acmt_respond_write(h.content, h.event_bus, auth, id, r, "created", true, req)
}

reply_artifact_thread_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req); if !ok do return resp
	obj, perr := acmt_parse_object(req.body)
	if perr.code != .None do return respond_error(perr, req.request_id)
	input, in_err := acmt_parse_reply(obj, path_part(req.path, 6))
	if in_err.code != .None do return respond_error(in_err, req.request_id)
	id := path_part(req.path, 4)
	r, err := content_service.reply_artifact_thread(h.content, auth, id, input, content_service.artifact_author_user(auth))
	if err.code != .None do return respond_error(err, req.request_id)
	return acmt_respond_write(h.content, h.event_bus, auth, id, r, "replied", true, req)
}

// patch_artifact_thread_handler: {status: open|resolved, resolved_in_version?}.
patch_artifact_thread_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req); if !ok do return resp
	obj, perr := acmt_parse_object(req.body)
	if perr.code != .None do return respond_error(perr, req.request_id)
	status := acmt_obj_text(obj, "status")
	if status == "" do return respond_error(domain.domain_error(.Validation_Failed, "status is required (open or resolved)"), req.request_id)
	resolved_in, v_err := acmt_obj_int(obj, "resolved_in_version")
	if v_err.code != .None do return respond_error(v_err, req.request_id)
	id, tid := path_part(req.path, 4), path_part(req.path, 6)
	if err := content_service.set_artifact_thread_status(h.content, auth, id, tid, status, resolved_in, content_service.artifact_author_user(auth)); err.code != .None do return respond_error(err, req.request_id)
	publish_artifact_thread_event(h.event_bus, auth.user_id, id, tid, "status_changed", status, "")
	return acmt_respond_thread(h.content, auth, id, tid, req)
}

delete_artifact_comment_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req); if !ok do return resp
	id, tid, cid := path_part(req.path, 4), path_part(req.path, 6), path_part(req.path, 8)
	thread_deleted, err := content_service.delete_artifact_comment(h.content, auth, id, tid, cid)
	if err.code != .None do return respond_error(err, req.request_id)
	publish_artifact_thread_event(h.event_bus, auth.user_id, id, tid, "thread_deleted" if thread_deleted else "comment_deleted", "", "")
	b := strings.builder_make()
	strings.write_string(&b, `{"deleted":true,"comment_id":`); acmt_qstr(&b, cid)
	strings.write_string(&b, `,"thread_id":`); acmt_qstr(&b, tid)
	strings.write_string(&b, `,"thread_deleted":`); strings.write_string(&b, "true" if thread_deleted else "false")
	strings.write_byte(&b, '}')
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req), 200)
}

// artifact_review_batch_handler creates every pin and reply of a review in one
// transaction and sends ONE wake per mentioned running instance.
artifact_review_batch_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req); if !ok do return resp
	obj, perr := acmt_parse_object(req.body)
	if perr.code != .None do return respond_error(perr, req.request_id)
	batch, in_err := acmt_parse_batch(obj)
	if in_err.code != .None do return respond_error(in_err, req.request_id)
	id := path_part(req.path, 4)
	r, err := content_service.submit_artifact_review_batch(h.content, auth, id, batch, content_service.artifact_author_user(auth))
	if err.code != .None do return respond_error(err, req.request_id)
	return acmt_respond_write(h.content, h.event_bus, auth, id, r, "review_submitted", false, req)
}

// ---- Agent actions -------------------------------------------------------------

@(private = "file")
acmt_action_params :: proc(req: Request) -> (json.Object, string, domain.Domain_Error) {
	raw := json_object_raw(req.body, "params", context.temp_allocator)
	if raw == "" do return nil, "", domain.domain_error(.Validation_Failed, "params object is required")
	obj, err := acmt_parse_object(raw)
	if err.code != .None do return nil, "", err
	id := acmt_obj_text(obj, "artifact_id")
	if id == "" do id = acmt_obj_text(obj, "artifact")
	if id == "" do return nil, "", domain.domain_error(.Validation_Failed, "artifact_id is required")
	return obj, id, {}
}

agent_action_artifact_threads_list_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, inst, ok, resp := require_instance_action_auth(h, req)
	if !ok do return resp
	params, id, perr := acmt_action_params(req)
	if perr.code != .None do return respond_error(perr, req.request_id)
	filter := domain.Artifact_Thread_Filter{status = acmt_obj_text(params, "status")}
	if open_only, is_bool := params["open_only"].(json.Boolean); is_bool && bool(open_only) do filter.status = domain.ARTIFACT_THREAD_STATUS_OPEN
	version, v_err := acmt_obj_int(params, "version")
	if v_err.code != .None do return respond_error(v_err, req.request_id)
	filter.version = version
	threads, err := content_service.list_artifact_threads(h.content, auth, id, filter)
	if err.code != .None do return respond_error(err, req.request_id)
	defer domain.artifact_comment_threads_destroy(threads)
	publish_agent_action(h, inst, "artifact_threads_list", "read artifact comments")
	return acmt_list_response(threads, req)
}

agent_action_artifact_threads_create_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, inst, ok, resp := require_instance_action_auth(h, req)
	if !ok do return resp
	params, id, perr := acmt_action_params(req)
	if perr.code != .None do return respond_error(perr, req.request_id)
	input, in_err := acmt_parse_thread(params)
	if in_err.code != .None do return respond_error(in_err, req.request_id)
	r, err := content_service.create_artifact_thread(h.content, auth, id, input, content_service.artifact_author_agent(inst.agent_id, inst.agent_instance_id))
	if err.code != .None do return respond_error(err, req.request_id)
	publish_agent_action(h, inst, "artifact_thread_create", "commented on an artifact")
	return acmt_respond_write(h.content, h.event_bus, auth, id, r, "created", true, req)
}

agent_action_artifact_threads_reply_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, inst, ok, resp := require_instance_action_auth(h, req)
	if !ok do return resp
	params, id, perr := acmt_action_params(req)
	if perr.code != .None do return respond_error(perr, req.request_id)
	input, in_err := acmt_parse_reply(params, "")
	if in_err.code != .None do return respond_error(in_err, req.request_id)
	r, err := content_service.reply_artifact_thread(h.content, auth, id, input, content_service.artifact_author_agent(inst.agent_id, inst.agent_instance_id))
	if err.code != .None do return respond_error(err, req.request_id)
	publish_agent_action(h, inst, "artifact_thread_reply", "replied to an artifact comment")
	return acmt_respond_write(h.content, h.event_bus, auth, id, r, "replied", true, req)
}

// agent_action_artifact_threads_resolve_handler resolves a thread (optionally
// in a given version, e.g. the version that addressed it) or reopens it with
// reopen:true.
agent_action_artifact_threads_resolve_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, inst, ok, resp := require_instance_action_auth(h, req)
	if !ok do return resp
	params, id, perr := acmt_action_params(req)
	if perr.code != .None do return respond_error(perr, req.request_id)
	tid := acmt_obj_text(params, "thread_id")
	if tid == "" do return respond_error(domain.domain_error(.Validation_Failed, "thread_id is required"), req.request_id)
	resolved_in, v_err := acmt_obj_int(params, "resolved_in_version")
	if v_err.code != .None do return respond_error(v_err, req.request_id)
	status := domain.ARTIFACT_THREAD_STATUS_RESOLVED
	if reopen, is_bool := params["reopen"].(json.Boolean); is_bool && bool(reopen) do status = domain.ARTIFACT_THREAD_STATUS_OPEN
	if err := content_service.set_artifact_thread_status(h.content, auth, id, tid, status, resolved_in, content_service.artifact_author_agent(inst.agent_id, inst.agent_instance_id)); err.code != .None do return respond_error(err, req.request_id)
	publish_agent_action(h, inst, "artifact_thread_resolve", "resolved an artifact comment" if status == domain.ARTIFACT_THREAD_STATUS_RESOLVED else "reopened an artifact comment")
	publish_artifact_thread_event(h.event_bus, auth.user_id, id, tid, "status_changed", status, "")
	return acmt_respond_thread(h.content, auth, id, tid, req)
}

// agent_action_artifact_threads_mentions_handler lists, across all of the
// owner's artifacts, the threads that mention the calling instance (or its
// agent, on artifacts of its chain/project), newest mention first (REQ-AML-1..3).
// params (all optional): status open|resolved|any (default open), since,
// limit (default 50, max 200), cursor, include_comments. Rows carry ids and
// numbers; comments (vault-sealed) only with include_comments. Resolve or
// reopen a row with artifacts/threads/resolve.
agent_action_artifact_threads_mentions_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, inst, ok, resp := require_instance_action_auth(h, req)
	if !ok do return resp
	params: json.Object
	if raw := json_object_raw(req.body, "params", context.temp_allocator); raw != "" {
		obj, perr := acmt_parse_object(raw)
		if perr.code != .None do return respond_error(perr, req.request_id)
		params = obj
	}
	limit, l_err := acmt_obj_int(params, "limit")
	if l_err.code != .None do return respond_error(l_err, req.request_id)
	include_comments := false
	if v, is_bool := params["include_comments"].(json.Boolean); is_bool do include_comments = bool(v)
	rows, err := content_service.list_artifact_mention_threads(h.content, auth, inst, acmt_obj_text(params, "status"), acmt_obj_text(params, "since"), acmt_obj_text(params, "cursor"), limit, include_comments)
	if err.code != .None do return respond_error(err, req.request_id)
	defer domain.artifact_mention_threads_destroy(rows)
	publish_agent_action(h, inst, "artifact_threads_mentions", "looked up artifact comments that mention it")
	effective_limit := limit if limit > 0 else 50
	b := strings.builder_make()
	strings.write_string(&b, `{"threads":[`)
	open := 0
	for r, i in rows {
		if i > 0 do strings.write_byte(&b, ',')
		if r.thread.status == domain.ARTIFACT_THREAD_STATUS_OPEN do open += 1
		strings.write_string(&b, `{"mentioned_as":`); acmt_qstr(&b, r.mentioned_as)
		strings.write_string(&b, `,"last_mentioned_at":`); acmt_qstr(&b, r.last_mentioned_at)
		strings.write_string(&b, `,"mentioning_comment_ids":[`)
		for id, j in r.mentioning_comment_ids {
			if j > 0 do strings.write_byte(&b, ',')
			acmt_qstr(&b, id)
		}
		strings.write_string(&b, `],"thread":`)
		write_artifact_thread_json(&b, r.thread)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `],"count":`); strings.write_int(&b, len(rows))
	strings.write_string(&b, `,"open_count":`); strings.write_int(&b, open)
	strings.write_string(&b, `,"next_cursor":`)
	if len(rows) > 0 && len(rows) >= min(effective_limit, 200) {
		acmt_qstr(&b, content_service.artifact_mention_cursor(rows[len(rows) - 1], context.temp_allocator))
	} else {
		strings.write_string(&b, `""`)
	}
	strings.write_byte(&b, '}')
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req), 200)
}
