package http

import "core:fmt"
import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "core:time"
import voice_calls "odin_test:hub/service/voice"
import "core:sync"
import internal_b64 "core:encoding/base64"

import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import domain "odin_test:hub/domain"
import auth_service "odin_test:hub/service/auth"
import agent_service "odin_test:hub/service/agent"
import content_service "odin_test:hub/service/content"
import bots_service "odin_test:hub/service/bots"
import events "odin_test:hub/service/events"
import "core:slice"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

Content_Handlers :: struct {
    voice_calls: ^Voice_Handlers, voice_notes: ^bots_service.Bots_Service, auth: ^auth_service.Auth_Service, agents: ^agent_service.Agent_Service, content: ^content_service.Content_Service, event_bus: ^events.User_Event_Bus, agent_writes: ^iface.Agent_Write_Repository, write_policy: Conversation_Write_Policy }

list_memories_handler :: proc(ctx:rawptr, req:Request)->Response{
	h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp
	limit:=query_int(req.query,"limit",50)
	if limit<=0 do limit=50
	if limit>200 do limit=200
	cursor:=query_value(req.query,"cursor")
	status:=query_value(req.query,"status")
	type_str:=query_value(req.query,"type")
	// Targeting filters accept the plural list names (agent_ids/project_ids/
	// bridge_ids/template_ids) as a CSV or repeated query param, falling back to
	// the singular name. Memory_Filter narrows by a single value per dimension, so
	// the first token is used; a memory matches when its list is empty (global) OR
	// contains the value.
	agent_id:=memory_filter_query(req.query,"agent_ids","agent_id")
	project_id:=memory_filter_query(req.query,"project_ids","project_id")
	bridge_id:=memory_filter_query(req.query,"bridge_ids","bridge_id")
	template_id:=memory_filter_query(req.query,"template_ids","template_id")
	filter:=content_service.Memory_Filter{status=status,type=type_str,agent_id=agent_id,project_id=domain.Project_ID(project_id),bridge_id=bridge_id,template_id=template_id}
	rows,err:=content_service.list_memories(h.content,auth,filter,limit,cursor)
	if err.code!=.None do return respond_error(err,req.request_id)
	defer delete(rows)
	b:=strings.builder_make(); strings.write_byte(&b,'[')
	next_cursor:=""
	for r,i in rows{ if i>0 do strings.write_byte(&b,','); write_memory_json(&b,r,true); next_cursor=r.updated_at }
	strings.write_byte(&b,']')
	has_more:=len(rows)>=limit
	return respond_list(strings.to_string(b),contracts.API_Page{limit=limit,next_cursor=next_cursor if has_more else "",has_more=has_more},req.request_id,auth_ctx_server_time(req))
}
create_memory_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth_any(h.auth, req)
	if !ok do return resp
	input := memory_input(req.body)
	if auth.kind == .Instance_Token {
		if input.status != "" && input.status != "pending" && input.status != "active" {
			return respond_error(
				domain.domain_error(
					.Validation_Failed,
					"status must be \"pending\" or \"active\"",
					`{"code":"memory_status_invalid"}`,
				),
				req.request_id,
			)
		}
		input.proposed_by_instance_id = auth.agent_instance_id
	}
	project_ids, template_ids, agent_ids, scope_err := memory_request_scope(req.body, content_service.memory_scope_instance_project(h.content, auth))
	if scope_err.code != .None do return respond_error(scope_err, req.request_id)
	input.project_ids = project_ids
	input.template_ids = template_ids
	input.agent_ids = agent_ids
	m, saved, err := content_service.create_memory(h.content, auth, input)
	if !saved do return respond_error(err, req.request_id)
	record_agent_write(
		h.agent_writes,
		auth,
		domain.AGENT_WRITE_KIND_MEMORY,
		m.memory_id,
		domain.AGENT_WRITE_ACTION_CREATE,
		agent_write_body_fields(req.body, AGENT_WRITE_MEMORY_FIELDS),
	)
	b := strings.builder_make()
	write_memory_json(&b, m, false)
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req), 201)
}

memory_detail_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; m,got,err:=content_service.get_memory(h.content,auth,path_part(req.path,4)); if !got do return respond_error(err,req.request_id); b:=strings.builder_make(); write_memory_json(&b,m,false); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req)) }
patch_memory_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth_any(h.auth, req)
	if !ok do return resp
	id := path_part(req.path, 4)
	input, _, scope_err := memory_request_update(req.body)
	if scope_err.code != .None do return respond_error(scope_err, req.request_id)
	m, updated, err := content_service.update_memory(h.content, auth, id, input)
	if !updated do return respond_error(err, req.request_id)
	record_agent_write(
		h.agent_writes,
		auth,
		domain.AGENT_WRITE_KIND_MEMORY,
		m.memory_id,
		domain.AGENT_WRITE_ACTION_UPDATE,
		agent_write_memory_update_fields(input),
	)
	b := strings.builder_make()
	write_memory_json(&b, m, false)
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req))
}

memory_action_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx); auth, ok, resp := require_auth_any(h.auth, req); if !ok do return resp
	id := path_part(req.path, 4)
	action := path_part(req.path, 5)

	if auth.kind == .Instance_Token {
		if action == "approve" || action == "reject" do return respond_error(domain.domain_error(.Forbidden, "only the user can approve or reject memory proposals", `{"code":"user_only"}`), req.request_id)
		if action == "archive" {
			current, found, get_err := content_service.get_memory(h.content, auth, id)
			if !found do return respond_error(get_err, req.request_id)
			if current.status != "active" do return respond_error(domain.domain_error(.Conflict, "only active memories can be archived by an agent", `{"code":"memory_not_active"}`), req.request_id)
		}
	}
	m: domain.Memory; good := false; err: domain.Domain_Error
	if action == "approve" {
		input, has_edits, scope_err := memory_request_update(req.body)
		if scope_err.code != .None do return respond_error(scope_err, req.request_id)
		m, good, err = content_service.approve_memory(h.content, auth, id, input, has_edits)
	} else if action == "reject" {
		m, good, err = content_service.reject_memory(h.content, auth, id)
	} else if action == "restore" {
		m, good, err = content_service.restore_memory(h.content, auth, id)
	} else if action == "archive" {
		m, good, err = content_service.archive_memory(h.content, auth, id)
	} else {
		return respond_error(domain.domain_error(.Not_Found, "route not found"), req.request_id)
	}
	if !good do return respond_error(err, req.request_id)
	if action == "archive" do record_agent_write(h.agent_writes, auth, domain.AGENT_WRITE_KIND_MEMORY, m.memory_id, domain.AGENT_WRITE_ACTION_ARCHIVE, nil)
	b := strings.builder_make(); write_memory_json(&b, m, false)
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req))
}

