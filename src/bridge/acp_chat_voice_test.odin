package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

voice_test_enqueue :: proc(t: ^testing.T,f: ^T4_Runtime_Test,id,body: string,metadata: json.Object) -> bool {
    kr,_:=t5_keyring();defer vault.keyring_wipe(&kr)
    row:=acp_event_object(`{"direction":"user_to_agent"}`)
    row["message_id"]=json.String(id)
    row["body"]=json.String(body)
    row["metadata"]=metadata
    voice: bool
    prompt,opened:=acp_chat_input_text(row,&kr,&voice)
    if !testing.expect(t,opened) do return false
    raw:=acp_event_json(struct{id,text,voice_input_id:string}{id,prompt,id if voice else ""})
    return t4_runtime_call(f,strings.concatenate({"chat_queue:",raw},context.temp_allocator))
}

voice_test_reply_params: string
voice_test_send_count: int
voice_test_write :: proc(f: ^T4_Runtime_Test,index: int) -> string {
    sync.mutex_lock(&f.f.mu);defer sync.mutex_unlock(&f.f.mu)
    if index>=len(f.f.writes) do return ""
    return strings.clone(f.f.writes[index].bytes,context.temp_allocator)
}

voice_test_relay :: proc(path: []string,method,params: string,rec: Bridge_Local_Agent_Token_Record,timeout_ms: int) -> Bridge_Local_Relay_Result {
    if method=="agent.chat.prepare_reply" do return {ok=true,status=200,body=strings.clone(`{"data":{}}`)}
    if method!="agent.chat.send" || len(path)!=5 || path[4]!="send-to-user" do return {ok=true,status=400}
    delete(voice_test_reply_params,runtime.heap_allocator())
    voice_test_reply_params=strings.clone(params,runtime.heap_allocator())
    voice_test_send_count+=1
    return {ok=true,status=201,body=strings.clone("{}")}
}

