package bots

import "core:encoding/json"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import platform "odin_test:hub/platform"
import channel "odin_test:hub/service/channel"
import content "odin_test:hub/service/content"
import project "odin_test:hub/service/project"
import fake "odin_test:lib/speech/testengine"
import vault "odin_test:lib/vault"

Voice_Note_Intake_Fixture :: struct {
	t: ^testing.T,
	v: ^Vault_Roundtrip,
	cid, instance: string,
	audio: []byte,
	calls: int,
	failure_code: string,
}

voice_note_fixture_wait :: proc(ctx: rawptr, cmd: project.Runtime_Command, timeout: int) -> (string,bool,d.Domain_Error) {
	f := (^Voice_Note_Intake_Fixture)(ctx)
	f.calls+=1
	t := f.t
	r := &f.v.fixture.repos.content
	rows, read_err := iface.content_list_messages(r,f.cid,"alice",10,"")
	inbox, inbox_err := iface.content_list_agent_inbox_messages(r,f.cid,"alice",f.instance,true,true,false,false,10,"",true,true)
	testing.expect(t,read_err.code==.None && len(rows)==1 && rows[0].message_status=="transcribing")
	testing.expect(t,inbox_err.code==.None && len(inbox)==0,"no other inbox read can consume a held recording")
	inbound: c.Speech_Transcribe_Command
	testing.expect(t,json.unmarshal_string(cmd.body_json,&inbound,allocator=context.temp_allocator)==nil)
	testing.expect(t,inbound.type=="speech_transcribe" && inbound.owner_user_id=="alice" && inbound.provider_id=="vp_test" &&
		cmd.bridge_id=="b" && timeout==c.VOICE_NOTE_TIMEOUT_MS)
	media, exists, _ := iface.content_get_artifact(r,inbound.artifact_id)
	testing.expect(t,exists && media.content==inbound.artifact_sealed && strings.has_prefix(inbound.artifact_sealed,"vault:v2:"))
	audio, opened := vault.open(inbound.artifact_sealed,&f.v.kr,context.temp_allocator)
	testing.expect(t,opened==.Ok && audio==string(f.audio))
	res := c.Speech_Transcribe_Result{type="speech_transcribe_result",command_id=cmd.command_id,
		ok=f.failure_code=="",error=f.failure_code}
	if res.ok {
		res.transcript_sealed,_=vault.seal_string("test voice transcript",&f.v.kr,context.temp_allocator)
		meta,_:=json.marshal(c.Voice_Note_Metadata{"voice_note",inbound.channel,"hi",2},allocator=context.temp_allocator)
		res.metadata_sealed,_=vault.seal(meta,&f.v.kr,context.temp_allocator)
	} else if reason:=c.voice_note_failure_reason(f.failure_code); reason!=c.VOICE_NOTE_GENERIC_FAILURE {
		plain, opened := vault.open(inbound.fallback_sealed,&f.v.kr,context.temp_allocator)
		testing.expect(t,opened==.Ok && plain=="A caption\n\nnot transcribed: transcription failed")
		res.fallback_sealed,_=vault.seal_string(channel_media_body("A caption",strings.concatenate({"not transcribed: ",reason},context.temp_allocator)),&f.v.kr,context.temp_allocator)
	}
	raw, err := json.marshal(res)
	return string(raw),err==nil,{}
}

voice_note_fixture_media :: proc(ctx: rawptr, ref: string, cap: i64, allocator := context.allocator) -> (channel.Fetched_Media,channel.Channel_Error) {
	f := (^Voice_Note_Intake_Fixture)(ctx)
	if ref!="voice-fixture" do return {},{kind=.Media_Unavailable}
	if i64(len(f.audio))>cap do return {},{kind=.Media_Too_Large}
	bytes := make([]byte,len(f.audio),allocator)
	copy(bytes,f.audio)
	return {bytes=bytes,mime=strings.clone("audio/wav",allocator)},{}
}

@(test)
test_voice_note_telegram_uses_normal_inbox_and_preserves_audio :: proc(t: ^testing.T) {
	test_voice_note_channel_case(t,"telegram",true,"")
}

@(test)
test_voice_note_whatsapp_uses_normal_inbox_and_preserves_audio :: proc(t: ^testing.T) {
	test_voice_note_channel_case(t,"whatsapp",true,"")
}

@(test)
test_voice_note_web_uses_normal_hold_and_success :: proc(t: ^testing.T) {
	test_voice_note_channel_case(t,"web",true,"")
}