list_chats_handler :: proc(ctx:rawptr, req:Request)->Response{
	h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp
	limit:=query_int(req.query,"limit",50); if limit<=0 do limit=50; if limit>200 do limit=200
	cursor:=query_value(req.query,"cursor")
	// Standard chat-list affordances are additive/optional. The existing sidebar
	// path keeps working with bare /chats?limit=N, while richer consumers can ask
	// for conventional includes/sort without receiving a different envelope.
	include:=query_value(req.query,"include"); sort:=query_value(req.query,"sort"); order:=query_value(req.query,"order"); _=include; _=sort; _=order
	// Optional "active only" filter: ?active=true (or ?status=active) returns only
	// conversations whose bound agent instance is in a live runtime state, so the
	// sidebar can show just the running agents. Filtering is applied AFTER the
	// durable list fetch (conversations have no runtime column; liveness lives on
	// the instance), so pagination still advances by the underlying rows.
	active_only:=query_bool(req.query,"active",false) || query_value(req.query,"status")=="active"
	rows,err:=content_service.list_conversations(h.content,auth,limit,cursor); if err.code!=.None do return respond_error(err,req.request_id)
	b:=strings.builder_make(); strings.write_byte(&b,'[')
	next:=""; emitted:=0
	for r,i in rows{
		next=chat_page_cursor(r)
		if active_only && !chat_instance_runtime_active(r,h,auth) do continue
		if emitted>0 do strings.write_byte(&b,','); write_chat_json_with_runtime(&b,r,h,auth); emitted+=1
		_=i
	}
	strings.write_byte(&b,']')
	has_more:=len(rows)>=limit
	return respond_list(strings.to_string(b),contracts.API_Page{limit=limit,next_cursor=next if has_more else "",has_more=has_more},req.request_id,auth_ctx_server_time(req))
}
// get_chat_by_instance_handler resolves the SINGLE conversation bound to an agent
// instance: GET /api/v1/chats/by-instance/{agent_instance_id}. The conversation
// UI polls this instead of listing all chats to .find() one, so a conversation
// page's periodic refresh is O(1) instead of fetching the whole inbox.
get_chat_by_instance_handler :: proc(ctx:rawptr, req:Request)->Response{
	h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp
	instance_id:=path_part(req.path,5)
	if strings.trim_space(instance_id)=="" do return respond_error(domain.domain_error(.Validation_Failed,"agent_instance_id is required"),req.request_id)
	c,found,find_err:=content_service.get_conversation_by_instance(h.content,auth,instance_id)
	if !found do return respond_error(find_err,req.request_id)
	policy, policy_err := conversation_write_state(h, auth, c.conversation_id)
	if policy_err.code != .None do return respond_error(policy_err, req.request_id)
	b:=strings.builder_make(); write_chat_json_with_runtime(&b,c,h,auth,&policy)
	return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req))
}
create_chat_handler :: proc(ctx:rawptr, req:Request)->Response{
	h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp
	input:=chat_input(req.body)
	if input.agent_instance_id=="" {
		if h.agents==nil do return respond_error(domain.domain_error(.Internal_Error,"agent service is not configured"),req.request_id)
		initial:=content_service.Message_Input{body=input.initial_body,artifact_ids_json=input.artifact_ids_json}
		if strings.trim_space(input.initial_body)!="" { if msg_ok,msg_err:=content_service.validate_initial_message(h.content,auth,initial); !msg_ok do return respond_error(msg_err,req.request_id) }
		inst,created,create_err:=agent_service.create_instance(h.agents,auth,agent_service.Create_Instance_Input{agent_id=input.agent_id,bridge_id=input.bridge_id,provider=input.provider,provider_profile=input.provider_profile,model=input.model,project_id=input.project_id,chain_id=input.chain_id,provider_group_id=input.provider_group_id,provider_group_strategy=input.provider_group_strategy,project_coordinator=jsonx.extract_bool(req.body,"project_coordinator",false,true)})
		if !created do return respond_error(create_err,req.request_id)
		c,found,find_err:=content_service.get_conversation_by_instance(h.content,auth,inst.agent_instance_id)
		if !found do return respond_error(find_err,req.request_id)
		publish_instance_changed(h.event_bus,inst,"created")
		publish_implicit_chain_created(h.event_bus,input.chain_id,inst)
		// Send the initial message when present, but do NOT derive the conversation
		// title from it: seeding the title from the first message discourages long
		// messages. The per-run default title ('<agent-name> #<n>', title_source=
		// default) stays in place so the activity-gated title-nudge engine
		// (title_nudge.odin) can set a real title later.
		// The instance and its conversation are committed by create_instance, so
		// announce the conversation before the optional initial send: a failed
		// send must not hide a conversation that already exists.
		publish_conversation_changed(h.event_bus,c,"created")
		if strings.trim_space(input.initial_body)!="" { m,sent,send_err := content_service.send_message(h.content,auth,c.conversation_id,initial); if !sent do return respond_error(send_err,req.request_id); updated,updated_ok,updated_err:=content_service.get_conversation(h.content,auth,c.conversation_id); if !updated_ok do return respond_error(updated_err,req.request_id); c=updated; publish_chat_message_created(h.event_bus,c,m) }
		b:=strings.builder_make(); write_chat_json(&b,c); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req),201)
	}
	c,saved,err:=content_service.create_conversation(h.content,auth,input); if !saved do return respond_error(err,req.request_id); publish_conversation_changed(h.event_bus,c,"created"); b:=strings.builder_make(); write_chat_json(&b,c); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req),201)
}
patch_chat_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; c,saved,err:=content_service.update_conversation_title(h.content,auth,path_part(req.path,4),json_string(req.body,"title")); if !saved do return respond_error(err,req.request_id); publish_conversation_changed(h.event_bus, c, "updated"); b:=strings.builder_make(); write_chat_json(&b,c); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req)) }
list_chat_messages_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; limit:=query_int(req.query,"limit",50); cursor:=query_value(req.query,"cursor"); rows,err:=content_service.list_user_visible_messages(h.content,auth,path_part(req.path,4),limit,cursor); if err.code!=.None do return respond_error(err,req.request_id); b:=strings.builder_make(); strings.write_byte(&b,'['); next:=""; for r,i in rows{ if i>0 do strings.write_byte(&b,','); write_message_json(&b,r,h.content); next=strings.concatenate({r.created_at,"|",r.message_id},context.temp_allocator)}; strings.write_byte(&b,']'); has_more:=len(rows)>=limit; return respond_list(strings.to_string(b),contracts.API_Page{limit=limit,next_cursor=next if has_more else "",has_more=has_more},req.request_id,auth_ctx_server_time(req)) }
send_chat_message_handler :: proc(ctx: rawptr, req: Request) -> Response {
    h := (^Content_Handlers)(ctx)
    auth, ok, refusal := require_auth(h.auth, req)
    if !ok do return refusal
    cid := path_part(req.path, 4)
    metadata, valid_metadata := user_message_metadata(req.body)
    if !valid_metadata do return respond_error(domain.domain_error(.Validation_Failed, "invalid chat message metadata"), req.request_id)
    live_transcript := metadata != "" && json_object_string(metadata, "voice", "source") == "call"
    // Browser call transcripts carry an ephemeral focus claim separate from
    // durable voice metadata. Check and deliver under the transfer fence so
    // an HTTP request already in flight cannot land on the retired holder.
    if raw := json_object_raw(req.body, "call_focus"); raw != "" {
        claim: contracts.Voice_Call_Claim
        if _, valid := voice_body_with_limit(Request{body = raw}, &claim, 1024, "session_id", "device_id", "epoch");
            h.voice_calls == nil || !valid || !voice_call_claim_valid(claim) {
            return respond_error(domain.domain_error(.Validation_Failed, "invalid voice call focus"), req.request_id)
        }
        lock := voice_focus_lock(h.voice_calls, auth.user_id)
        sync.mutex_lock(lock)
        defer sync.mutex_unlock(lock)
        current, found := voice_calls.call_current(&h.voice_calls.live.calls, auth.user_id, time.now())
        if !found || current.conversation_id != cid || current.epoch != claim.epoch ||
            !voice_calls.call_matches_device(current, claim.session_id, claim.device_id, claim.epoch) || current.socket == 0 {
            return respond_error(domain.domain_error(.Conflict, "voice call focus changed"), req.request_id)
        }
        // Agent handoffs never launch a recipient, including a transcript
        // that races with the recipient stopping after attachment.
        if current.previous_agent_id != "" {
            inst, live, _ := agent_service.get_instance(h.agents, auth, current.agent_instance_id)
            defer if live do domain.agent_instance_destroy(&inst)
            if !live || !voice_transfer_ready(h.voice_calls, inst) {
                return respond_error(domain.domain_error(.Conflict, "the call recipient is no longer ready"), req.request_id)
            }
        }
        return send_chat_message(h, req, auth, cid, metadata, allow_wake = current.previous_agent_id == "")
    }
    if live_transcript {
        return respond_error(domain.domain_error(.Conflict, "live call transcripts require a current voice call focus; reconnect the call"), req.request_id)
    }
    return send_chat_message(h, req, auth, cid, metadata)
}

send_chat_message :: proc(h: ^Content_Handlers, req: Request, auth: contracts.Auth_Context, cid, metadata: string, allow_wake := true) -> Response {
    policy, err := conversation_write_state(h, auth, cid)
    if err.code != .None do return respond_error(err, req.request_id)
    input := message_input(req.body)
    input.metadata_json = metadata
    m: domain.Chat_Message
    delivery: content_service.Message_Delivery
    ok: bool
    created := true
    if policy.generation > 0 {
        m, delivery, created, err = send_generation_message(h, auth, cid, input, req.body)
    } else {
        if allow_wake {
            // An offline or removed bridge does not refuse the send: the message
            // is stored and answers delivery pending (for a stopped agent,
            // agent_not_running) until the agent next starts.
            if restarted, start_err := restart_stopped_conversation_instance(h, auth, cid, .User_Message); !restarted && !message_start_blocked_by_bridge(start_err) do return respond_error(start_err, req.request_id)
        }
        m, delivery, ok, err = content_service.send_message_delivered(h.content, auth, cid, input)
        if !ok do return respond_error(err, req.request_id)
    }
    if err.code != .None do return respond_error(err, req.request_id)
    if created {
        publish_user_message_created(h, auth, cid, m)
        if h.voice_calls != nil && len(client_voice_metadata(metadata)) > 0 do voice_calls.call_count_message(&h.voice_calls.live.calls, auth.user_id, cid, time.now())
    }
    b := strings.builder_make(allocator=context.temp_allocator)
    write_message_json(&b, m, h.content)
    write_message_delivery_json(&b, delivery)
    return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req), 201 if created else 200)
}

// Splices the send's delivery result (D5) into the message object just
// written: {"delivery":{"state":"accepted|pending","reason":"..."}}.
write_message_delivery_json :: proc(b:^strings.Builder, d:content_service.Message_Delivery) {
	if strings.builder_len(b^)==0 do return
	resize(&b.buf, len(b.buf)-1)
	strings.write_string(b,",\"delivery\":{\"state\":\""); write_handler_json_string(b,content_service.message_delivery_state_wire(d.state))
	strings.write_string(b,"\",\"reason\":\""); write_handler_json_string(b,d.reason); strings.write_string(b,"\"}}")
}

// publish_user_message_created tells every socket of the owner (other tabs and
// devices included) about a user->agent message that send_message persisted.
// The conversation row is re-read so last_message_at/unread_count reflect the
// committed state; if that read fails the event still goes out with ids only.
publish_user_message_created :: proc(h:^Content_Handlers, auth:contracts.Auth_Context, cid:string, m:domain.Chat_Message){
	if h==nil || h.event_bus==nil do return
	c,got,_:=content_service.get_conversation(h.content,auth,cid)
	if !got { c=domain.Chat_Conversation{conversation_id=cid,owner_user_id=m.owner_user_id,agent_instance_id=m.sender_agent_instance_id} }
	publish_chat_message_created(h.event_bus,c,m)
}
pane_capture_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; if err:=conversation_control_allowed(h,auth,path_part(req.path,4),true); err.code!=.None do return respond_error(err,req.request_id); m,saved,err:=content_service.request_pane_capture(h.content,auth,path_part(req.path,4),pane_capture_input(req.body)); if !saved do return respond_error(err,req.request_id); publish_user_message_created(h,auth,path_part(req.path,4),m); b:=strings.builder_make(); strings.write_string(&b,"{\"message\":"); write_message_json(&b,m,h.content); strings.write_string(&b,",\"pane_capture_request_id\":\""); write_handler_json_string(&b,pane_capture_request_id_from_metadata(m.metadata_json)); strings.write_string(&b,"\"}"); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req),202) }
read_chat_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; c,marked_ids,saved,err:=content_service.mark_read_with_receipts(h.content,auth,path_part(req.path,4)); if !saved do return respond_error(err,req.request_id); publish_messages_read(h,string(c.owner_user_id),c,marked_ids,"user"); delete(marked_ids); b:=strings.builder_make(); write_chat_json(&b,c); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req)) }

// Publish a `messages_read` WS event to the conversation owner's live clients
// so senders can render read receipts without polling. `reader` is "user" or
// the agent instance id. No-op when the event bus is unavailable (test wiring).
publish_messages_read :: proc(h:^Content_Handlers, owner_user_id:string, c:domain.Chat_Conversation, message_ids:[]string, reader:string){
	if h==nil || h.event_bus==nil || owner_user_id=="" || len(message_ids)==0 do return
	events.publish_owned(h.event_bus, owner_user_id, messages_read_event_json(c, message_ids, reader))
}

// read_at is the timestamp the mark wrote; it defaults to the conversation's
// updated_at, which mark_read_with_receipts sets to that same instant.
messages_read_event_json :: proc(c:domain.Chat_Conversation, message_ids:[]string, reader:string, read_at:="")->string{
	b:=strings.builder_make()
	strings.write_string(&b,"{\"type\":\"chat_event\",\"event\":\"messages_read\",\"conversation_id\":\""); write_handler_json_string(&b,c.conversation_id)
	strings.write_string(&b,"\",\"agent_instance_id\":\""); write_handler_json_string(&b,c.agent_instance_id)
	strings.write_string(&b,"\",\"reader\":\""); write_handler_json_string(&b,reader)
	strings.write_string(&b,"\",\"read_at\":\""); write_handler_json_string(&b,read_at if read_at!="" else c.updated_at)
	fmt.sbprintf(&b,"\",\"unread_count\":%d",c.unread_count)
	strings.write_string(&b,",\"message_ids\":[")
	for id,i in message_ids { if i>0 do strings.write_byte(&b,','); strings.write_byte(&b,'"'); write_handler_json_string(&b,id); strings.write_byte(&b,'"') }
	strings.write_string(&b,"]}")
	return strings.to_string(b)
}

