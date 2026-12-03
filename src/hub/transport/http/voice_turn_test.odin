package http

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "core:time"
import voice "odin_test:hub/service/voice"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

voice_turn_claim :: `"call_focus":{"session_id":"call","device_id":"tab","epoch":1}`

attach_voice_turn_fixture :: proc(t: ^testing.T, h: ^Voice_Handlers, chat: ^Content_Handlers) {
    voice.call_registry_init(&h.live.calls)
    chat.voice_calls = h
    now := time.now()
    focus, _ := voice.call_select(&h.live.calls, {id="call", owner="tanmay", agent_instance_id="inst_mq", conversation_id="chat_mq", device_id="tab"}, {}, now)
    _, attached := voice.call_attach(&h.live.calls, focus.owner, focus.id, focus.device_id, focus.epoch, now)
    testing.expect(t, attached)
}

@(test)
voice_http_messages_keep_the_normal_intake_and_send_contract :: proc(t: ^testing.T) {
    arena:=ad_arena();defer virtual.arena_destroy(&arena)
    context.allocator=virtual.arena_allocator(&arena);context.temp_allocator=context.allocator
    f: ACP_Chat_Fixture; ad_open(t,&f);defer mq_http_base_close(f.mq.base)
    f.mq.handlers.agents=nil // the fake receiver is already running
    h: Voice_Handlers
    attach_voice_turn_fixture(t, &h, &f.mq.handlers)
    defer voice.call_registry_destroy(&h.live.calls)
    body:=acp_chat_seal("same user's words")
    heard:=acp_chat_seal("private played excerpt")
    reply_body:=acp_chat_seal("same agent words")
    user_rows: [2]domain.Chat_Message
    replies: [2]domain.Chat_Message
    user_path:="/api/v1/chats/chat_mq/messages"
    agent_path:="/api/v1/agent-actions/chat/send-to-user"
    for is_voice,i in ([]bool{false,true}) {
        meta:=fmt.tprintf(`,%s,"metadata":{{"voice":{{"source":"call","utterance_id":"u1","interrupted_reply_id":"msg_previous","heard_until":"%s"}}}}`,voice_turn_claim,heard) if is_voice else ""
        req:=mq_http_req(f.mq.base,user_path,fmt.tprintf(`{{"body":"%s"%s}}`,body,meta))
        response:=send_chat_message_handler(&f.mq.handlers,req)
        if !testing.expect(t,response.status==201 && strings.contains(response.body,`"state":"accepted"`),response.body) do return
        if is_voice {
            testing.expect(t,strings.contains(response.body,heard))
            testing.expect(t,!strings.contains(response.body,"private played excerpt"))
        }
        row,stored,_:=iface.content_get_message(&f.mq.repo,jsonx_reply_id(response.body))
        if !testing.expect(t,stored) do return
        user_rows[i]=row
        if is_voice do testing.expect(t,strings.contains(row.metadata_json,heard) && !strings.contains(row.metadata_json,"private played excerpt"))

        extras:=`,"reply_message_id":"msg_0123456789abcdef","metadata":{"voice":{"reply":true,"interrupted":true}}` if is_voice else ""
        params:=fmt.tprintf(`{{"body":"%s","reply_to":"%s"%s}}`,reply_body,row.message_id,extras)
        r:=agent_action_chat_send_to_user_handler(&f.mq.agent_handlers,ro_agent_req(&f,agent_path,params))
        if !testing.expect(t,r.status==201,r.body) do return
        reply,saved,_:=iface.content_get_message(&f.mq.repo,jsonx_reply_id(r.body))
        if !testing.expect(t,saved) do return
        replies[i]=reply
        if is_voice {
            testing.expect(t,strings.contains(reply.metadata_json,`"reply":true`) && strings.contains(reply.metadata_json,`"interrupted":true`))
            testing.expect(t,!strings.contains(reply.metadata_json,`"heard_until"`),"the previous reply is never edited with playback progress")
            // A lost response may re-encrypt on retry for a routed channel.
            params=fmt.tprintf(`{{"body":"%s","reply_to":"%s"%s}}`,acp_chat_seal("same agent words"),row.message_id,extras)
            again:=agent_action_chat_send_to_user_handler(&f.mq.agent_handlers,ro_agent_req(&f,agent_path,params))
            testing.expect(t,again.status==200 && jsonx_reply_id(again.body)==reply.message_id)
        }
    }
    for rows in ([2][2]domain.Chat_Message{user_rows,replies}) {
        expected, actual := rows[0],rows[1]
        testing.expect_value(t,actual.body,expected.body)
        testing.expect_value(t,actual.direction,expected.direction)
        testing.expect_value(t,actual.message_type,expected.message_type)
        testing.expect_value(t,actual.message_status,expected.message_status)
        testing.expect_value(t,actual.sender_agent_instance_id,expected.sender_agent_instance_id)
        testing.expect_value(t,actual.artifact_ids_json,expected.artifact_ids_json)
        testing.expect(t,!strings.contains(expected.metadata_json,`"voice"`) && strings.contains(actual.metadata_json,`"voice"`))
    }
    testing.expect_value(t,ad_count(&f,"notify_agent_message"),2)
    c,_,_:=iface.content_get_conversation(&f.mq.repo,"chat_mq")
    testing.expect_value(t,c.unread_count,2)
    for invalid in ([]string{
        "do not store this unsealed",
        "vault:v2:looks-private but is not an envelope",
        strings.concatenate({heard," trailing cleartext"},context.temp_allocator),
        "vault:v2:0123456789abcdef:e1:AA==",
    }) {
        bad:=mq_http_req(f.mq.base,user_path,fmt.tprintf(`{{"body":"%s","metadata":{{"voice":{{"source":"call","heard_until":"%s"}}}}}}`,body,invalid))
        testing.expect_value(t,send_chat_message_handler(&f.mq.handlers,bad).status,400)
    }
    rows,_:=iface.content_list_messages(&f.mq.repo,"chat_mq","tanmay",100,"")
    testing.expect_value(t,len(rows),4)
}