@(test)
voice_acp_cancel_resolves_pending_permission_and_saves_partial_text :: proc(t: ^testing.T) {
    c4_chat_test(t,proc(t: ^testing.T,f: ^T4_Runtime_Test) {
        runtimes:=acp_runtimes
        acp_runtimes=make(map[string]^ACP_Runtime,runtime.heap_allocator())
        acp_runtimes[f.r.instance]=f.r
        defer {delete(acp_runtimes);acp_runtimes=runtimes;bridge_permission_test_reset(f.r.instance)}
        sync.mutex_lock(&bridge_runtime_mutex)
        for &inst in bridge_runtime_instances do if inst.agent_instance_id==f.r.instance do inst.runtime_transport=acp_agent_runtime.transport
        sync.mutex_unlock(&bridge_runtime_mutex)
        assertion:=fmt.tprintf("hit_%s~%s",f.r.instance,f.r.epoch)
        acp_runtime_replace(&f.r.rec.instance_token,assertion)
        sync.mutex_lock(&bridge_local_token_mutex)
        for &rec in bridge_local_token_records do if rec.agent_instance_id==f.r.instance do rec.instance_token=assertion
        sync.mutex_unlock(&bridge_local_token_mutex)
        f.r.client.callbacks.inbound_request=t9_inbound
        if !testing.expect(t,voice_test_enqueue(t,f,"msg_voice","Speak to me",acp_event_object(`{"voice":{"source":"call"}}`))) do return
        c4_text(f,t,1,"The part already generated")
        t9_permission(f,t,"8",2)
        blocker:=t9_blocker(t,f,"8")
        defer delete(blocker)
        stale:=bridge_agent_turn_cancel_result({agent_instance_id=f.r.instance,launch_epoch="replaced",command_id="cmd_stale",reason="barge_in"})
        defer delete(stale)
        testing.expect(t,strings.contains(stale,`"cause":"stale_launch"`))
        testing.expect_value(t,t16_writes(f),1)
        first_turn:=strings.clone(f.r.chat.d.turn_id,context.temp_allocator)
        if !testing.expect(t,first_turn!="") do return
        cancel:=bridge_agent_turn_cancel_result({type=contracts.AGENT_TURN_CANCEL_EXPECTED_COMMAND,
            agent_instance_id=f.r.instance,launch_epoch=f.r.epoch,expected_turn_id=first_turn,command_id="cmd_voice_cancel",reason="barge_in"})
        defer delete(cancel)
        if !testing.expect(t,strings.contains(cancel,`"status":"succeeded"`),cancel) {
            _=t4_runtime_call(f,"interrupt")
            return
        }
        t9_response(t,f,1,"8","")
        t9_worker_barrier(f)
        if !acp_test_wait(t,&f.f,.Writes,3) do return
        testing.expect(t,strings.contains(voice_test_write(f,2),"session/cancel"),"native session/cancel follows the permission response")
        for pending in bridge_blockers_list(f.r.instance) do testing.expect(t,pending.blocker_id!=blocker)
        t4_runtime_reply(t,f,0,`{"stopReason":"cancelled"}`,3)

        saved_reply: contracts.ACP_Assistant_Message_Input
        for entry in f.r.chat.d.outbox do if entry.kind==ACP_OUTBOX_CHAT_SEND do saved_reply=entry
        if !testing.expect(t,saved_reply.kind==ACP_OUTBOX_CHAT_SEND,"cancelled voice text reaches normal chat publication") do return
        testing.expect(t,vault.is_armored(saved_reply.body))
        c4_body(t,saved_reply,"The part already generated")
        prev:=acp_chat_relay;acp_chat_relay=voice_test_relay;voice_test_send_count=0
        defer {acp_chat_relay=prev;delete(voice_test_reply_params,runtime.heap_allocator());voice_test_reply_params=""}
        testing.expect_value(t,acp_chat_publish_entry(acp_event_json(saved_reply),f.r.rec),ACP_Chat_Publication_Result.Saved)
        testing.expect_value(t,voice_test_send_count,1)
        params:=acp_event_object(voice_test_reply_params)
        testing.expect_value(t,acp_event_string(params,"reply_to"),"msg_voice")
        testing.expect_value(t,acp_event_string(params,"reply_message_id"),saved_reply.message_id)
        testing.expect_value(t,acp_event_string(params,"body"),saved_reply.body)
        testing.expect(t,strings.contains(voice_test_reply_params,`"voice":{"reply":true,"interrupted":true}`))
        testing.expect(t,!strings.contains(voice_test_reply_params,"The part already generated"))

        kr,_:=t5_keyring();defer vault.keyring_wipe(&kr)
        sealed,_:=bridge_encrypt_vault_text("The part",&kr,context.temp_allocator)
        heard:=acp_event_object(`{"source":"typed"}`)
        heard["interrupted_reply_id"]=json.String(saved_reply.message_id)
        heard["heard_until"]=json.String(sealed)
        next:=acp_event_object("{}");next["voice"]=heard
        testing.expect(t,voice_test_enqueue(t,f,"msg_next","Continue",next))
        if !acp_test_wait(t,&f.f,.Writes,4) do return
        prompt:=voice_test_write(f,3)
        testing.expect(t,strings.contains(prompt,"Your previous reply was interrupted; the user heard up to:") &&
            strings.contains(prompt,"The part") && strings.contains(prompt,"Voice reply mode") && strings.contains(prompt,"Continue"))
        testing.expect(t,!strings.contains(prompt,sealed))
        next_turn:=strings.clone(f.r.chat.d.turn_id,context.temp_allocator)
        if !testing.expect(t,next_turn!="" && next_turn!=first_turn) do return
        old:=bridge_agent_turn_cancel_result({type=contracts.AGENT_TURN_CANCEL_EXPECTED_COMMAND,
            agent_instance_id=f.r.instance,launch_epoch=f.r.epoch,expected_turn_id=first_turn,command_id="cmd_old_turn",reason="barge_in"})
        defer delete(old)
        testing.expect(t,strings.contains(old,`"cause":"stale_turn"`),old)
        testing.expect_value(t,sn_count_writes(f,"session/cancel"),1)
        active:=bridge_agent_turn_cancel_result({type=contracts.AGENT_TURN_CANCEL_EXPECTED_COMMAND,
            agent_instance_id=f.r.instance,launch_epoch=f.r.epoch,expected_turn_id=next_turn,command_id="cmd_next_turn",reason="barge_in"})
        defer delete(active)
        testing.expect(t,strings.contains(active,`"status":"succeeded"`),active)
        if !acp_test_wait(t,&f.f,.Writes,5) do return
        testing.expect_value(t,sn_count_writes(f,"session/cancel"),2)
        t4_runtime_reply(t,f,3,`{"stopReason":"cancelled"}`,4)
    })
}