list_artifacts_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req)
	if !ok do return resp

	project_id := query_value(req.query, "project_id")
	agent_instance_id := query_value(req.query, "agent_instance_id")
	agent_id := query_value(req.query, "agent_id")
	chain_id := query_value(req.query, "chain_id")
	task_id := query_value(req.query, "task_id")
	kind := query_value(req.query, "kind")
	since := query_value(req.query, "since")
	until := query_value(req.query, "until")
	include_deleted := query_bool(req.query, "include_deleted", false)
	sort := query_value(req.query, "sort")
	if sort == "" do sort = query_value(req.query, "sort_field")
	order := query_value(req.query, "order")
	if order == "" do order = query_value(req.query, "sort_order")
	limit := query_int(req.query, "limit", 50)
	cursor := query_value(req.query, "cursor")

	filter := domain.Artifact_List_Filter{
		project_id        = domain.Project_ID(project_id),
		agent_instance_id = agent_instance_id,
		agent_id          = agent_id,
		chain_id          = chain_id,
		task_id           = task_id,
		kind              = kind,
		since             = since,
		until             = until,
		include_deleted   = include_deleted,
		sort_field        = sort,
		sort_order        = order,
		limit             = limit,
		cursor            = cursor,
	}

	rows, err := content_service.list_artifacts(h.content, auth, filter)
	if err.code != .None do return respond_error(err, req.request_id)
	defer domain.artifacts_destroy(rows)

	eff_limit := limit
	if eff_limit <= 0 do eff_limit = 50
	if eff_limit > 200 do eff_limit = 200

	has_more := len(rows) > eff_limit
	page_count := len(rows)
	if page_count > eff_limit do page_count = eff_limit

	b := strings.builder_make()
	strings.write_byte(&b, '[')
	for i in 0..<page_count {
		if i > 0 do strings.write_byte(&b, ',')
		write_artifact_json(&b, rows[i], false)
	}
	strings.write_byte(&b, ']')

	next_cursor := ""
	if has_more && page_count > 0 {
		next_cursor = artifact_page_cursor(rows[page_count - 1], filter.sort_field)
	}

	return respond_list(strings.to_string(b), contracts.API_Page{limit = eff_limit, next_cursor = next_cursor, has_more = has_more}, req.request_id, auth_ctx_server_time(req))
}
create_artifact_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; if size_err,too_large:=artifact_request_too_large(req); too_large do return respond_error(size_err,req.request_id); a,saved,err:=content_service.create_artifact(h.content,auth,artifact_input_from_request(req)); if !saved do return respond_error(err,req.request_id); b:=strings.builder_make(); write_artifact_json(&b,a,false); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req),201) }
artifact_detail_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; a,got,err:=content_service.get_artifact(h.content,auth,path_part(req.path,4)); if !got do return respond_error(err,req.request_id); b:=strings.builder_make(); write_artifact_json(&b,a,false); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req)) }
artifact_content_handler :: proc(ctx:rawptr, req:Request)->Response{
	return artifact_content_response(ctx, req, false)
}
artifact_download_handler :: proc(ctx:rawptr, req:Request)->Response{
	return artifact_content_response(ctx, req, true)
}
artifact_content_response :: proc(ctx:rawptr, req:Request, force_download:bool)->Response{
	h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp;
	id := path_part(req.path,4)
	// ?version=N serves version N's exact bytes (REQ-ART-V3); without it the
	// head (current_version) is served exactly as before.
	version, version_err := artifact_version_number(query_value(req.query,"version"))
	if version_err.code != .None do return respond_error(version_err,req.request_id)
	a: domain.Artifact
	cache := "private, max-age=60"
	if version > 0 {
		meta,_,found,meta_err := content_service.get_artifact_bounded(h.content,auth,id,0); if !found do return respond_error(meta_err,req.request_id)
		v,v_err := content_service.get_artifact_version(h.content,auth,id,version,true); if v_err.code != .None do return respond_error(v_err,req.request_id)
		a = meta
		a.mime, a.content_type, a.content, a.current_version = v.mime, v.content_type, v.content, v.version_no
		cache = "private, max-age=31536000, immutable" // a version never changes
	} else {
		got: bool; err: domain.Domain_Error
		a,got,err = content_service.get_artifact(h.content,auth,id); if !got do return respond_error(err,req.request_id)
	}
	ctype := artifact_response_content_type(a)
	disposition := "inline"
	if force_download || artifact_query_download(req.query) do disposition = "attachment"
	headers := make([dynamic]contracts.HTTP_Header, 0, 5)
	append(&headers, contracts.HTTP_Header{name = "Content-Disposition", value = artifact_content_disposition(disposition, a.name)})
	append(&headers, contracts.HTTP_Header{name = "Cache-Control", value = cache})
	append(&headers, contracts.HTTP_Header{name = "X-Content-Type-Options", value = "nosniff"})
	if a.current_version > 0 do append(&headers, contracts.HTTP_Header{name = "X-Artifact-Version", value = fmt.tprintf("%d", a.current_version)})
	return Response{
		status = 200,
		content_type = ctype,
		body = a.content,
		headers = headers[:],
	}
}
artifact_response_content_type :: proc(a:domain.Artifact)->string{
	ctype:=strings.trim_space(a.mime); if ctype=="" do ctype=strings.trim_space(a.content_type); if ctype=="" do ctype="application/octet-stream"; return ctype
}
artifact_query_download :: proc(query:string)->bool{
	v:=strings.to_lower(query_value(query,"download")); if v=="" do v=strings.to_lower(query_value(query,"dl"))
	disposition:=strings.to_lower(query_value(query,"disposition"))
	return v=="1" || v=="true" || v=="yes" || disposition=="attachment" || disposition=="download"
}
artifact_content_disposition :: proc(disposition,name:string)->string{
	safe:=artifact_header_filename(name); if safe=="" do safe="artifact"
	return fmt.tprintf("%s; filename=\"%s\"; filename*=UTF-8''%s", disposition, safe, artifact_filename_star(name))
}
artifact_header_filename :: proc(name:string)->string{
	trimmed:=strings.trim_space(name); if trimmed=="" do return "artifact"
	b:=strings.builder_make()
	for i:=0; i<len(trimmed); i+=1{
		ch:=trimmed[i]
		if ch<32 || ch==127 || ch=='"' || ch=='\\' || ch=='/' || ch=='\r' || ch=='\n' {
			strings.write_byte(&b,'_')
		} else {
			strings.write_byte(&b,ch)
		}
	}
	return strings.to_string(b)
}
artifact_filename_star :: proc(name:string)->string{
	trimmed:=strings.trim_space(name); if trimmed=="" do trimmed="artifact"
	b:=strings.builder_make()
	for i:=0; i<len(trimmed); i+=1{
		ch:=trimmed[i]
		unreserved := (ch>='a' && ch<='z') || (ch>='A' && ch<='Z') || (ch>='0' && ch<='9') || ch=='-' || ch=='.' || ch=='_' || ch=='~'
		if unreserved { strings.write_byte(&b,ch) } else { strings.write_string(&b,fmt.tprintf("%%%02X",int(ch))) }
	}
	return strings.to_string(b)
}

patch_artifact_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; a,saved,err:=content_service.update_artifact(h.content,auth,path_part(req.path,4),json_string(req.body,"name"),json_string(req.body,"description")); if !saved do return respond_error(err,req.request_id); b:=strings.builder_make(); write_artifact_json(&b,a,false); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req)) }
delete_artifact_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; deleted,err:=content_service.delete_artifact(h.content,auth,path_part(req.path,4)); if !deleted do return respond_error(err,req.request_id); return Response{status=204,content_type="application/json",body=""} }

// ---- Artifact versions (REQ-ART-V1..V4) -------------------------------------
//
//   GET  /api/v1/artifacts/:id/versions?before=N&limit=M  version metadata, newest first
//   POST /api/v1/artifacts/:id/versions                    new version (JSON or multipart)
//   POST /api/v1/artifacts/:id/rollback                    {target_version, base_version?}
//   GET  /api/v1/artifacts/:id/content?version=N           (and /download) exact bytes of N
//
// Payloads and change_summary are vault-sealed by the client; the Hub stores
// them opaquely. Writes answer {"artifact":{...},"version":{...}} and publish
// resource_changed("artifact") after the commit.

ARTIFACT_RESOURCE :: "artifact"
ARTIFACT_CHANGE_VERSION_CREATED :: "version_created"
ARTIFACT_CHANGE_ROLLED_BACK :: "rolled_back"

// publish_artifact_version_event tells the owner's open viewers (WS
// resource_changed) that an artifact has a new head version. IDs and numbers
// only: never content or the sealed change summary.
publish_artifact_version_event :: proc(bus: ^events.User_Event_Bus, owner: string, a: domain.Artifact, v: domain.Artifact_Version, change: string) {
	if bus == nil || owner == "" || a.artifact_id == "" do return
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{\"artifact_id\":\""); write_handler_json_string(&b, a.artifact_id)
	strings.write_string(&b, "\",\"current_version\":"); strings.write_int(&b, a.current_version)
	strings.write_string(&b, ",\"version_no\":"); strings.write_int(&b, v.version_no)
	strings.write_string(&b, ",\"rollback_of\":"); strings.write_int(&b, v.rollback_of)
	strings.write_byte(&b, '}')
	events.publish_resource_changed(bus, owner, ARTIFACT_RESOURCE, a.artifact_id, change, strings.to_string(b))
}

// write_artifact_version_json writes one version's metadata (and its payload
// when with_content). link pins the version: artifact://<id>@v<N> (REQ-ART-V5).
write_artifact_version_json :: proc(b: ^strings.Builder, v: domain.Artifact_Version, with_content: bool) {
	strings.write_string(b, "{\"artifact_id\":\""); write_handler_json_string(b, v.artifact_id)
	strings.write_string(b, "\",\"version_no\":"); strings.write_int(b, v.version_no)
	strings.write_string(b, ",\"link\":\"artifact://"); write_handler_json_string(b, v.artifact_id); strings.write_string(b, "@v"); strings.write_int(b, v.version_no)
	strings.write_string(b, "\",\"size_bytes\":"); strings.write_int(b, v.size_bytes)
	for f in ([?][2]string{{"sha256", v.sha256}, {"mime", v.mime}, {"content_type", v.content_type}, {"ext", v.ext}, {"change_summary", v.change_summary}, {"author_kind", v.author_kind}, {"author_id", v.author_id}, {"author_instance_id", v.author_instance_id}, {"created_at", v.created_at}}) {
		strings.write_string(b, ",\""); strings.write_string(b, f[0]); strings.write_string(b, "\":\""); write_handler_json_string(b, f[1]); strings.write_byte(b, '"')
	}
	strings.write_string(b, ",\"rollback_of\":"); strings.write_int(b, v.rollback_of)
	if with_content { strings.write_string(b, ",\"content\":\""); write_handler_json_string(b, v.content); strings.write_byte(b, '"') }
	strings.write_byte(b, '}')
}