voice_generation_read :: proc(_:rawptr,_:contracts.Auth_Context,_:string) -> (Conversation_Write_State,domain.Domain_Error) {
    return {generation=1,enabled=true,instance_id="inst_mq"},{}
}

@(test)
voice_http_generation_receipt_compares_only_client_voice_metadata :: proc(t: ^testing.T) {
    arena:=ad_arena();defer virtual.arena_destroy(&arena)
    context.allocator=virtual.arena_allocator(&arena);context.temp_allocator=context.allocator
    f: ACP_Chat_Fixture;ad_open(t,&f);defer mq_http_base_close(f.mq.base)
    f.mq.handlers.write_policy={read=voice_generation_read}
    h: Voice_Handlers
    attach_voice_turn_fixture(t, &h, &f.mq.handlers)
    defer voice.call_registry_destroy(&h.live.calls)
    path:="/api/v1/chats/chat_mq/messages"
    body:=acp_chat_seal("generation-scoped voice input")
    prefix:=fmt.tprintf(`{{"body":"%s",%s,"activation_generation":1,"idempotency_key":"voice-intent","metadata":`,body,voice_turn_claim)
    first_meta:=`{"voice":{"source":"call","heard_until":12,"interrupted_reply_id":"msg_previous","duration_s":1}}`
    req:=mq_http_req(f.mq.base,path,strings.concatenate({prefix,first_meta,"}"},context.temp_allocator))
    first:=send_chat_message_handler(&f.mq.handlers,req)
    if !testing.expect(t,first.status==201,first.body) do return
    id:=jsonx_reply_id(first.body)
    // Preserve the client fields when conversation-side logic added its own
    // authenticated marker. Its presence is not a different write intent.
    enriched:=`{"action_card_outcome":{"card_id":"card_server"},"voice":{"source":"call","heard_until":12,"interrupted_reply_id":"msg_previous","duration_s":1}}`
    _,updated,err:=iface.content_update_message(&f.mq.repo,"tanmay","chat_mq",id,body,"complete",enriched)
    if !testing.expect(t,updated,err.message) do return
    same:=`{"voice":{"duration_s":1.0,"interrupted_reply_id":"msg_previous","heard_until":12,"source":"call"}}`
    req.body=strings.concatenate({prefix,same,"}"},context.temp_allocator)
    retry:=send_chat_message_handler(&f.mq.handlers,req)
    testing.expect(t,retry.status==200 && jsonx_reply_id(retry.body)==id,retry.body)
    for changed in ([]string{
        `{"voice":{"source":"typed","heard_until":12,"interrupted_reply_id":"msg_previous","duration_s":1}}`,
        `{"voice":{"source":"call","heard_until":13,"interrupted_reply_id":"msg_previous","duration_s":1}}`,
        `{}`,
    }) {
        req.body=strings.concatenate({prefix,changed,"}"},context.temp_allocator)
        conflict:=send_chat_message_handler(&f.mq.handlers,req)
        testing.expect(t,conflict.status==409,conflict.body)
    }
    rows,_:=iface.content_list_messages(&f.mq.repo,"chat_mq","tanmay",10,"")
    testing.expect_value(t,len(rows),1)
    testing.expect_value(t,ad_count(&f,"notify_agent_message"),1)
}