@(test)
test_voice_note_channel_fallback_keeps_original_recording :: proc(t: ^testing.T) {
	test_voice_note_channel_case(t,"telegram",true,"transcription_failed")
	test_voice_note_channel_case(t,"telegram",true,"unsupported_audio")
	test_voice_note_channel_case(t,"whatsapp",true,"queue_unavailable")
	test_voice_note_channel_case(t,"whatsapp",false,"")
}

test_voice_note_channel_case :: proc(t: ^testing.T, provider: string, profile: bool, failure_code: string) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Vault_Roundtrip
	if !testing.expect(t,roundtrip_boot(t,&f)) do return
	defer activation_fixture_close(&f.fixture)
	defer vault.keyring_wipe(&f.kr)
	af := &f.fixture
	s := &af.pair.service
	svc: content.Content_Service
	wa: Canonical_WA_Fake
	adapter: channel.Channel_Adapter
	clock: platform.Clock
	if provider=="whatsapp" {
		wa={now="2026-11-18T12:15:20Z",entitled=true}
		canonical_wa_setup(&f,&wa,&adapter,&svc,&clock)
	} else {
		svc={content=&af.repos.content,agents=&af.repos.agents,uow_factory=&af.pair.uow,clock=&af.pair.clock,ids=&af.ids}
	}
	af.repos.voice=sqlite.new_voice_repository(&af.pair.conn)
	af.repos.bridges=af.placement.bridge_repo
	if profile {
		uow, began, begin_err := iface.unit_of_work_begin(&af.pair.uow)
		if !testing.expect(t,began,begin_err.message) do return
		defer if uow.ctx!=nil do iface.unit_of_work_rollback(&uow)
		r := &uow.repos.voice
		err := r.put(r.ctx,{id="vp_test",owner_user_id="alice",kind="stt",protocol="openai-transcriptions",
			location={kind="bridge",bridge_id="b",scheme="http",host="127.0.0.1",port=1}},true)
		if !testing.expect(t,err.code==.None,err.message) do return
		err=r.profile_put(r.ctx,"alice",{enabled=true,stt_provider_id="vp_test",language="auto"})
		if !testing.expect(t,err.code==.None,err.message) do return
		committed, commit_err := iface.unit_of_work_commit(&uow)
		uow.ctx=nil
		if !testing.expect(t,committed,commit_err.message) do return
	}
	state, activation_err := set_web_activation(s,"alice",true,0)
	if !testing.expect(t,activation_err.code==.None,activation_err.message) do return
	if provider!="web" && !make_conversion_binding(t,af,"voice_binding",provider,1) do return
	fx := Voice_Note_Intake_Fixture{t=t,v=&f,cid=state.conversation_id,instance=state.agent_instance_id,audio=fake.wav(2),failure_code=failure_code}
	svc.bridge_command_sink={ctx=&fx,send_runtime_command_wait=voice_note_fixture_wait}
	if provider=="web" {
		fx.audio=fake.webm()
		auth := c.Auth_Context{kind=.Internal_User,user_id="alice"}
		token,_ := vault.seal(fx.audio,&f.kr,context.temp_allocator)
		art,stored,art_err := content.create_artifact(&svc,auth,{kind="voice",name="Recording",mime="audio/webm",content=token})
		if !testing.expect(t,stored,art_err.message) do return
		caption,_ := vault.seal_string("web caption",&f.kr,context.temp_allocator)
		raw,_ := json.marshal([]string{art.artifact_id},allocator=context.temp_allocator)
		input := content.Message_Input{body=caption,artifact_ids_json=string(raw)}
		uow, began, begin_err := iface.unit_of_work_begin(&af.pair.uow)
		if !testing.expect(t,began,begin_err.message) do return
		note := prepare_web_voice_note(s,uow.repos,auth,input)
		iface.unit_of_work_rollback(&uow)
		if !testing.expect(t,note.artifact_id==art.artifact_id && note.fallback=="") do return
		m, made, save_err := content.persist_user_message(&svc,auth,state.conversation_id,input,"msg_voice_web",state.generation)
		if !testing.expect(t,made,save_err.message) do return
		final, won, finish_err := finish_web_voice_note(s,&svc,m,note)
		if !testing.expect(t,won,finish_err.message) do return
		_ = deliver_canonical_message(s,&svc,auth,final,state.generation)
	} else {
		e := channel.Inbound{kind=.Media,chat_is_private=true,update_key="telegram:1:41",
			external_chat_id="fake-recipient",external_message_id="77",external_user_id="fake-sender",provider_time=CONVERSION_AT}
		if provider=="whatsapp" {
			e=canonical_wa_text("whatsapp:pn:voice","2026-11-18T12:15:19Z","")
			e.kind=.Media
			adapter.ctx=&fx
			adapter.media_fetch=voice_note_fixture_media
		} else {
			s.adapter.ctx=&fx
			s.adapter.media_fetch=voice_note_fixture_media
		}
		e.text="A caption"
		e.media={kind=.Voice,file_ref="voice-fixture",size=i64(len(fx.audio)),mime="audio/wav"}
		result, err := accept_canonical_channel_text(s,&svc,provider,e)
		if !testing.expect(t,result.disposition==.Handled && result.message_id!="" && err.code==.None,err.message) do return
		replay, replay_err := accept_canonical_channel_text(s,&svc,provider,e)
		testing.expect(t,replay.message_id==result.message_id && replay_err.code==.None)
	}
	testing.expect_value(t,fx.calls,1 if profile else 0)
	rows, list_err := iface.content_list_agent_inbox_messages(&af.repos.content,state.conversation_id,"alice",state.agent_instance_id,true,true,false,false,10,"",true,true)
	if !testing.expect(t,list_err.code==.None && len(rows)==1,list_err.message) do return
	m := rows[0]
	body, opened := vault.open(m.body,&f.kr,context.temp_allocator)
	testing.expect(t,opened==.Ok)
	testing.expect_value(t,m.message_type,"text")
	testing.expect_value(t,m.message_status,"complete")
	if profile && failure_code=="" {
		testing.expect_value(t,body,"test voice transcript")
		stored: struct {voice: string}
		if !testing.expect(t,json.unmarshal_string(m.metadata_json,&stored)==nil &&
		  strings.has_prefix(stored.voice,"vault:v2:") && !strings.contains(m.metadata_json,"voice_note") &&
		  !strings.contains(m.metadata_json,"duration_s") &&
		  !strings.contains(m.metadata_json,"language"),"SQLite stores only the opaque voice envelope") {return}
		raw, result := vault.open(stored.voice,&f.kr,context.temp_allocator)
		fields: c.Voice_Note_Metadata
		testing.expect(t,result==.Ok && json.unmarshal_string(raw,&fields)==nil &&
			fields.source=="voice_note" && fields.channel==provider && fields.language=="hi" && fields.duration_s==2)
	} else {
		reason := c.voice_note_failure_reason(failure_code) if profile else "no voice profile"
		testing.expect_value(t,body,channel_media_body("A caption",strings.concatenate({"not transcribed: ",reason},context.temp_allocator)))
		testing.expect_value(t,m.metadata_json,"{}")
	}
	ids: []string
	if !testing.expect(t,json.unmarshal_string(m.artifact_ids_json,&ids)==nil && len(ids)==1) do return
	art, found, _ := iface.content_get_artifact(&af.repos.content,ids[0])
	if !testing.expect(t,found && art.kind=="voice") do return
	audio, audio_err := vault.open(art.content,&f.kr,context.temp_allocator)
	testing.expect(t,audio_err==.Ok && audio==string(fx.audio))
}