write_artifact_version_result_json :: proc(b: ^strings.Builder, a: domain.Artifact, v: domain.Artifact_Version) {
	strings.write_string(b, "{\"artifact\":"); write_artifact_json(b, a, false)
	strings.write_string(b, ",\"version\":"); write_artifact_version_json(b, v, false)
	strings.write_byte(b, '}')
}

// artifact_version_number parses a version query/body value: "" -> 0 (the
// current version), otherwise a positive integer; "v3" is accepted too.
artifact_version_number :: proc(raw: string) -> (int, domain.Domain_Error) {
	s := strings.trim_space(raw)
	if s == "" || s == "latest" || s == "current" do return 0, {}
	if len(s) > 1 && (s[0] == 'v' || s[0] == 'V') do s = s[1:]
	n, ok := strconv.parse_int(s, 10)
	if !ok || n < 1 do return 0, domain.domain_error(.Validation_Failed, "version must be a positive version number")
	return n, {}
}

// json_object_int reads an integer field (a JSON integer or a numeric string);
// missing -> 0, present but invalid -> error.
@(private = "file")
json_object_int :: proc(obj: json.Object, key: string) -> (int, domain.Domain_Error) {
	value, present := obj[key]
	if !present do return 0, {}
	#partial switch v in value {
	case json.Integer: return int(v), {}
	case json.Null: return 0, {}
	case json.String: return artifact_version_number(string(v))
	}
	return 0, domain.domain_error(.Validation_Failed, fmt.tprintf("%s must be an integer", key))
}

@(private = "file")
json_object_text :: proc(obj: json.Object, key: string) -> string {
	if v, ok := obj[key].(json.String); ok do return string(v)
	return ""
}

// artifact_version_input_json parses a version upload object once (bodies run
// to ~20 MiB, so fields are not re-parsed per key). content_base64 (or the
// agent-action alias inline_bytes) wins over content and must be valid base64.
artifact_version_input_json :: proc(raw: string) -> (content_service.Artifact_Version_Input, domain.Domain_Error) {
	parsed, perr := json.parse(raw, allocator = context.temp_allocator, parse_integers = true)
	if perr != nil do return {}, domain.domain_error(.Validation_Failed, "request body must be a JSON object")
	obj, is_object := parsed.(json.Object)
	if !is_object do return {}, domain.domain_error(.Validation_Failed, "request body must be a JSON object")
	input: content_service.Artifact_Version_Input
	base, base_err := json_object_int(obj, "base_version")
	if base_err.code != .None do return {}, base_err
	input.base_version = base
	input.content = json_object_text(obj, "content")
	b64 := json_object_text(obj, "content_base64")
	if b64 == "" do b64 = json_object_text(obj, "inline_bytes")
	if b64 != "" {
		dec, derr := internal_b64.decode(b64, allocator = context.temp_allocator)
		if derr != nil do return {}, domain.domain_error(.Validation_Failed, "content_base64 is not valid base64")
		input.content = string(dec)
	}
	input.mime = json_object_text(obj, "mime")
	input.content_type = json_object_text(obj, "content_type")
	input.ext = json_object_text(obj, "ext")
	input.sha256 = json_object_text(obj, "sha256")
	input.change_summary = json_object_text(obj, "change_summary")
	return input, {}
}

// artifact_version_input_multipart reads a multipart upload: the file part is
// the content (its Content-Type the mime), other parts are fields.
artifact_version_input_multipart :: proc(body, ctype: string) -> (content_service.Artifact_Version_Input, domain.Domain_Error) {
	parts, ok := multipart_parts(body, ctype)
	if !ok do return {}, domain.domain_error(.Validation_Failed, "multipart body has no parts")
	input: content_service.Artifact_Version_Input
	has_file := false
	for p in parts {
		if p.filename != "" && (p.name == "file" || !has_file) {
			input.content = p.body
			has_file = true
			if p.content_type != "" { input.content_type = p.content_type; input.mime = p.content_type }
			continue
		}
		switch p.name {
		case "base_version":
			n, err := artifact_version_number(p.body)
			if err.code != .None do return {}, err
			input.base_version = n
		case "change_summary": input.change_summary = p.body
		case "mime": input.mime = p.body
		case "content_type": input.content_type = p.body
		case "ext": input.ext = p.body
		case "sha256": input.sha256 = p.body
		case "content": if !has_file do input.content = p.body
		}
	}
	return input, {}
}

artifact_version_input_from_request :: proc(req: Request) -> (content_service.Artifact_Version_Input, domain.Domain_Error) {
	ctype := header_value(req.headers, "Content-Type")
	if strings.contains(ctype, "multipart/form-data") do return artifact_version_input_multipart(req.body, ctype)
	return artifact_version_input_json(req.body)
}

list_artifact_versions_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req); if !ok do return resp
	before, before_err := artifact_version_number(query_value(req.query, "before"))
	if before_err.code != .None do return respond_error(before_err, req.request_id)
	limit := 50
	if raw := query_value(req.query, "limit"); raw != "" {
		n, parsed := strconv.parse_int(raw, 10)
		if !parsed || n < 1 do return respond_error(domain.domain_error(.Validation_Failed, "limit must be a positive integer"), req.request_id)
		limit = n
	}
	rows, err := content_service.list_artifact_versions(h.content, auth, path_part(req.path, 4), before, limit)
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_artifact_versions_page(rows, limit, req)
}

// respond_artifact_versions_page writes a page of up to limit rows (the
// repository returns limit+1 to signal has_more); next_cursor is the last
// version_no, passed back as before=.
respond_artifact_versions_page :: proc(rows: []domain.Artifact_Version, limit: int, req: Request) -> Response {
	eff := clamp(limit, 1, 200)
	page := min(len(rows), eff)
	b := strings.builder_make()
	strings.write_byte(&b, '[')
	for i in 0 ..< page {
		if i > 0 do strings.write_byte(&b, ',')
		write_artifact_version_json(&b, rows[i], false)
	}
	strings.write_byte(&b, ']')
	has_more := len(rows) > eff
	next := ""
	if has_more && page > 0 do next = fmt.tprintf("%d", rows[page - 1].version_no)
	return respond_list(strings.to_string(b), contracts.API_Page{limit = eff, next_cursor = next, has_more = has_more}, req.request_id, auth_ctx_server_time(req))
}

create_artifact_version_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req); if !ok do return resp
	if size_err, too_large := artifact_request_too_large(req); too_large do return respond_error(size_err, req.request_id)
	input, input_err := artifact_version_input_from_request(req)
	if input_err.code != .None do return respond_error(input_err, req.request_id)
	a, v, err := content_service.create_artifact_version(h.content, auth, path_part(req.path, 4), input, content_service.artifact_author_user(auth))
	if err.code != .None do return respond_error(err, req.request_id)
	publish_artifact_version_event(h.event_bus, string(a.owner_user_id), a, v, ARTIFACT_CHANGE_VERSION_CREATED)
	b := strings.builder_make()
	write_artifact_version_result_json(&b, a, v)
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req), 201)
}

// Artifact_Rollback_Body is {target_version (alias version), base_version?,
// change_summary?}.
Artifact_Rollback_Body :: struct { target_version, base_version: int, change_summary: string }

artifact_rollback_body :: proc(raw: string) -> (Artifact_Rollback_Body, domain.Domain_Error) {
	parsed, perr := json.parse(raw, allocator = context.temp_allocator, parse_integers = true)
	if perr != nil do return {}, domain.domain_error(.Validation_Failed, "request body must be a JSON object")
	obj, is_object := parsed.(json.Object)
	if !is_object do return {}, domain.domain_error(.Validation_Failed, "request body must be a JSON object")
	out: Artifact_Rollback_Body
	err: domain.Domain_Error
	if out.target_version, err = json_object_int(obj, "target_version"); err.code != .None do return {}, err
	if out.target_version == 0 {
		if out.target_version, err = json_object_int(obj, "version"); err.code != .None do return {}, err
	}
	if out.base_version, err = json_object_int(obj, "base_version"); err.code != .None do return {}, err
	out.change_summary = json_object_text(obj, "change_summary")
	return out, {}
}

rollback_artifact_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req); if !ok do return resp
	body, body_err := artifact_rollback_body(req.body)
	if body_err.code != .None do return respond_error(body_err, req.request_id)
	a, v, err := content_service.rollback_artifact(h.content, auth, path_part(req.path, 4), body.target_version, body.base_version, body.change_summary, content_service.artifact_author_user(auth))
	if err.code != .None do return respond_error(err, req.request_id)
	publish_artifact_version_event(h.event_bus, string(a.owner_user_id), a, v, ARTIFACT_CHANGE_ROLLED_BACK)
	b := strings.builder_make()
	write_artifact_version_result_json(&b, a, v)
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req), 201)
}

list_templates_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth_any(h.auth,req); if !ok do return resp; rows,err:=content_service.list_templates(h.content,auth); if err.code!=.None do return respond_error(err,req.request_id); b:=strings.builder_make(); strings.write_byte(&b,'['); for r,i in rows{ if i>0 do strings.write_byte(&b,','); write_template_json(&b,r)}; strings.write_byte(&b,']'); return respond_list(strings.to_string(b),contracts.API_Page{limit=contracts.API_DEFAULT_PAGE_LIMIT,has_more=false},req.request_id,auth_ctx_server_time(req)) }
create_template_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth_any(h.auth,req); if !ok do return resp; t,saved,err:=content_service.create_template(h.content,auth,template_input(req.body)); if !saved do return respond_error(err,req.request_id); b:=strings.builder_make(); write_template_json(&b,t); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req),201) }
update_template_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; t,saved,err:=content_service.update_template(h.content,auth,path_part(req.path,4),template_input(req.body)); if !saved do return respond_error(err,req.request_id); b:=strings.builder_make(); write_template_json(&b,t); return respond_success(strings.to_string(b),req.request_id,auth_ctx_server_time(req)) }
delete_template_handler :: proc(ctx:rawptr, req:Request)->Response{ h:=(^Content_Handlers)(ctx); auth,ok,resp:=require_auth(h.auth,req); if !ok do return resp; deleted,err:=content_service.delete_template(h.content,auth,path_part(req.path,4)); if !deleted do return respond_error(err,req.request_id); return Response{status=204,content_type="application/json",body=""} }

MESSAGE_BRIDGE_REMOVED_DETAILS :: `{"code":"bridge_removed"}`

