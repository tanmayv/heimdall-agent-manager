package main

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import channelvault "odin_test:lib/channelvault"
import vault "odin_test:lib/vault"

// Internal journal entry for ordinary chat.send. Live segments continue to
// use the existing observer path and are never treated as durable messages.
ACP_OUTBOX_CHAT_SEND :: "chat_send"

acp_chat_clear_voice_prefix :: proc(d: ^ACP_Chat_Durable) {
    if d.voice_prefix != "" {
        crypto.zero_explicit(raw_data(d.voice_prefix),len(d.voice_prefix))
        delete(d.voice_prefix,runtime.heap_allocator())
        d.voice_prefix=""
    }
}

acp_chat_append_voice_prefix :: proc(d: ^ACP_Chat_Durable) {
    // Split snapshots are projections of one turn. Retain their text in the
    // already-encrypted runtime journal until the full reply is committed.
    prefix:=strings.concatenate({d.voice_prefix,d.text},runtime.heap_allocator())
    acp_chat_clear_voice_prefix(d)
    d.voice_prefix=prefix
}

acp_chat_voice_finalize :: proc(r: ^ACP_Runtime) -> bool {
    d:=&r.chat.d
    if !d.voice_final_pending do return true
    if d.deferred_text!="" do return false
    merged:=strings.concatenate({d.voice_prefix,d.text},context.temp_allocator)
    defer crypto.zero_explicit(raw_data(merged),len(merged))
    if strings.trim_space(merged)=="" {
        d.voice_final_pending=false
        acp_runtime_replace(&d.voice_input_id,"")
        acp_chat_clear_voice_prefix(d)
        return true
    }
    if acp_chat_assistant_items(r.chat)>=ACP_CHAT_OUTBOX_ITEMS_MAX do return false
    kr,unlocked:=acp_chat_keyring()
    defer vault.keyring_wipe(&kr)
    if !unlocked do return false
    context.allocator=runtime.heap_allocator()
    sealed,ok:=bridge_encrypt_vault_text(merged,&kr)
    if !ok do return false
    if acp_chat_bytes(r.chat)+len(sealed)>ACP_CHAT_OUTBOX_MAX { delete(sealed);return false }
    id:=acp_chat_id_for_turn(r.instance,d.turn_id)
    inputs:=make([]string,1)
    inputs[0]=strings.clone(d.voice_input_id)
    append(&d.outbox,contracts.ACP_Assistant_Message_Input{
        kind=strings.clone(ACP_OUTBOX_CHAT_SEND),launch_epoch=strings.clone(r.epoch),
        message_id=strings.clone(id),revision=1,body=sealed,input_ids=inputs,
        stop_reason=strings.clone("interrupted") if d.voice_interrupted else "",
    })
    d.voice_final_pending=false
    acp_runtime_replace(&d.voice_input_id,"")
    acp_chat_clear_voice_prefix(d)
    acp_runtime_replace(&r.saved_outbox,acp_event_json(d^))
    return r.client==nil || r.client.in_frame || acp_rpc_checkpoint(r.client)
}

// Resolved once per input. For auto-save modes the inbox carries the input ID
// into the turn journal, so finalization does not re-interpret message metadata.
ACP_Chat_Reply_Mode :: struct {
    instruction, prefix: string,
    save_streamed_reply: bool,
}

acp_chat_reply_mode :: proc(voice: json.Object,reply_to: string) -> ACP_Chat_Reply_Mode {
    switch acp_event_string(voice,"source") {
    case contracts.CHAT_VOICE_SOURCE_NOTE:
        return {
            instruction="Voice reply mode: For this voice note, answer once in your normal assistant text, in the user's language. Keep the spoken part short and conversational. Do not read code or long lists aloud. Include necessary details in the same reply so they stay available in Heimdall.",
            save_streamed_reply=true,
        }
    case contracts.CHAT_VOICE_SOURCE_CALL, contracts.CHAT_VOICE_SOURCE_TYPED:
        // Typing during a live call still uses the call's spoken reply.
        return {
            instruction="Voice reply mode: Answer in your normal assistant text, in the user's language. It is spoken as it streams. Keep it short. Use chat send only for a separate follow-up with code or long detail.",
            prefix=acp_chat_voice_heard_note(voice),
            save_streamed_reply=true,
        }
    case:
        // G12: plain chat requires an explicit send, even though text can stream.
        return {instruction=fmt.tprintf("Attachments are fetchable artifact references. Inline images/resources are not supplied in this text prompt.\nReply with `./bin/ham-ctl chat send --to %s --body \"...\"`; your assistant text is not delivered as a message.",reply_to)}
    }
}