@(test)
voice_http_cancel_requires_owner_and_targets_current_launch :: proc(t: ^testing.T) {
    arena:=ad_arena();defer virtual.arena_destroy(&arena)
    context.allocator=virtual.arena_allocator(&arena);context.temp_allocator=context.allocator
    f: ACP_Chat_Fixture;ad_open(t,&f);defer mq_http_base_close(f.mq.base)
    f.mq.base.ag_svc.bridge_command_sink={ctx=&f.delivery_sink,send_runtime_command_wait=ad_sink_wait}
    h:=Agent_Handlers{auth=&f.mq.base.auth_svc,agents=&f.mq.base.ag_svc}
    path:="/api/v1/agent-instances/inst_mq/turn/cancel"
    testing.expect_value(t,agent_turn_cancel_handler(&h,mq_http_req(f.mq.base,path,`{"reason":"barge_in"}`,"other-owner")).status,404)
    testing.expect_value(t,agent_turn_cancel_handler(&h,mq_http_req(f.mq.base,path,`{"reason":42}`)).status,400)
    testing.expect_value(t,len(f.delivery_sink.commands),0)
    r:=agent_turn_cancel_handler(&h,mq_http_req(f.mq.base,path,`{"reason":"barge_in"}`))
    testing.expect(t,r.status==200,r.body)
    if !testing.expect_value(t,len(f.delivery_sink.commands),1) do return
    cmd: contracts.Agent_Turn_Cancel_Command
    testing.expect(t,json.unmarshal_string(f.delivery_sink.commands[0],&cmd,allocator=context.temp_allocator)==nil)
    testing.expect_value(t,cmd.type,contracts.AGENT_TURN_CANCEL_COMMAND)
    testing.expect_value(t,cmd.agent_instance_id,"inst_mq")
    testing.expect_value(t,cmd.launch_epoch,"epoch")
    testing.expect_value(t,cmd.reason,"barge_in")
    testing.expect(t,cmd.command_id!="")
    testing.expect_value(t,agent_turn_cancel_handler(&h,mq_http_req(f.mq.base,path,`{"reason":"barge_in","expected_turn_id":"turn_a"}`)).status,400)
    testing.expect_value(t,agent_turn_cancel_handler(&h,mq_http_req(f.mq.base,path,`{"reason":"barge_in","expected_launch_epoch":"epoch"}`)).status,400)
    obsolete:=agent_turn_cancel_handler(&h,mq_http_req(f.mq.base,path,`{"reason":"barge_in","expected_launch_epoch":"old_epoch","expected_turn_id":"turn_a"}`))
    testing.expect(t,obsolete.status==409 && strings.contains(obsolete.body,"stale_launch"),obsolete.body)
    testing.expect_value(t,len(f.delivery_sink.commands),1)
    expected:=`{"reason":"barge_in","expected_launch_epoch":"epoch","expected_turn_id":"turn_a"}`
    guarded:=agent_turn_cancel_handler(&h,mq_http_req(f.mq.base,path,expected))
    testing.expect(t,guarded.status==200,guarded.body)
    if !testing.expect_value(t,len(f.delivery_sink.commands),2) do return
    cmd={}
    testing.expect(t,json.unmarshal_string(f.delivery_sink.commands[1],&cmd,allocator=context.temp_allocator)==nil)
    testing.expect_value(t,cmd.type,contracts.AGENT_TURN_CANCEL_EXPECTED_COMMAND)
    testing.expect_value(t,cmd.agent_instance_id,"inst_mq")
    testing.expect_value(t,cmd.launch_epoch,"epoch")
    testing.expect_value(t,cmd.expected_turn_id,"turn_a")
    f.delivery_sink.refuse=true;f.delivery_sink.cause="stale_turn"
    stale:=agent_turn_cancel_handler(&h,mq_http_req(f.mq.base,path,expected))
    testing.expect(t,stale.status==409 && strings.contains(stale.body,"stale_turn"),stale.body)
    f.delivery_sink.refuse=true;f.delivery_sink.cause="turn_not_cancelled"
    refused:=agent_turn_cancel_handler(&h,mq_http_req(f.mq.base,path,`{"reason":"barge_in"}`))
    testing.expect(t,refused.status==409 && strings.contains(refused.body,"turn_not_cancelled"),refused.body)
}