@(test)
test_voice_note_hourly_limit_is_owner_scoped_and_expires :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Activation_Fixture
	activation_fixture_open(t,&f,true)
	defer activation_fixture_close(&f)
	r := &f.repos.content
	_, stored, art_err := iface.content_save_artifact(r,{artifact_id="art_rate",owner_user_id="alice",kind="audio",content="synthetic"})
	if !testing.expect(t,stored,art_err.message) do return
	now :: "2026-11-17T12:01:00Z"
	for i in 0..<30 {
		id := platform.generate_id(&f.ids,"msg_rate_")
		_, made, err := iface.content_save_message(r,{message_id=id,owner_user_id="alice",conversation_id="chat_legacy",
			direction="user_to_agent",body="synthetic",artifact_ids_json=`["art_rate"]`,created_at=now})
		if !testing.expect(t,made,err.message) do return
		if i==28 do testing.expect(t,voice_note_rate_allowed(r,"alice",now),"the thirtieth note is still admitted")
	}
	testing.expect(t,!voice_note_rate_allowed(r,"alice",now),"the thirty-first note cannot spend an STT slot")
	testing.expect(t,voice_note_rate_allowed(r,"bob",now),"another owner's notes do not spend an STT slot")
	testing.expect(t,voice_note_rate_allowed(r,"alice","2026-11-17T13:01:01Z"),"old notes expire from the rate window")
}

