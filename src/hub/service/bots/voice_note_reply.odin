package bots

import "core:encoding/base64"
import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import content "odin_test:hub/service/content"
import project "odin_test:hub/service/project"
import voice "odin_test:hub/service/voice"
import channelvault "odin_test:lib/channelvault"
import speech "odin_test:lib/speech"
import vault "odin_test:lib/vault"

// Only an ordinary, completed inbound voice note from the selected reply
// origin qualifies. Call metadata and client-supplied objects do not.
voice_reply_input :: proc(repo: ^iface.Content_Repository, reply: domain.Chat_Message, input_id: string) -> string {
	if input_id=="" || reply.direction!="agent_to_user" || reply.message_type!="text" do return ""
	input, found, _ := iface.content_get_message(repo,input_id)
	if !found || input.direction!="user_to_agent" || input.message_type!="text" || input.message_status!="complete" ||
	   input.owner_user_id!=reply.owner_user_id || input.conversation_id!=reply.conversation_id {
		return ""
	}
	fields: struct {voice: string}
	if json.unmarshal_string(input.metadata_json,&fields,allocator=context.temp_allocator)!=nil || len(fields.voice)>1024 do return ""
	_, _, _, parsed := vault.envelope_header(fields.voice)
	return fields.voice if parsed==.Ok else ""
}

Voice_Reply_Audio :: struct {
	sealed: string,
	bytes: []byte,
	duration_s: f64,
}

synthesize_voice_reply :: proc(s: ^Bots_Service, row: domain.Chat_Message, source, channel_name: string) -> (audio: Voice_Reply_Audio) {
	if s==nil || s.canonical_content==nil || source=="" do return
	auth := contracts.Auth_Context{kind=.Internal_User,user_id=string(row.owner_user_id)}
	cmd, bridge_id := prepare_voice_reply(s,auth)
	if bridge_id=="" do return
	authority, auth_err := channel_vault_authority(s,auth.user_id,bridge_id)
	if auth_err.code!=.None do return
	vid, valid := vault.vault_id_from_hex(authority.vault_id)
	text_vid, _, _, parsed := vault.envelope_header(row.body)
	meta_vid, _, _, meta_parsed := vault.envelope_header(source)
	if !valid || parsed!=.Ok || meta_parsed!=.Ok || text_vid!=vid || meta_vid!=vid do return
	cmd.command_id=platform.generate_id(s.ids,"cmd_vnr_")
	cmd.channel,cmd.text_sealed,cmd.input_voice_sealed=channel_name,row.body,source
	wire, enc_err := json.marshal(cmd,allocator=context.temp_allocator)
	if enc_err!=nil || len(wire)>contracts.VOICE_REPLY_MAX_COMMAND_BYTES do return
	raw, received, _ := project.bridge_command_send_runtime_wait(s.canonical_content.bridge_command_sink,
		{bridge_id=bridge_id,command_id=cmd.command_id,body_json=string(wire)},contracts.VOICE_NOTE_TIMEOUT_MS)
	defer delete(raw)
	defer channelvault.wipe(raw)
	if !received || len(raw)>contracts.VOICE_REPLY_MAX_RESULT_BYTES do return
	result: contracts.Speech_Synthesize_Result
	parse_err := json.unmarshal_string(raw,&result,allocator=context.temp_allocator)
	defer channelvault.wipe(result.audio_b64)
	if parse_err!=nil || !result.ok || result.type!="speech_synthesize_result" || result.command_id!=cmd.command_id ||
	   !(result.duration_s>0 && result.duration_s<=contracts.VOICE_REPLY_MAX_SECONDS) {return}
	current, current_err := channel_vault_authority(s,auth.user_id,bridge_id)
	if current_err.code!=.None || current!=authority do return
	limit := contracts.VOICE_REPLY_WHATSAPP_MAX_BYTES if channel_name=="whatsapp" else contracts.VOICE_REPLY_MAX_AUDIO_BYTES
	if !voice_note_envelope_valid(result.audio_sealed,vid,current.vault_epoch,limit) do return
	if channel_name=="web" {
		if result.audio_b64!="" do return
	} else {
		if len(result.audio_b64)>4*((limit+2)/3) do return
		bytes, err := base64.decode(result.audio_b64,allocator=context.temp_allocator)
		format, duration := speech.audio_info(bytes)
		if err!=nil || len(bytes)>limit || format!=.Ogg_Opus || duration!=result.duration_s {
			channelvault.wipe(string(bytes))
			return
		}
		audio.bytes=bytes
	}
	audio.sealed,audio.duration_s=result.audio_sealed,result.duration_s
	return
}

@(private="file")
prepare_voice_reply :: proc(s: ^Bots_Service, auth: contracts.Auth_Context) -> (contracts.Speech_Synthesize_Command,string) {
	context.allocator=context.temp_allocator
	uow, began, _ := iface.unit_of_work_begin(s.uow_factory)
	if !began do return {},""
	defer iface.unit_of_work_rollback(&uow)
	repo := &uow.repos.voice
	if repo.profile==nil || repo.get==nil do return {},""
	p, err := repo.profile(repo.ctx,auth.user_id)
	if err.code!=.None || !p.enabled || p.tts_provider_id=="" do return {},""
	provider, get_err := repo.get(repo.ctx,auth.user_id,p.tts_provider_id)
	if get_err.code!=.None || provider.kind!="tts" || provider.protocol!="openai-speech" do return {},""
	target, resolve_err := voice.resolve(uow.repos,auth,provider.location)
	if resolve_err.code!=.None || voice.needs_reseal(provider,target) do return {},""
	cmd := contracts.Speech_Synthesize_Command{
		type="speech_synthesize",owner_user_id=auth.user_id,provider_id=provider.id,
		config=provider.config,secret_version=provider.secret_version,language=p.language,voice_by_language=p.voice_by_language,
	}
	if provider.location.kind=="app" do cmd.app=contracts.Voice_Test_App{target.run_id,provider.location.service,target.generation}
	return cmd,target.bridge_id
}

// Use the ordinary owner-scoped artifact service, in the caller's transaction.
store_voice_reply_artifact :: proc(s: ^Bots_Service, repo: ^iface.Content_Repository, row: domain.Chat_Message, audio: Voice_Reply_Audio) -> (domain.Artifact,bool) {
	svc := s.canonical_content^
	svc.content=repo
	// The reply was already delivered; its audio copy is counted toward
	// storage.artifacts but never refused, or delivery bookkeeping would retry.
	svc.storage_check={}
	art, saved, _ := content.create_artifact(&svc,{kind=.Internal_User,user_id=string(row.owner_user_id)},{
		name="Voice reply.ogg",kind="voice",mime="audio/ogg",ext="ogg",content=audio.sealed,
		origin_kind="chat_message",origin_ref=row.message_id,
	})
	return art,saved
}