@(test)
voice_http_inbox_read_cannot_steal_the_next_call_turn :: proc(t: ^testing.T) {
    arena:=ad_arena();defer virtual.arena_destroy(&arena)
    context.allocator=virtual.arena_allocator(&arena);context.temp_allocator=context.allocator
    f: ACP_Chat_Fixture;ad_open(t,&f);defer mq_http_base_close(f.mq.base)
    f.mq.handlers.agents=nil
    h: Voice_Handlers
    attach_voice_turn_fixture(t, &h, &f.mq.handlers)
    defer voice.call_registry_destroy(&h.live.calls)
    user_path:="/api/v1/chats/chat_mq/messages"
    agent_read:="/api/v1/agent-actions/chat/read"
    input_body:=acp_chat_seal("Call transcript")
    voice_body:=fmt.tprintf(`{{"body":"%s",%s,"metadata":{{"voice":{{"source":"call"}}}}}}`,input_body,voice_turn_claim)
    first:=send_chat_message_handler(&f.mq.handlers,mq_http_req(f.mq.base,user_path,voice_body))
    if !testing.expect(t,first.status==201,first.body) do return
    first_id:=jsonx_reply_id(first.body)
    first_dispatch:=ad_report(&f,{launch_epoch="epoch",report_seq=1,inputs={{message_id=first_id,state="delivered",mode="prompt",turn_id="ham:epoch:1"}}})
    if !testing.expect(t,first_dispatch.status==200,first_dispatch.body) do return
    _, first_origin:=ro_reply(t,&f,reply_to=first_id)
    ro_expect_ids(t,first_origin,first_id)

    second:=send_chat_message_handler(&f.mq.handlers,mq_http_req(f.mq.base,user_path,voice_body))
    if !testing.expect(t,second.status==201,second.body) do return
    second_id:=jsonx_reply_id(second.body)
    // An unrelated startup reply can arrive before the waiting voice input
    // is dispatched. It must not impersonate a reply to that input.
    _, startup:=ro_reply(t,&f)
    testing.expect_value(t,startup.source,domain.REPLY_SOURCE_INHERITED)
    ro_expect_ids(t,startup,first_id)

    history:=agent_action_chat_read_handler(&f.mq.agent_handlers,ro_agent_req(&f,agent_read,`{"unread_only":false,"mark_read":true}`))
    testing.expect(t,history.status==200 && strings.contains(history.body,second_id),"history still exposes the transcript")
    ro_read(t,&f,`{"target_instance_id":"inst_mq"}`)
    second_row,_,_:=iface.content_get_message(&f.mq.repo,second_id)
    testing.expect_value(t,second_row.read_at,"")
    testing.expect_value(t,ad_row(&f,second_id).state,"sent")

    fetch:=agent_action_chat_read_handler(&f.mq.agent_handlers,ro_agent_req(&f,agent_read,`{"input_source":"bridge_acp","mark_read":false,"limit":100}`))
    testing.expect(t,fetch.status==200 && strings.contains(fetch.body,second_id),"the bridge can still fetch the second turn")
    ack:=agent_action_chat_read_handler(&f.mq.agent_handlers,ro_agent_req(&f,agent_read,fmt.tprintf(`{{"ack_message_ids":["%s"]}}`,second_id)))
    testing.expect(t,ack.status==200,ack.body)
    queued:=ad_queued(&f,2,second_id)
    testing.expect(t,queued.status==200,queued.body)

    typed_id:=ad_send(t,&f,"A plain typed input")
    inbox:=agent_action_chat_read_handler(&f.mq.agent_handlers,ro_agent_req(&f,agent_read,`{"limit":1,"oldest_first":true}`))
    testing.expect(t,inbox.status==200 && !strings.contains(inbox.body,second_id),"the actionable inbox does not take over queued voice")
    testing.expect(t,strings.contains(inbox.body,typed_id),"an older voice input does not use up the typed inbox page")
    testing.expect_value(t,ad_row(&f,second_id).agent_read_at,"")
    testing.expect_value(t,ad_row(&f,typed_id).mode,"read")
    testing.expect_value(t,ad_count(&f,contracts.ACP_INPUTS_READ_COMMAND),1)
    drop:=ad_cmd(&f,contracts.ACP_INPUTS_READ_COMMAND,0)
    testing.expect(t,strings.contains(drop,typed_id) && !strings.contains(drop,second_id),"only the plain typed message can be removed from native dispatch")
    _, typed_origin:=ro_reply(t,&f)
    testing.expect_value(t,typed_origin.source,domain.REPLY_SOURCE_CONSUMED)
    ro_expect_ids(t,typed_origin,typed_id)

    second_dispatch:=ad_report(&f,{launch_epoch="epoch",report_seq=3,inputs={{message_id=second_id,state="delivered",mode="prompt",turn_id="ham:epoch:2"}}})
    testing.expect(t,second_dispatch.status==200,second_dispatch.body)
    if !testing.expect_value(t,ad_row(&f,second_id).turn_id,"ham:epoch:2") do return

    // This is the existing bridge voice final send shape: stable reply ID,
    // explicit source bound to the native prompt, and a sealed response.
    final_params:=fmt.tprintf(`{{"body":"%s","reply_to":"%s","reply_message_id":"msg_0123456789abcdef","metadata":{{"voice":{{"reply":true}}}}}}`,acp_chat_seal("Second call reply"),second_id)
    final:=agent_action_chat_send_to_user_handler(&f.mq.agent_handlers,ro_agent_req(&f,"/api/v1/agent-actions/chat/send-to-user",final_params))
    if !testing.expect(t,final.status==201,final.body) do return
    parsed: Ro_Reply
    if !testing.expect(t,json.unmarshal_string(final.body,&parsed,allocator=context.temp_allocator)==nil,final.body) do return
    second_origin:=parsed.data.metadata.reply_origin
    testing.expect_value(t,second_origin.source,domain.REPLY_SOURCE_REPLY_TO)
    ro_expect_ids(t,second_origin,second_id)
}