@(test)
test_voice_note_recovery_finalizes_only_the_expired_hold :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Vault_Roundtrip
	if !testing.expect(t,roundtrip_boot(t,&f)) do return
	defer activation_fixture_close(&f.fixture)
	defer vault.keyring_wipe(&f.kr)
	af := &f.fixture
	s := &af.pair.service
	state, err := set_web_activation(s,"alice",true,0)
	if !testing.expect(t,err.code==.None,err.message) do return
	svc := content.Content_Service{content=&af.repos.content,agents=&af.repos.agents,uow_factory=&af.pair.uow,clock=&af.pair.clock,ids=&af.ids}
	s.canonical_content=&svc
	auth := c.Auth_Context{kind=.Internal_User,user_id="alice"}
	sealed, _ := vault.seal_string("not transcribed: transcription failed",&f.kr,context.temp_allocator)
	m, made, save_err := content.persist_user_message(&svc,auth,state.conversation_id,{body=sealed},"msg_held_recent",state.generation)
	if !testing.expect(t,made,save_err.message) do return
	m.message_id,m.created_at="msg_held_expired","2026-11-16T12:00:00Z"
	_, old_made, old_err := iface.content_save_message(svc.content,m)
	if !testing.expect(t,old_made,old_err.message) do return
	testing.expect_value(t,svc.content.set_transcription_generation(svc.content.ctx,m.message_id,state.generation).code,d.Error_Code.None)
	recover_expired_voice_notes(s)
	recover_expired_voice_notes(s)
	old, old_found, _ := iface.content_get_message(svc.content,m.message_id)
	fresh, fresh_found, _ := iface.content_get_message(svc.content,"msg_held_recent")
	testing.expect(t,old_found && old.message_status=="complete" && old.body==sealed)
	testing.expect(t,fresh_found && fresh.message_status=="transcribing")
	_, won, _, _ := content.finalize_transcribing_user_message(&svc,m,"late result","{}")
	testing.expect(t,!won,"late completion cannot overwrite or redeliver the recovered fallback")
}

@(test)
test_voice_note_expiry_does_not_start_or_notify_replacement_generation :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Vault_Roundtrip
	if !testing.expect(t,roundtrip_boot(t,&f)) do return
	defer activation_fixture_close(&f.fixture)
	defer vault.keyring_wipe(&f.kr)
	af := &f.fixture
	s := &af.pair.service
	now := "2026-11-17T12:01:00Z"
	clock := platform.Clock{ctx=&now,now=proc(ctx: rawptr) -> string {return (^string)(ctx)^}}
	s.clock=&clock
	state, err := set_web_activation(s,"alice",true,0)
	if !testing.expect(t,err.code==.None,err.message) do return
	svc := content.Content_Service{content=&af.repos.content,agents=&af.repos.agents,uow_factory=&af.pair.uow,clock=&clock,ids=&af.ids}
	s.canonical_content=&svc
	auth := c.Auth_Context{kind=.Internal_User,user_id="alice"}
	sealed,_ := vault.seal_string("not transcribed: transcription failed",&f.kr,context.temp_allocator)
	m, made, save_err := content.persist_user_message(&svc,auth,state.conversation_id,{body=sealed},"msg_revoked_hold",state.generation)
	if !testing.expect(t,made,save_err.message) do return
	off, off_err := set_web_activation(s,"alice",false,state.generation)
	if !testing.expect(t,off_err.code==.None,off_err.message) do return
	replacement, on_err := set_web_activation(s,"alice",true,off.generation)
	if !testing.expect(t,on_err.code==.None && replacement.generation!=state.generation &&
	   replacement.conversation_id==state.conversation_id && replacement.agent_instance_id==state.agent_instance_id,on_err.message) {return}
	starts_or_notices: int
	sink := project.Bridge_Command_Sink{ctx=&starts_or_notices,send_runtime_command=proc(ctx: rawptr, cmd: project.Runtime_Command) -> (bool,d.Domain_Error) {
		if strings.contains(cmd.body_json,"start_agent") || strings.contains(cmd.body_json,"notify_agent_message") do (^int)(ctx)^+=1
		return true,{}
	}}
	af.agent.bridge_command_sink=sink
	svc.bridge_command_sink=sink
	before, lookup, _ := iface.agent_get_instance(svc.agents,state.agent_instance_id)
	if !testing.expect(t,lookup) do return
	now="2026-11-17T12:03:00Z"
	recover_expired_voice_notes(s)
	recover_expired_voice_notes(s)
	curr, exists, _ := iface.content_get_message(svc.content,m.message_id)
	after, found, _ := iface.agent_get_instance(svc.agents,state.agent_instance_id)
	inbox, inbox_err := iface.content_list_agent_inbox_messages(svc.content,state.conversation_id,"alice",state.agent_instance_id,true,true,false,false,10,"",true,true)
	testing.expect(t,exists && curr.message_status=="transcription_cancelled" && curr.body==sealed)
	testing.expect(t,found && after.run_count==before.run_count && starts_or_notices==0)
	testing.expect(t,inbox_err.code==.None && len(inbox)==0,"replacement activation cannot fetch the revoked hold")
}