@(test)
voice_acp_only_voice_completion_auto_sends_and_preserves_all_segments :: proc(t: ^testing.T) {
    c4_chat_test(t,proc(t: ^testing.T,f: ^T4_Runtime_Test) {
        testing.expect(t,voice_test_enqueue(t,f,"msg_typed","typed ask",acp_event_object("{}")))
        c4_text(f,t,1,"typed answer")
        t4_runtime_reply(t,f,0,`{"stopReason":"end_turn"}`,2)
        for entry in f.r.chat.d.outbox do testing.expect(t,entry.kind!=ACP_OUTBOX_CHAT_SEND)
        typed_prompt:=voice_test_write(f,0)
        testing.expect(t,strings.contains(typed_prompt,"chat send --to user") && !strings.contains(typed_prompt,"Voice reply mode"))

        meta:=acp_event_object(`{"voice":{"source":"voice_note"}}`)
        testing.expect(t,voice_test_enqueue(t,f,"msg_spoken","voice ask",meta))
        c4_text(f,t,3,"part ")
        testing.expect(t,c4_call(f,"split"))
        t4_runtime_reply(t,f,1,`{"stopReason":"end_turn"}`,4)
        n:=0
        for entry in f.r.chat.d.outbox {
            if entry.kind!=ACP_OUTBOX_CHAT_SEND do continue
            n+=1
            c4_body(t,entry,"part x")
            testing.expect_value(t,entry.stop_reason,"")
        }
        testing.expect_value(t,n,1)
    })
}

