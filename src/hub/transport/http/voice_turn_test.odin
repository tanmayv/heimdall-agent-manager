package http

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(test)
voice_http_messages_keep_the_normal_intake_and_send_contract :: proc(t: ^testing.T) {
    arena:=ad_arena();defer virtual.arena_destroy(&arena)
    context.allocator=virtual.arena_allocator(&arena);context.temp_allocator=context.allocator
    f: ACP_Chat_Fixture; ad_open(t,&f);defer mq_http_base_close(f.mq.base)
    f.mq.handlers.agents=nil // the fake receiver is already running
    body:=acp_chat_seal("same user's words")
    heard:=acp_chat_seal("private played excerpt")
    reply_body:=acp_chat_seal("same agent words")
    user_rows: [2]domain.Chat_Message
    replies: [2]domain.Chat_Message
    user_path:="/api/v1/chats/chat_mq/messages"
    agent_path:="/api/v1/agent-actions/chat/send-to-user"
    for is_voice,i in ([]bool{false,true}) {
        meta:=fmt.tprintf(`,"metadata":{{"voice":{{"source":"call","utterance_id":"u1","interrupted_reply_id":"msg_previous","heard_until":"%s"}}}}`,heard) if is_voice else ""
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
    path:="/api/v1/chats/chat_mq/messages"
    body:=acp_chat_seal("generation-scoped voice input")
    prefix:=fmt.tprintf(`{{"body":"%s","activation_generation":1,"idempotency_key":"voice-intent","metadata":`,body)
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