acp_chat_sealed_voice_note_valid :: proc(raw: string) -> bool {
    note: contracts.Voice_Note_Metadata
    return len(raw)<=contracts.VOICE_NOTE_MAX_METADATA_BYTES &&
           json.unmarshal_string(raw,&note,allocator=context.temp_allocator)==nil &&
           note.source==contracts.CHAT_VOICE_SOURCE_NOTE && contracts.voice_note_channel_valid(note.channel) &&
           note.duration_s>0 && note.duration_s<=contracts.VOICE_NOTE_MAX_SECONDS &&
           contracts.voice_field_clean(note.language,32)
}

acp_chat_voice_heard_note :: proc(voice: json.Object) -> string {
    if acp_event_string(voice,"interrupted_reply_id")=="" do return ""
    #partial switch heard in voice["heard_until"] {
    case json.String:
        if heard!="" {
            // Quote the ending, and never cut through a UTF-8 continuation byte.
            excerpt:=string(heard)
            if len(excerpt)>512 {
                start:=len(excerpt)-512
                for start<len(excerpt) && (excerpt[start]&0xc0)==0x80 do start+=1
                excerpt=fmt.tprintf("…%s",excerpt[start:])
            }
            return fmt.tprintf("(Your previous reply was interrupted; the user heard up to: %q)\n\n",excerpt)
        }
    case json.Integer:
        if heard>=0 do return fmt.tprintf("(Your previous reply was interrupted; the user heard up to character %d.)\n\n",heard)
    case:
    }
    return ""
}

acp_chat_publish_voice_reply :: proc(entry: json.Object, rec: Bridge_Local_Agent_Token_Record) -> ACP_Chat_Publication_Result {
    ids,ok:=entry["input_ids"].(json.Array)
    if !ok || len(ids)!=1 do return .Rejected
    source,source_ok:=ids[0].(json.String)
    if !source_ok || source=="" do return .Rejected
    params:=struct {
        to, body, reply_to, reply_message_id: string,
        channel_reply_id, input_message_id, source_proof: string `json:",omitempty"`,
        metadata: struct { voice: contracts.Chat_Voice_Reply_Metadata },
    }{
        to="user",body=acp_event_string(entry,"body"),reply_to=string(source),reply_message_id=acp_event_string(entry,"message_id"),
        metadata={voice={reply=true,interrupted=acp_event_string(entry,"stop_reason")=="interrupted"}},
    }
    // As in ham-ctl chat send, resolve the authenticated origin before
    // minting a channel proof. No plaintext is sent with this lookup.
    prep_req:=acp_event_json(struct{reply_to,reply_message_id:string}{params.reply_to,params.reply_message_id})
    prep_path:=bridge_agent_route("agent.chat.prepare_reply",prep_req).path
    prepared:=acp_chat_relay(prep_path,"agent.chat.prepare_reply",prep_req,rec,5000)
    defer delete(prepared.body)
    if acp_chat_publication_result(prepared)==.Retry do return .Retry
    scope_reply: struct { data: struct { scope: channelvault.Reply_Scope } }
    if prepared.ok && json.unmarshal_string(prepared.body,&scope_reply,allocator=context.temp_allocator)==nil {
        scope:=scope_reply.data.scope
        if scope.reply_message_id==params.reply_message_id {
            kr,unlocked:=acp_chat_keyring()
            defer vault.keyring_wipe(&kr)
            if !unlocked do return .Retry
            plain,opened:=bridge_decrypt_vault_token(params.body,&kr,context.temp_allocator)
            defer channelvault.wipe(plain)
            if !opened do return .Retry
            sealed,proof,authored:=channelvault.seal_authored(scope,plain,&kr,context.temp_allocator)
            if !authored do return .Retry
            params.body=sealed;params.source_proof=proof
            params.channel_reply_id=scope.reply_message_id;params.input_message_id=scope.input_message_id
        }
    }
    raw:=acp_event_json(params)
    route:=bridge_agent_route("agent.chat.send",raw)
    reply:=acp_chat_relay(route.path,"agent.chat.send",raw,rec,5000)
    defer delete(reply.body)
    return acp_chat_publication_result(reply)
}