// A send stores its message when the agent cannot start only because its
// bridge is offline or removed; any other start failure still refuses it.
message_start_blocked_by_bridge :: proc(err: domain.Domain_Error) -> bool {
 return err.code == .Bridge_Offline || (err.code == .Not_Found && err.details_json == MESSAGE_BRIDGE_REMOVED_DETAILS)
}

// Ensures the conversation's agent runs before a message is delivered (the
// one lifecycle path, agent_service.ensure_running).
restart_stopped_conversation_instance :: proc(h:^Content_Handlers, auth:contracts.Auth_Context, cid:string, reason:agent_service.Start_Reason, guard_ctx:rawptr=nil, guard:proc(ctx:rawptr)->domain.Domain_Error=nil)->(bool,domain.Domain_Error) {
 c, got, err := content_service.get_conversation(h.content, auth, cid)
 if !got do return false, err
 if c.agent_instance_id == "" || h.agents == nil do return true, {}
 // An external agent is never started here; the message waits for its pull.
 if agent_service.instance_is_external(h.agents, c.agent_instance_id) do return true, {}
 if h.content.agent_configuration_service != nil {
  if valid, validity_err := agent_service.validate_instance_message_configuration(h.agents,c.owner_user_id,c.agent_instance_id); !valid do return false,validity_err
  // With its bridge offline (or revoked) or deleted the agent cannot
  // start now. Wakes retry an offline bridge and give up on a deleted one; a
  // chat send stores the message either way (send_chat_message).
  // C9 9.4: a sleeping (or starting, draining) cloud bridge is not connected
  // but a message wakes it: ensure_running records the pending start.
  if connected, exists := agent_service.instance_bridge_connected(h.agents, c.agent_instance_id); !connected && !agent_service.instance_message_wakes_cloud_bridge(h.agents, c.agent_instance_id) {
   if !exists do return false, domain.domain_error(.Not_Found, "the agent's bridge was removed", MESSAGE_BRIDGE_REMOVED_DETAILS)
   return false, domain.domain_error(.Bridge_Offline, "the agent's bridge is offline")
  }
 }
 inst, kept, started, start_err := agent_service.ensure_running(h.agents, auth, c.agent_instance_id, reason, guard_ctx, guard)
 if !started do return false, start_err
 defer domain.agent_instance_destroy(&inst)
 if !kept do publish_instance_changed(h.event_bus, inst, "status_changed")
 return true, {}
}

memory_input :: proc(body: string) -> content_service.Memory_Input {
	return {type=domain.memory_type_from_string(json_string(body,"type")),title=json_string(body,"title"),description=json_string(body,"description"),body=json_string(body,"body"),evidence=json_string(body,"evidence"),status=json_string(body,"status"),expires_at=json_string(body,"expires_at")}
}

// agent_id is part of the simplified scope; the plural lists and any bridge
// targeting remain legacy and cannot be written.
memory_legacy_scope_present :: proc(body: string) -> bool {
	for key in ([]string{"bridge_id", "agent_ids", "bridge_ids", "project_ids", "template_ids"}) {
		if jsonx.has_key(body, key, top_level_only = true) do return true
	}
	return false
}

MEMORY_SCOPE_KEYS :: []string{"scope", "project_id", "template_id", "agent_id"}

memory_request_scope :: proc(body: string, current_project: domain.Project_ID = "") -> (projects: []domain.Project_ID, templates: []string, agents: []string, err: domain.Domain_Error) {
	if memory_legacy_scope_present(body) do return nil, nil, nil, domain.domain_error(.Validation_Failed, "Use scope, project_id, template_id and agent_id; legacy targeting cannot be written")
	parsed, parse_err := json.parse_string(body, allocator = context.temp_allocator)
	obj, is_object := parsed.(json.Object)
	if parse_err != nil || !is_object do return nil, nil, nil, domain.domain_error(.Validation_Failed, "memory input must be a JSON object")
	for key in MEMORY_SCOPE_KEYS {
		if value, present := obj[key]; present {
			t, is_text := value.(json.String)
			if !is_text || (key == "scope" && t == "") || (key == "project_id" && t == "") {
				return nil, nil, nil, domain.domain_error(.Validation_Failed, strings.concatenate({"invalid memory ", key}, context.temp_allocator))
			}
		}
	}
	scope, _ := obj["scope"].(json.String)
	project_id, _ := obj["project_id"].(json.String)
	template_id, _ := obj["template_id"].(json.String)
	agent_id, _ := obj["agent_id"].(json.String)
	return content_service.memory_scope_targets({scope=string(scope), project_id=string(project_id), template_id=string(template_id), agent_id=string(agent_id)}, current_project)
}

memory_request_update :: proc(body: string) -> (input: content_service.Memory_Update_Input, has_edits: bool, err: domain.Domain_Error) {
	input, has_edits = memory_update_input(body)
	if memory_legacy_scope_present(body) do return {}, false, domain.domain_error(.Validation_Failed, "Use scope, project_id, template_id and agent_id; legacy targeting cannot be written")
	// Any scope key replaces the whole simplified scope: project or global,
	// role and agent. An omitted template_id or agent_id clears that narrowing.
	for key in MEMORY_SCOPE_KEYS {
		if jsonx.has_key(body, key, top_level_only = true) {
			input.project_ids, input.template_ids, input.agent_ids, err = memory_request_scope(body)
			input.has_project_ids = true
			input.has_template_ids = true
			input.has_agent_ids = true
			input.simplified_scope = true
			return input, true, err
		}
	}
	return
}

// json_property reports whether `key` is present in `body` and returns its value DECODED.
json_property :: proc(body, key: string, allocator := context.allocator) -> (value: string, present: bool) {
	if !jsonx.has_key(body, key, top_level_only = true) do return "", false
	return jsonx.extract_string(body, key, top_level_only = true, allocator = allocator), true
}

memory_update_input :: proc(body: string) -> (content_service.Memory_Update_Input, bool) {
	trimmed := strings.trim_space(body)
	if trimmed == "" || trimmed == "{}" do return {}, false
	input: content_service.Memory_Update_Input
	has_any := false

	if val, ok := json_property(body, "title"); ok { input.title = val; input.has_title = true; has_any = true }
	if val, ok := json_property(body, "description"); ok { input.description = val; input.has_description = true; has_any = true }
	if val, ok := json_property(body, "body"); ok { input.body = val; input.has_body = true; has_any = true }
	if val, ok := json_property(body, "evidence"); ok { input.evidence = val; input.has_evidence = true; has_any = true }
	if val, ok := json_property(body, "type"); ok { input.type = domain.memory_type_from_string(val); input.has_type = true; has_any = true }
	if val, ok := json_property(body, "expires_at"); ok { input.expires_at = val; input.has_expires_at = true; has_any = true }

	return input, has_any
}
chat_input :: proc(body:string)->content_service.Chat_Input{ return content_service.Chat_Input{agent_id=json_string(body,"agent_id"),agent_instance_id=json_string(body,"agent_instance_id"),chain_id=json_string(body,"chain_id"),project_id=domain.Project_ID(json_string(body,"project_id")),title=json_string(body,"title"),initial_body=json_object_string(body,"initial_message","body"),artifact_ids_json=json_array_raw(body,"artifact_ids"),bridge_id=json_string(body,"bridge_id"),provider=json_string(body,"provider"),provider_profile=json_string(body,"provider_profile"),model=json_string(body,"model"),provider_group_id=json_string(body,"provider_group_id"),provider_group_strategy=json_string(body,"provider_group_strategy")} }
message_input :: proc(body:string)->content_service.Message_Input{ return content_service.Message_Input{body=json_string(body,"body"),artifact_ids_json=json_array_raw(body,"artifact_ids"),action_card_id=jsonx.extract_string(body,"action_card_id",top_level_only=true,allocator=context.temp_allocator)} }

// Keep server-authored markers (e.g. action_card_outcome and reply_origin)
// out of browser writes. Voice routing fields are structural, like artifact
// IDs. Playback text is supplied already vaulted, just like the body.
// chain_ids names the chains the message is about (a project chat filtered to
// one chain); the ids are only labels, so their form is all that is checked.
user_message_metadata :: proc(body: string) -> (string, bool) {
    parsed, err := json.parse_string(body, parse_integers = true, allocator = context.temp_allocator)
    obj, ok := parsed.(json.Object)
    if err != nil || !ok do return "", false
    raw, present := obj["metadata"]
    if !present do return "", true
    metadata, object := raw.(json.Object)
    if !object do return "", true // legacy clients' non-voice fields are ignored
    chain_ids, chains_ok := message_chain_ids(metadata["chain_ids"])
    if !chains_ok do return "", false
    voice_value, has_voice := metadata["voice"]
    if !has_voice do return message_metadata_with_chains("", chain_ids), true
    voice, voice_object := voice_value.(json.Object)
    if !voice_object do return "", false
    source, _ := voice["source"].(json.String)
    if !contracts.chat_voice_input_source(string(source)) do return "", false
    for name, value in voice {
        switch name {
        case "source":
        case "utterance_id", "interrupted_reply_id", "channel", "language":
            str, is_str := value.(json.String)
            if !is_str || len(str) > 128 do return "", false
        case "duration_s":
            if _, integer := value.(json.Integer); !integer {
                if _, number := value.(json.Float); !number do return "", false
            }
        case "heard_until":
            #partial switch v in value {
            case json.String:
                if len(v) > domain.vault_armored_max_bytes(contracts.VOICE_HEARD_TEXT_MAX_BYTES) do return "", false
                _, _, sealed, seal_result := vault.envelope_parse(string(v), context.temp_allocator)
                defer delete(sealed, context.temp_allocator)
                if seal_result != .Ok || len(sealed) - vault.HEADER_BYTES > contracts.VOICE_HEARD_TEXT_MAX_BYTES do return "", false
            case json.Integer:
                if v < 0 || v > contracts.ACP_ASSISTANT_MAX_BYTES do return "", false
            case: return "", false
            }
        case: return "", false
        }
    }
    encoded, merr := json.marshal(struct{voice:json.Object}{voice}, allocator = context.temp_allocator)
    return message_metadata_with_chains(string(encoded), chain_ids), merr == nil
}

MESSAGE_CHAIN_IDS_MAX :: 20

// message_chain_ids reads a chain_ids list: unique, well-formed ids in the
// given order. Absent is an empty list; any other shape is refused.
message_chain_ids :: proc(value: json.Value) -> ([]string, bool) {
	if value == nil do return nil, true
	list, is_list := value.(json.Array)
	if !is_list || len(list) > MESSAGE_CHAIN_IDS_MAX do return nil, false
	out := make([dynamic]string, 0, len(list), context.temp_allocator)
	for entry in list {
		id, is_text := entry.(json.String)
		if !is_text || !strings.has_prefix(string(id), "chain_") || len(id) > 128 do return nil, false
		for c in transmute([]byte)string(id) do if !(c == '_' || c == '-' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) do return nil, false
		if !slice.contains(out[:], string(id)) do append(&out, string(id))
	}
	return out[:], true
}