@(test)
voice_acp_mixed_send_now_preserves_fifo_and_one_owned_durable_reply :: proc(t: ^testing.T) {
    sn_chat_test(t,proc(t: ^testing.T,f: ^T4_Runtime_Test) {
        testing.expect(t,sn_msg(f,"msg_active","prior work"))
        testing.expect(t,sn_msg(f,"msg_first","first typed request"))
        testing.expect(t,voice_test_enqueue(t,f,"msg_voice","only spoken request",acp_event_object(`{"voice":{"source":"call"}}`)))
        testing.expect(t,sn_msg(f,"msg_last","last typed request"))
        ids:=[]string{"msg_last","msg_voice","msg_first"}
        testing.expect(t,sn_batch(f,"mixed_voice",1,ids))
        if !acp_test_wait(t,&f.f,.Writes,2) do return
        testing.expect_value(t,sn_count_writes(f,"session/cancel"),1)
        t4_runtime_reply(t,f,0,`{"stopReason":"cancelled"}`,1)
        if !acp_test_wait(t,&f.f,.Writes,3) do return
        first:=sn_write(f,2)
        testing.expect(t,strings.contains(first,"first typed request") && !strings.contains(first,"Voice reply mode") && !strings.contains(first,"only spoken request"))

        // A new attempt for the same request cannot rewrite the first
        // member's delivery evidence or cancel it to start the voice turn.
        testing.expect(t,sn_batch(f,"mixed_voice",2,ids))
        testing.expect(t,t4_runtime_call(f,"inbox_tick"))
        testing.expect_value(t,sn_last(f,"msg_first").state,"delivered")
        testing.expect_value(t,sn_last(f,"msg_voice").state,"queued")
        testing.expect_value(t,sn_count_writes(f,"session/cancel"),1)
        c4_text(f,t,2,"typed output one")
        t4_runtime_reply(t,f,2,`{"stopReason":"end_turn"}`,3)

        if !acp_test_wait(t,&f.f,.Writes,4) do return
        spoken:=sn_write(f,3)
        testing.expect(t,strings.contains(spoken,"only spoken request") && strings.contains(spoken,"Voice reply mode") && !strings.contains(spoken,"typed request"))
        c4_text(f,t,4,"only spoken answer")
        t4_runtime_reply(t,f,3,`{"stopReason":"end_turn"}`,5)

        if !acp_test_wait(t,&f.f,.Writes,5) do return
        last:=sn_write(f,4)
        testing.expect(t,strings.contains(last,"last typed request") && !strings.contains(last,"Voice reply mode") && !strings.contains(last,"only spoken request"))
        c4_text(f,t,6,"typed output two")
        t4_runtime_reply(t,f,4,`{"stopReason":"end_turn"}`,7)

        state,_,attempt:=sn_last_batch(f)
        testing.expect_value(t,state,"delivered")
        testing.expect_value(t,attempt,i64(2))
        testing.expect_value(t,sn_count_writes(f,"session/cancel"),1)
        a,b,c:=sn_last(f,"msg_first"),sn_last(f,"msg_voice"),sn_last(f,"msg_last")
        testing.expect(t,a.state=="delivered" && b.state=="delivered" && c.state=="delivered")
        testing.expect(t,a.turn_id!=b.turn_id && b.turn_id!=c.turn_id)
        n:=0
        for entry in f.r.chat.d.outbox {
            if entry.kind!=ACP_OUTBOX_CHAT_SEND do continue
            n+=1
            if testing.expect_value(t,len(entry.input_ids),1) do testing.expect_value(t,entry.input_ids[0],"msg_voice")
            c4_body(t,entry,"only spoken answer")
        }
        testing.expect_value(t,n,1)
    })
}

@(test)
test_acp_voice_note_uses_normal_answer_metadata_and_artifact_context :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	vid: vault.Vault_Id
	vid[0]=42
	key: [32]byte
	key[0]=17
	kr, ok := vault.keyring_from_single_key("owner_fixture",vid,2,key[:])
	if !testing.expect(t,ok) do return
	defer vault.keyring_wipe(&kr)
	body, sealed := vault.seal_string("normal prompt text",&kr,context.temp_allocator)
	if !testing.expect(t,sealed) do return
	row := acp_event_object(`{"message_id":"msg_fixture","direction":"user_to_agent","artifacts":[{"artifact_id":"art_voice","kind":"voice","mime":"audio/ogg"}]}`)
	row["body"]=json.String(body)
	row["metadata"]=acp_event_object("{}")
	typed, typed_ok := acp_chat_input_text(row,&kr)
	if !testing.expect(t,typed_ok && strings.contains(typed,"normal prompt text")) do return
	token, token_ok := vault.seal_string(`{"source":"voice_note","channel":"telegram","language":"hi","duration_s":2}`,&kr,context.temp_allocator)
	if !testing.expect(t,token_ok) do return
	meta:=acp_event_object("{}")
	meta["voice"]=json.String(token)
	row["metadata"]=meta
	spoken: bool
	note, opened := acp_chat_input_text(row,&kr,&spoken)
	testing.expect(t,opened && spoken && strings.contains(note,"Voice reply mode") &&
		strings.contains(note,"answer_metadata: ") && strings.contains(note,`"language":"hi"`) &&
		strings.contains(note,`"duration_s":2`) && strings.contains(note,"art_voice (voice, audio/ogg)") &&
		strings.has_suffix(note,"normal prompt text"))
	row["metadata"]=acp_event_object(`{"voice_note_failure":"no voice profile"}`)
	spoken=false
	fallback, fallback_opened := acp_chat_input_text(row,&kr,&spoken)
	testing.expect(t,fallback_opened && !spoken && strings.contains(fallback,"not transcribed: no voice profile") &&
		strings.contains(fallback,"art_voice (voice, audio/ogg)") && strings.has_suffix(fallback,"normal prompt text"))
}