// message_metadata_with_chains adds chain_ids to a metadata object text ("" is
// an empty object). The ids are checked by message_chain_ids, so none needs
// escaping. Any earlier chain_ids in the text is the caller's to avoid.
message_metadata_with_chains :: proc(metadata: string, chain_ids: []string) -> string {
	if len(chain_ids) == 0 do return metadata
	field := strings.concatenate({`"chain_ids":["`, strings.join(chain_ids, `","`, context.temp_allocator), `"]`}, context.temp_allocator)
	trimmed := strings.trim_space(metadata)
	if len(trimmed) < 2 || trimmed[len(trimmed)-1] != '}' || strings.trim_space(trimmed[1:len(trimmed)-1]) == "" do return strings.concatenate({"{", field, "}"}, context.temp_allocator)
	return strings.concatenate({trimmed[:len(trimmed)-1], ",", field, "}"}, context.temp_allocator)
}
pane_capture_input :: proc(body:string)->content_service.Pane_Capture_Input{ return content_service.Pane_Capture_Input{width=json_body_int(body,"width",80),settle_ms=json_body_int(body,"settle_ms",3000),line_limit=json_body_int(body,"line_limit",120)} }
artifact_input :: proc(body:string)->content_service.Artifact_Input{
	content := json_string(body,"content")
	b64 := json_string(body,"content_base64")
	if b64 != "" {
		dec, _ := internal_b64.decode(b64, allocator = context.temp_allocator)
		if len(dec) > 0 {
			content = string(dec)
		}
	}
	return content_service.Artifact_Input{kind=json_string(body,"kind"),name=json_string(body,"name"),description=json_string(body,"description"),content_type=json_string(body,"content_type"),content=content,filename=json_string(body,"filename"),agent_id=json_string(body,"agent_id"),agent_instance_id=json_string(body,"agent_instance_id"),chain_id=json_string(body,"chain_id"),task_id=json_string(body,"task_id"),project_id=domain.Project_ID(json_string(body,"project_id")),mime=json_string(body,"mime"),ext=json_string(body,"ext"),sha256=json_string(body,"sha256"),origin_kind=json_string(body,"origin_kind"),origin_ref=json_string(body,"origin_ref")}
}
artifact_input_from_request :: proc(req:Request)->content_service.Artifact_Input{
	ctype := header_value(req.headers,"Content-Type")
	if strings.contains(ctype,"multipart/form-data") {
		if input, ok := multipart_artifact_input(req.body,ctype); ok do return input
	}
	return artifact_input(req.body)
}
multipart_artifact_input :: proc(body,ctype:string)->(content_service.Artifact_Input,bool){
	parts, ok := multipart_parts(body, ctype)
	if !ok do return {}, false
	input: content_service.Artifact_Input
	for p in parts {
		if p.filename != "" && (p.name == "file" || input.content == "") {
			input.content = p.body
			input.filename = p.filename
			if input.name == "" do input.name = p.filename
			if p.content_type != "" { input.content_type = p.content_type; input.mime = p.content_type }
		} else if p.name != "" {
			multipart_set_artifact_field(&input, p.name, p.body)
		}
	}
	return input, true
}

// Multipart_Part is one form-data part; body, name and filename slice the
// request body (no copy).
Multipart_Part :: struct { name, filename, content_type, body: string }

// multipart_parts splits a multipart/form-data body into its named parts, in
// order; ok is false when the boundary is missing or no part has a name.
multipart_parts :: proc(body,ctype:string)->(parts: []Multipart_Part, ok: bool){
	boundary := multipart_boundary(ctype)
	if boundary == "" do return nil,false
	marker := strings.concatenate({"--",boundary}, context.temp_allocator)
	marker_crlf := strings.concatenate({"\r\n",marker}, context.temp_allocator)
	marker_lf := strings.concatenate({"\n",marker}, context.temp_allocator)
	out := make([dynamic]Multipart_Part, context.temp_allocator)
	pos := 0
	seen := false
	for {
		rel := strings.index(body[pos:],marker)
		if rel < 0 do break
		start := pos + rel + len(marker)
		if start + 2 <= len(body) && body[start:start+2] == "--" do break
		if start + 2 <= len(body) && body[start:start+2] == "\r\n" { start += 2 } else if start < len(body) && body[start] == '\n' { start += 1 }
		head_rel := strings.index(body[start:],"\r\n\r\n")
		sep_len := 4
		if head_rel < 0 { head_rel = strings.index(body[start:],"\n\n"); sep_len = 2 }
		if head_rel < 0 do break
		head := body[start:start+head_rel]
		content_start := start + head_rel + sep_len
		next_rel := strings.index(body[content_start:],marker_crlf)
		if next_rel < 0 do next_rel = strings.index(body[content_start:],marker_lf)
		if next_rel < 0 do break
		content_end := content_start + next_rel
		part_body := body[content_start:content_end]
		part_name := multipart_disposition_param(head,"name")
		filename := multipart_disposition_param(head,"filename")
		if filename != "" || part_name != "" {
			append(&out, Multipart_Part{name = part_name, filename = filename, content_type = multipart_header_value(head,"Content-Type"), body = part_body})
			seen = true
		}
		pos = content_end
	}
	return out[:],seen
}
multipart_boundary :: proc(ctype:string)->string{
	idx := strings.index(ctype,"boundary=")
	if idx < 0 do return ""
	value := strings.trim_space(ctype[idx+len("boundary="):])
	if semi := strings.index_byte(value,';'); semi >= 0 do value = strings.trim_space(value[:semi])
	if len(value) >= 2 && value[0] == '"' {
		if end := strings.index_byte(value[1:],'"'); end >= 0 do return value[1:1+end]
	}
	return value
}
multipart_header_value :: proc(headers,key:string)->string{
	text := headers
	for line in strings.split_lines_iterator(&text) {
		colon := strings.index_byte(line,':')
		if colon <= 0 do continue
		if ascii_equal_fold(strings.trim_space(line[:colon]),key) do return strings.trim_space(line[colon+1:])
	}
	return ""
}
multipart_disposition_param :: proc(headers,param:string)->string{
	disp := multipart_header_value(headers,"Content-Disposition")
	needle := strings.concatenate({param,"="}); defer delete(needle)
	idx := strings.index(disp,needle)
	if idx < 0 do return ""
	value := strings.trim_space(disp[idx+len(needle):])
	if len(value) >= 1 && value[0] == '"' {
		if end := strings.index_byte(value[1:],'"'); end >= 0 do return value[1:1+end]
	}
	if semi := strings.index_byte(value,';'); semi >= 0 do return strings.trim_space(value[:semi])
	return strings.trim_space(value)
}
multipart_set_artifact_field :: proc(input:^content_service.Artifact_Input,name,value:string){
	switch name {
	case "name": input.name = value
	case "kind": input.kind = value
	case "description": input.description = value
	case "content_type": input.content_type = value
	case "mime": input.mime = value
	case "ext": input.ext = value
	case "sha256": input.sha256 = value
	case "origin_kind": input.origin_kind = value
	case "origin_ref": input.origin_ref = value
	case "filename": input.filename = value
	case "agent_id": input.agent_id = value
	case "agent_instance_id": input.agent_instance_id = value
	case "chain_id": input.chain_id = value
	case "task_id": input.task_id = value
	case "project_id": input.project_id = domain.Project_ID(value)
	}
}
// template_input parses a template create/update body. It uses json_property (not
// json_string) so the service can tell an ABSENT field from one explicitly set to
// empty — a PATCH that omits a field must leave it alone rather than blank it
// (REQ-CLI-8). Same parser the memory PATCH already uses.
template_input :: proc(body:string)->content_service.Template_Input{
	budget, has_budget := memory_budget_from_body(body)
	input := content_service.Template_Input{memory_budget_bytes=budget, has_memory_budget_bytes=has_budget}
	if val, ok := json_property(body,"name"); ok { input.name=val; input.has_name=true }
	if val, ok := json_property(body,"description"); ok { input.description=val; input.has_description=true }
	if val, ok := json_property(body,"persona"); ok { input.persona=val; input.has_persona=true }
	if val, ok := json_property(body,"instructions"); ok { input.instructions=val; input.has_instructions=true }
	return input
}