@(test)
voice_acp_handoff_keeps_the_summary_as_context_not_a_spoken_reply :: proc(t: ^testing.T) {
    kr, _ := t5_keyring()
    defer vault.keyring_wipe(&kr)
    summary := "The user asked to compare the final two estimates."
    sealed, ok := vault.seal_string(summary, &kr, context.temp_allocator)
    if !testing.expect(t, ok) do return
    row := acp_event_object(`{"message_id":"msg_handoff","direction":"agent_to_agent","sender_agent_instance_id":"inst_previous","metadata":{"voice":{"source":"handoff"}}}`)
    row["body"] = json.String(sealed)
    auto_reply: bool
    prompt, opened := acp_chat_input_text(row, &kr, &auto_reply)
    testing.expect(t, opened && !auto_reply && strings.contains(prompt, "live call handoff from inst_previous"))
    testing.expect(t, strings.has_suffix(prompt, summary), "the recipient sees the original sealed summary")
    testing.expect(t, !strings.contains(prompt, "chat send --to inst_previous"), "the handoff is context for the caller, not a reply to the old holder")
}

@(test)
acp_chat_reply_mode_prompt_matches_baseline :: proc(t: ^testing.T) {
    context.allocator=context.temp_allocator
    kr,ready:=t5_keyring()
    defer vault.keyring_wipe(&kr)
    if !testing.expect(t,ready) do return
    body,body_ok:=bridge_encrypt_vault_text("Hello\nagain.",&kr)
    quote,quote_ok:=bridge_encrypt_vault_text("  Earlier message.  ",&kr)
    heard,heard_ok:=bridge_encrypt_vault_text("I said this.",&kr)
    voice_note,note_ok:=bridge_encrypt_vault_text(`{"source":"voice_note","channel":"telegram","duration_s":2,"language":"hi"}`,&kr)
    if !testing.expect(t,body_ok && quote_ok && heard_ok && note_ok) do return

    typed_hint :: "Attachments are fetchable artifact references. Inline images/resources are not supplied in this text prompt.\nReply with "
    user_hint :: typed_hint + "`./bin/ham-ctl chat send --to user --body \"...\"`; your assistant text is not delivered as a message."
    peer_hint :: typed_hint + "`./bin/ham-ctl chat send --to inst_peer --body \"...\"`; your assistant text is not delivered as a message."
    note_hint :: "Voice reply mode: For this voice note, answer once in your normal assistant text, in the user's language. Keep the spoken part short and conversational. Do not read code or long lists aloud. Include necessary details in the same reply so they stay available in Heimdall."
    call_hint :: "Voice reply mode: Answer in your normal assistant text, in the user's language. It is spoken as it streams. Keep it short. Use chat send only for a separate follow-up with code or long detail."
    // These goldens were checked against the old builder. In particular, "typed"
    // voice metadata means typed during a call, not ordinary typed chat.
    cases := [?]struct {
        name, sender, metadata, extra_context, prefix, instruction: string,
        stream_reply: bool,
    }{
        {"typed", "user", "{}", "", "", user_hint, false},
        {"voice note and channel origin", "user",
            `{"voice":{"channel":"telegram","source":"voice_note","duration_s":2.0000000000000000,"language":"hi"}}`,
            "\nchannel: telegram", "", note_hint, true},
        {"call", "user", `{"voice":{"source":"call"}}`, "", "", call_hint, true},
        {"interrupted call", "user",
            `{"voice":{"interrupted_reply_id":"msg_prior","source":"call","heard_until":"I said this."}}`, "",
            "(Your previous reply was interrupted; the user heard up to: \"I said this.\")\n\n", call_hint, true},
        {"typed during a call", "user", `{"voice":{"source":"typed"}}`, "", "", call_hint, true},
        {"channel quote", "user", "{}", "\nchannel: whatsapp\nquoted_message (source text): " +
            `{"message_id":"msg_original","preview":"Earlier message."}`, "", user_hint, false},
        {"peer", "inst_peer", `{"voice":{"source":"call"}}`, "", "", peer_hint, false},
    }
    for c in cases {
        row:=acp_event_object(`{"message_id":"msg_fixture","direction":"user_to_agent","artifact_ids":["art_fixture"]}`)
        row["body"]=json.String(body)
        row["metadata"]=acp_event_object(c.metadata)
        switch c.name {
        case "voice note and channel origin":
            meta:=make(json.Object)
            meta["voice"]=json.String(voice_note)
            row["metadata"]=meta
            row["channel"]=acp_event_object(`{"provider":"telegram","status":"received"}`)
        case "interrupted call":
            meta:=row["metadata"].(json.Object)
            voice:=meta["voice"].(json.Object)
            voice["heard_until"]=json.String(heard)
        case "channel quote":
            row["channel"]=acp_event_object(`{"provider":"whatsapp","status":"received"}`)
            original:=acp_event_object(`{"status":"available","message_id":"msg_original"}`)
            original["sealed_body"]=json.String(quote)
            row["channel_quote"]=original
        case "peer":
            row["direction"]=json.String("agent_to_agent")
            row["sender_agent_instance_id"]=json.String(c.sender)
        }
        stream_reply: bool
        prompt,opened:=acp_chat_input_text(row,&kr,&stream_reply)
        if !testing.expect(t,opened,c.name) do continue
        prefix:=fmt.tprintf("%s[Heimdall message context]\nsender: %s\nmessage_id: msg_fixture%s\nanswer_metadata: ",
            c.prefix,c.sender,c.extra_context)
        suffix:=fmt.tprintf("\nartifact_refs: [art_fixture]\n%s\n[/Heimdall message context]\n\nHello\nagain.",c.instruction)
        if testing.expect(t,len(prompt)>=len(prefix)+len(suffix) && strings.has_prefix(prompt,prefix) &&
            strings.has_suffix(prompt,suffix),fmt.tprintf("%s\nexpected: %q\nactual:   %q",c.name,strings.concatenate({prefix,c.metadata,suffix},context.temp_allocator),prompt)) {
            actual_metadata:=prompt[len(prefix):len(prompt)-len(suffix)]
            testing.expect(t,acp_chat_reply_golden_metadata_equal(actual_metadata,c.metadata),
                fmt.tprintf("%s metadata: expected %q, got %q",c.name,c.metadata,actual_metadata))
        }
        testing.expect_value(t,stream_reply,c.stream_reply)
    }
}

// JSON object iteration order is unspecified. Compare the exact serialized
// bytes of each fixture member, allowing only the member order to vary.
acp_chat_reply_golden_metadata_equal :: proc(actual,expected: string) -> bool {
    if actual==expected do return true
    opening :: `{"voice":{`
    closing :: "}}"
    if !strings.has_prefix(expected,opening) || len(actual)!=len(expected) ||
       !strings.has_prefix(actual,opening) || !strings.has_suffix(actual,closing) {
        return false
    }
    // These fixtures have no commas inside member names or values.
    actual_fields:=strings.split(actual[len(opening):len(actual)-len(closing)],",",context.temp_allocator)
    expected_fields:=strings.split(expected[len(opening):len(expected)-len(closing)],",",context.temp_allocator)
    if len(actual_fields)!=len(expected_fields) do return false
    slice.sort(actual_fields)
    slice.sort(expected_fields)
    for field,i in actual_fields do if field!=expected_fields[i] do return false
    return true
}