// write_memory_json emits a memory as JSON. Targeting is exposed as string
// arrays agent_ids/project_ids/template_ids/bridge_ids (empty array = applies to
// all). The legacy scalar agent_id/... and target_* keys are intentionally gone.
write_memory_json :: proc(b:^strings.Builder,m:domain.Memory,preview:bool){ typ:=domain.memory_type_string(m.type); strings.write_string(b,"{\"memory_id\":\""); write_handler_json_string(b,m.memory_id); strings.write_string(b,"\",\"agent_ids\":"); write_memory_id_array(b,m.agent_ids); strings.write_string(b,",\"project_ids\":"); write_memory_project_array(b,m.project_ids); strings.write_string(b,",\"template_ids\":"); write_memory_id_array(b,m.template_ids); strings.write_string(b,",\"bridge_ids\":"); write_memory_id_array(b,m.bridge_ids); strings.write_string(b,",\"type\":\""); write_handler_json_string(b,typ); strings.write_string(b,"\",\"status\":\""); write_handler_json_string(b,m.status); strings.write_string(b,"\",\"title\":\""); write_handler_json_string(b,m.title); strings.write_string(b,"\",\"description\":\""); write_handler_json_string(b,m.description); if preview { strings.write_string(b,"\",\"body_preview\":\""); write_handler_json_string(b,m.body); strings.write_string(b,"\",\"evidence\":\""); write_handler_json_string(b,m.evidence) } else { strings.write_string(b,"\",\"body\":\""); write_handler_json_string(b,m.body); strings.write_string(b,"\",\"evidence\":\""); write_handler_json_string(b,m.evidence) }; strings.write_string(b,"\",\"expires_at\":\""); write_handler_json_string(b,m.expires_at); strings.write_string(b,"\",\"updated_at\":\""); write_handler_json_string(b,m.updated_at); strings.write_byte(b,'"')
	strings.write_string(b, `,"owner_user_id":"`); write_handler_json_string(b,string(m.owner_user_id))
	strings.write_string(b, `","supersedes":"`); write_handler_json_string(b,m.supersedes)
	strings.write_string(b, `","superseded_by":"`); write_handler_json_string(b,m.superseded_by)
	strings.write_string(b, `","created_at":"`); write_handler_json_string(b,m.created_at)
	strings.write_string(b, `","last_used_at":"`); write_handler_json_string(b,m.last_used_at)
	fmt.sbprintf(b, `","delivered":%d,"retrieved":%d,"cited":%d}`, m.delivered, m.retrieved, m.cited)
}
write_memory_id_array :: proc(b:^strings.Builder, values:[]string){ strings.write_byte(b,'['); for v,i in values { if i>0 do strings.write_byte(b,','); strings.write_byte(b,'"'); write_handler_json_string(b,v); strings.write_byte(b,'"') }; strings.write_byte(b,']') }
write_memory_project_array :: proc(b:^strings.Builder, values:[]domain.Project_ID){ strings.write_byte(b,'['); for v,i in values { if i>0 do strings.write_byte(b,','); strings.write_byte(b,'"'); write_handler_json_string(b,string(v)); strings.write_byte(b,'"') }; strings.write_byte(b,']') }
write_chat_json :: proc(b:^strings.Builder,c:domain.Chat_Conversation){ strings.write_string(b,"{\"conversation_id\":\""); write_handler_json_string(b,c.conversation_id); strings.write_string(b,"\",\"agent_id\":\""); write_handler_json_string(b,c.agent_id); strings.write_string(b,"\",\"agent_instance_id\":\""); write_handler_json_string(b,c.agent_instance_id); strings.write_string(b,"\",\"project_id\":\""); write_handler_json_string(b,string(c.project_id)); strings.write_string(b,"\",\"chain_id\":\""); write_handler_json_string(b,c.chain_id); strings.write_string(b,"\",\"title\":\""); write_handler_json_string(b,c.title); strings.write_string(b,"\",\"unread_count\":"); strings.write_string(b,fmt.tprintf("%d",c.unread_count)); strings.write_string(b,",\"last_message_preview\":\""); write_handler_json_string(b,c.last_message_preview); strings.write_string(b,"\",\"last_message_at\":\""); write_handler_json_string(b,c.last_message_at); strings.write_string(b,"\",\"updated_at\":\""); write_handler_json_string(b,c.updated_at); strings.write_string(b,"\"}") }
write_chat_json_with_runtime :: proc(b:^strings.Builder,c:domain.Chat_Conversation,h:^Content_Handlers,auth:contracts.Auth_Context, policy:^Conversation_Write_State=nil){
	bridge_id:=""; runtime_status:=""; activity_status:=""; agent_name:=""; agent_slug:=""; agent_display_name:=""
	if h!=nil && h.agents!=nil { if c.agent_instance_id!="" { if inst,inst_ok,_:=agent_service.get_instance(h.agents,auth,c.agent_instance_id); inst_ok { bridge_id=inst.bridge_id; runtime_status=inst.runtime_status; activity_status=inst.activity_status; agent_display_name=inst.display_name } }; if c.agent_id!="" { if agent,agent_ok,_:=agent_service.get_agent(h.agents,auth,c.agent_id); agent_ok { agent_name=agent.name; agent_slug=agent.slug } } }
	last_at:=chat_last_message_at(c)
	standard_direction:=chat_last_message_standard_direction(c.last_message_direction)
	sender_name:="You" if standard_direction=="sent" else agent_name
	strings.write_string(b,"{\"conversation_id\":\""); write_handler_json_string(b,c.conversation_id)
	strings.write_string(b,"\",\"agent_id\":\""); write_handler_json_string(b,c.agent_id)
	strings.write_string(b,"\",\"agent_name\":\""); write_handler_json_string(b,agent_name)
	strings.write_string(b,"\",\"agent_display_name\":\""); write_handler_json_string(b,agent_display_name)
	strings.write_string(b,"\",\"agent_slug\":\""); write_handler_json_string(b,agent_slug)
	strings.write_string(b,"\",\"agent_instance_id\":\""); write_handler_json_string(b,c.agent_instance_id)
	strings.write_string(b,"\",\"bridge_id\":\""); write_handler_json_string(b,bridge_id)
	strings.write_string(b,"\",\"runtime_status\":\""); write_handler_json_string(b,runtime_status)
	// H13: emit activity_status so the sidebar status dot can animate ONLY when the
	// agent is actually WORKING (runtime live AND activity active/busy/working),
	// not merely live-idle. Additive/optional — existing consumers ignore it.
	strings.write_string(b,"\",\"activity_status\":\""); write_handler_json_string(b,activity_status)
	strings.write_string(b,"\",\"project_id\":\""); write_handler_json_string(b,string(c.project_id))
	strings.write_string(b,"\",\"chain_id\":\""); write_handler_json_string(b,c.chain_id)
	strings.write_string(b,"\",\"title\":\""); write_handler_json_string(b,c.title)
	strings.write_string(b,"\",\"unread_count\":"); strings.write_string(b,fmt.tprintf("%d",c.unread_count))
	if policy != nil && policy.generation > 0 {
		strings.write_string(b, fmt.tprintf(",\"write_generation\":%d,\"writes_enabled\":%t", policy.generation, policy.enabled))
	}
	strings.write_string(b,",\"message_count\":"); strings.write_string(b,fmt.tprintf("%d",c.message_count))
	strings.write_string(b,",\"last_message_preview\":\""); write_handler_json_string(b,c.last_message_preview)
	strings.write_string(b,"\",\"last_message_at\":\""); write_handler_json_string(b,last_at)
	strings.write_string(b,"\",\"last_message_direction\":\""); write_handler_json_string(b,c.last_message_direction)
	strings.write_string(b,"\",\"last_message_unix_ms\":"); strings.write_string(b,fmt.tprintf("%d",rfc3339_unix_ms(last_at)))
	strings.write_string(b,",\"updated_at\":\""); write_handler_json_string(b,c.updated_at)
	strings.write_string(b,"\",\"participants\":[{\"role\":\"user\",\"display_name\":\"You\"},{\"role\":\"agent\",\"agent_id\":\""); write_handler_json_string(b,c.agent_id)
	strings.write_string(b,"\",\"agent_instance_id\":\""); write_handler_json_string(b,c.agent_instance_id)
	strings.write_string(b,"\",\"display_name\":\""); write_handler_json_string(b,agent_name)
	strings.write_string(b,"\"}],\"last_message\":{\"message_id\":\""); write_handler_json_string(b,c.last_message_id)
	strings.write_string(b,"\",\"direction\":\""); write_handler_json_string(b,standard_direction)
	strings.write_string(b,"\",\"raw_direction\":\""); write_handler_json_string(b,c.last_message_direction)
	strings.write_string(b,"\",\"body_preview\":\""); write_handler_json_string(b,c.last_message_preview)
	strings.write_string(b,"\",\"created_at\":\""); write_handler_json_string(b,last_at)
	strings.write_string(b,"\",\"created_unix_ms\":"); strings.write_string(b,fmt.tprintf("%d",rfc3339_unix_ms(last_at)))
	strings.write_string(b,",\"message_type\":\""); write_handler_json_string(b,c.last_message_type)
	strings.write_string(b,"\",\"message_status\":\""); write_handler_json_string(b,c.last_message_status)
	strings.write_string(b,"\",\"sender\":{\"display_name\":\""); write_handler_json_string(b,sender_name)
	strings.write_string(b,"\",\"agent_id\":\""); write_handler_json_string(b,c.last_message_sender_agent_id)
	strings.write_string(b,"\",\"agent_instance_id\":\""); write_handler_json_string(b,c.last_message_sender_agent_instance_id)
	strings.write_string(b,"\"}}}")
}
write_channel_display_json :: proc(b: ^strings.Builder,m: domain.Chat_Message,svc: ^content_service.Content_Service) {
	if svc==nil || svc.channel_display.get==nil do return
	result := svc.channel_display.get(svc.channel_display.ctx,m)
	if result.provider=="" || result.status=="" do return
	strings.write_string(b,`,"channel":{"provider":"`)
	write_handler_json_string(b,result.provider)
	strings.write_string(b,`","status":"`)
	write_handler_json_string(b,result.status)
	strings.write_string(b,`"}`)
}

write_channel_quote_json :: proc(b: ^strings.Builder,m: domain.Chat_Message,svc: ^content_service.Content_Service) {
	if svc==nil || svc.channel_quote.get==nil do return
	quote := svc.channel_quote.get(svc.channel_quote.ctx,m)
	if !quote.present do return
	if quote.message_id=="" {
		strings.write_string(b,`,"channel_quote":{"status":"unavailable"}`)
		return
	}
	strings.write_string(b,`,"channel_quote":{"status":"available","message_id":"`)
	contracts.write_json_string(b,quote.message_id)
	strings.write_string(b,`","sealed_body":"`)
	contracts.write_json_string(b,quote.body)
	strings.write_string(b,`"}`)
}

write_message_json :: proc(b:^strings.Builder,m:domain.Chat_Message,svc:^content_service.Content_Service){ refs:=content_service.message_artifact_refs(svc,m.owner_user_id,m.artifact_ids_json); body:=content_service.message_body_for_response(m,refs); typ:=m.message_type; if typ=="" do typ="text"; status:=m.message_status; if status=="" do status="complete"; metadata:=m.metadata_json; if strings.trim_space(metadata)=="" do metadata="{}"; strings.write_string(b,"{\"message_id\":\""); write_handler_json_string(b,m.message_id); strings.write_string(b,"\",\"conversation_id\":\""); write_handler_json_string(b,m.conversation_id); strings.write_string(b,"\",\"direction\":\""); write_handler_json_string(b,m.direction); strings.write_string(b,"\",\"body\":\""); write_handler_json_string(b,body); strings.write_string(b,"\",\"artifact_ids\":"); strings.write_string(b,artifact_json_or_empty(m.artifact_ids_json)); write_message_artifact_refs_json(b,refs); strings.write_string(b,",\"message_type\":\""); write_handler_json_string(b,typ); strings.write_string(b,"\",\"message_status\":\""); write_handler_json_string(b,status); strings.write_string(b,"\",\"metadata\":"); strings.write_string(b,metadata); strings.write_string(b,",\"metadata_json\":\""); write_handler_json_string(b,metadata); strings.write_string(b,"\",\"created_at\":\""); write_handler_json_string(b,m.created_at); strings.write_string(b,"\",\"delivered_at\":\""); write_handler_json_string(b,m.delivered_at); strings.write_string(b,"\",\"read_at\":\""); write_handler_json_string(b,m.read_at); strings.write_string(b,"\",\"origin\":\""); write_handler_json_string(b,m.content_origin); strings.write_byte(b, '"'); write_message_sender_json(b,m); write_question_answer_state(b,m,svc); write_acp_delivery_json(b,m,svc); write_channel_display_json(b,m,svc); write_channel_quote_json(b,m,svc); strings.write_byte(b, '}') }
// write_message_artifact_refs_json writes `,"artifacts":[{artifact_id,kind,mime,available}]`
// beside artifact_ids so agents (terminal `chat read` JSON and the ACP prompt) see
// each attachment's kind and media type (REQ-VOICE-5).
write_message_artifact_refs_json :: proc(b:^strings.Builder, refs:[]content_service.Message_Artifact_Ref) {
	strings.write_string(b, ",\"artifacts\":[")
	for r, i in refs {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_string(b, "{\"artifact_id\":\""); write_handler_json_string(b, r.artifact_id)
		strings.write_string(b, "\",\"kind\":\""); write_handler_json_string(b, r.kind)
		strings.write_string(b, "\",\"mime\":\""); write_handler_json_string(b, r.mime)
		strings.write_string(b, "\",\"available\":"); strings.write_string(b, "true" if r.available else "false")
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, ']')
}
// write_artifact_json: current_version/version_count are additive (REQ-ART-V1);
// version_no > 0 marks a response describing that specific version.
write_artifact_json :: proc(b:^strings.Builder,a:domain.Artifact,with_content:bool,version_no:=0){ strings.write_string(b,"{\"artifact_id\":\""); write_handler_json_string(b,a.artifact_id); strings.write_string(b,"\",\"kind\":\""); write_handler_json_string(b,a.kind); strings.write_string(b,"\",\"name\":\""); write_handler_json_string(b,a.name); strings.write_string(b,"\",\"description\":\""); write_handler_json_string(b,a.description); strings.write_string(b,"\",\"content_type\":\""); write_handler_json_string(b,a.content_type); strings.write_string(b,"\",\"mime\":\""); write_handler_json_string(b,a.mime); strings.write_string(b,"\",\"ext\":\""); write_handler_json_string(b,a.ext); strings.write_string(b,"\",\"sha256\":\""); write_handler_json_string(b,a.sha256); strings.write_string(b,"\",\"origin_kind\":\""); write_handler_json_string(b,a.origin_kind); strings.write_string(b,"\",\"origin_ref\":\""); write_handler_json_string(b,a.origin_ref); strings.write_string(b,"\",\"agent_id\":\""); write_handler_json_string(b,a.agent_id); strings.write_string(b,"\",\"agent_instance_id\":\""); write_handler_json_string(b,a.agent_instance_id); strings.write_string(b,"\",\"chain_id\":\""); write_handler_json_string(b,a.chain_id); strings.write_string(b,"\",\"task_id\":\""); write_handler_json_string(b,a.task_id); strings.write_string(b,"\",\"project_id\":\""); write_handler_json_string(b,string(a.project_id)); strings.write_string(b,"\",\"link\":\"artifact://"); write_handler_json_string(b,a.artifact_id); strings.write_string(b,"\",\"size_bytes\":"); strings.write_string(b,fmt.tprintf("%d",a.size_bytes)); if with_content {strings.write_string(b,",\"content\":\""); write_handler_json_string(b,a.content); strings.write_byte(b,'"')}; if a.current_version > 0 {strings.write_string(b,",\"current_version\":"); strings.write_int(b,a.current_version); strings.write_string(b,",\"version_count\":"); strings.write_int(b,max(a.version_count,a.current_version))}; if version_no > 0 {strings.write_string(b,",\"version_no\":"); strings.write_int(b,version_no)}; strings.write_string(b,",\"deleted_at\":\""); write_handler_json_string(b,a.deleted_at); strings.write_string(b,"\",\"created_at\":\""); write_handler_json_string(b,a.created_at); strings.write_string(b,"\",\"updated_at\":\""); write_handler_json_string(b,a.updated_at); strings.write_string(b,"\"}") }
write_template_json :: proc(b:^strings.Builder,t:domain.Template){ strings.write_string(b,"{\"template_id\":\""); write_handler_json_string(b,t.template_id); strings.write_string(b,"\",\"is_system\":"); strings.write_string(b,"true" if t.is_system else "false"); strings.write_string(b,",\"name\":\""); write_handler_json_string(b,t.name); strings.write_string(b,"\",\"description\":\""); write_handler_json_string(b,t.description); strings.write_string(b,"\",\"persona\":\""); write_handler_json_string(b,t.persona); strings.write_string(b,"\",\"instructions\":\""); write_handler_json_string(b,t.instructions); strings.write_string(b,fmt.tprintf("\",\"memory_budget_bytes\":%d}",t.memory_budget_bytes)) }

// chat_instance_runtime_active reports whether the conversation's bound agent
// instance is in a live runtime state (used by the ?active filter). No instance,
// or an unresolvable/stopped one, counts as inactive.
chat_instance_runtime_active :: proc(c:domain.Chat_Conversation,h:^Content_Handlers,auth:contracts.Auth_Context)->bool{
	if h==nil || h.agents==nil || c.agent_instance_id=="" do return false
	inst,inst_ok,_:=agent_service.get_instance(h.agents,auth,c.agent_instance_id)
	if !inst_ok do return false
	return agent_service.runtime_expected_active(inst.runtime_status)
}

chat_last_message_at :: proc(c:domain.Chat_Conversation)->string{ if c.last_message_created_at!="" do return c.last_message_created_at; if c.last_message_at!="" do return c.last_message_at; if c.updated_at!="" do return c.updated_at; return c.created_at }
chat_page_cursor :: proc(c:domain.Chat_Conversation)->string{ at:=chat_last_message_at(c); if at=="" do return ""; return strings.concatenate({at,"|",c.conversation_id}) }
artifact_page_cursor :: proc(a: domain.Artifact, sort_field: string) -> string {
	sort_val := a.updated_at
	switch strings.to_lower(strings.trim_space(sort_field), context.temp_allocator) {
	case "created_at":
		sort_val = a.created_at
	case "name":
		sort_val = a.name
	case "size_bytes":
		sort_val = fmt.tprintf("%d", a.size_bytes)
	case:
		sort_val = a.updated_at
	}
	return fmt.tprintf("%s|%s", sort_val, a.artifact_id)
}
chat_last_message_standard_direction :: proc(direction:string)->string{ switch direction { case "user_to_agent": return "sent"; case "agent_to_user": return "received" }; if direction=="" do return ""; return direction }

rfc3339_unix_ms :: proc(value:string)->i64{
	if len(value)<19 do return 0
	year,ok:=rfc3339_part(value,0,4); if !ok do return 0
	month,ok2:=rfc3339_part(value,5,2); if !ok2 do return 0
	day,ok3:=rfc3339_part(value,8,2); if !ok3 do return 0
	hour,ok4:=rfc3339_part(value,11,2); if !ok4 do return 0
	minute,ok5:=rfc3339_part(value,14,2); if !ok5 do return 0
	second,ok6:=rfc3339_part(value,17,2); if !ok6 do return 0
	if month<1 || month>12 || day<1 || day>31 || hour<0 || hour>23 || minute<0 || minute>59 || second<0 || second>60 do return 0
	days:i64=0
	for y:=1970; y<year; y+=1 { days += 366 if rfc3339_leap_year(y) else 365 }
	for m:=1; m<month; m+=1 { days += i64(rfc3339_month_days(year,m)) }
	days += i64(day-1)
	return (((days*24 + i64(hour))*60 + i64(minute))*60 + i64(second))*1000
}
rfc3339_part :: proc(value:string,start,count:int)->(int,bool){ if start<0 || count<=0 || start+count>len(value) do return 0,false; parsed,ok:=strconv.parse_int(value[start:start+count]); if !ok do return 0,false; return int(parsed),true }
rfc3339_leap_year :: proc(year:int)->bool{ if year%400==0 do return true; if year%100==0 do return false; return year%4==0 }
rfc3339_month_days :: proc(year,month:int)->int{ switch month { case 1,3,5,7,8,10,12: return 31; case 4,6,9,11: return 30; case 2: return 29 if rfc3339_leap_year(year) else 28 }; return 30 }

query_value :: proc(q,key:string)->string{ parts:=strings.split(q,"&"); defer delete(parts); for p in parts{ eq:=strings.index_byte(p,'='); if eq>=0 && p[:eq]==key do return query_component_decode(p[eq+1:]) }; return "" }
// memory_filter_query resolves a single filter value for a targeting dimension.
// It prefers the plural key (agent_ids/...) and falls back to the singular key,
// accepting a CSV or repeated value and returning the first non-empty token.
memory_filter_query :: proc(q, plural_key, singular_key: string) -> string {
	raw := query_value(q, plural_key)
	if raw == "" do raw = query_value(q, singular_key)
	if raw == "" do return ""
	if comma := strings.index_byte(raw, ','); comma >= 0 do return strings.trim_space(raw[:comma])
	return strings.trim_space(raw)
}
query_component_decode :: proc(value:string)->string{
	if strings.index_byte(value,'%')<0 && strings.index_byte(value,'+')<0 do return value
	b:=strings.builder_make()
	i:=0
	for i<len(value) {
		ch:=value[i]
		if ch=='+' { strings.write_byte(&b,' '); i+=1; continue }
		if ch=='%' && i+2<len(value) {
			hi,ok_hi:=query_hex_nibble(value[i+1]); lo,ok_lo:=query_hex_nibble(value[i+2])
			if ok_hi && ok_lo { strings.write_byte(&b,byte(hi*16+lo)); i+=3; continue }
		}
		strings.write_byte(&b,ch); i+=1
	}
	return strings.to_string(b)
}
query_hex_nibble :: proc(ch:byte)->(int,bool){ if ch>='0' && ch<='9' do return int(ch-'0'),true; if ch>='a' && ch<='f' do return int(ch-'a')+10,true; if ch>='A' && ch<='F' do return int(ch-'A')+10,true; return 0,false }
query_int :: proc(q,key:string,d:int)->int{ v:=query_value(q,key); if p,ok:=strconv.parse_int(v); ok do return int(p); return d }
query_bool :: proc(q,key:string,d:bool)->bool{ v:=query_value(q,key); if v=="" do return d; return v=="true" || v=="1" || v=="yes" }
json_body_int :: proc(body, key: string, d: int) -> int { return jsonx.extract_int(body, key, d) }
pane_capture_request_id_from_metadata :: proc(metadata:string)->string{ return json_string(metadata,"pane_capture_request_id") }
json_array_raw :: proc(body, key: string, allocator := context.allocator) -> string {
	res, ok := jsonx.extract_raw_array(body, key, false, allocator)
	if !ok do return "[]"
	return res
}
json_object_string :: proc(body, obj, key: string, allocator := context.allocator) -> string {
	raw_obj, ok := jsonx.extract_raw_object(body, obj, false, context.temp_allocator)
	if !ok do return ""
	return jsonx.extract_string(raw_obj, key, "", false, allocator)
}
artifact_json_or_empty :: proc(v:string)->string{ if strings.trim_space(v)=="" do return "[]"; return v }
