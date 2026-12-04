package bots

import "core:encoding/json"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import content "odin_test:hub/service/content"
import project "odin_test:hub/service/project"
import voice "odin_test:hub/service/voice"
import vault "odin_test:lib/vault"

Voice_Note_Job :: struct {
	owner, bridge_id, channel: string,
	command: contracts.Speech_Transcribe_Command,
}

prepare_voice_note :: proc(s: ^Bots_Service, auth: contracts.Auth_Context, channel: string) -> (Voice_Note_Job, string) {
	uow, began, _ := iface.unit_of_work_begin(s.uow_factory)
	if !began do return {},"voice profile unavailable"
	defer iface.unit_of_work_rollback(&uow)
	return prepare_voice_note_with_repos(uow.repos,auth,channel)
}

prepare_voice_note_with_repos :: proc(repos: ^iface.Repositories, auth: contracts.Auth_Context, channel: string) -> (Voice_Note_Job,string) {
	repo := &repos.voice
	if repo.profile==nil || repo.get==nil do return {},"no voice profile"
	p, err := repo.profile(repo.ctx,auth.user_id)
	if err.code==.Not_Found do return {},"no voice profile"
	if err.code!=.None do return {},"voice profile unavailable"
	if !p.enabled do return {},"no voice profile"
	if p.stt_provider_id=="" do return {},"no STT provider"
	provider, lookup_err := repo.get(repo.ctx,auth.user_id,p.stt_provider_id)
	if lookup_err.code!=.None || provider.kind!="stt" || !contracts.voice_batch_stt_protocol(provider.protocol) do return {},"STT provider unavailable"
	target, resolve_err := voice.resolve(repos,auth,provider.location)
	if resolve_err.code!=.None || voice.needs_reseal(provider,target) do return {},"STT provider unavailable"
	cmd := contracts.Speech_Transcribe_Command{
		type="speech_transcribe",owner_user_id=auth.user_id,provider_id=provider.id,
		config=provider.config,secret_version=provider.secret_version,language_hint=p.language,
	}
	if provider.location.kind=="app" do cmd.app=contracts.Voice_Test_App{target.run_id,provider.location.service,target.generation}
	return {auth.user_id,target.bridge_id,channel,cmd},""
}

voice_note_transcribe :: proc(s: ^Bots_Service, svc: ^content.Content_Service, job: Voice_Note_Job, artifact_id: string, fallback_sealed: string = "") -> (body, metadata, reason: string) {
	reason=contracts.VOICE_NOTE_GENERIC_FAILURE
	auth := contracts.Auth_Context{kind=.Internal_User,user_id=job.owner}
	art, found, err := content.get_artifact(svc,auth,artifact_id)
	defer domain.artifact_destroy(&art)
	if !found || err.code!=.None || art.deleted_at!="" || (art.kind!="voice" && art.kind!="audio") ||
	   len(art.content)>contracts.BOT_CHANNEL_ARTIFACT_MAX_TOKEN {return}
	vid, _, _, header := vault.envelope_header(art.content)
	if header!=.Ok do return
	authority, authority_err := channel_vault_authority(s,job.owner,job.bridge_id)
	if authority_err.code!=.None do return
	expected_vid, valid_vid := vault.vault_id_from_hex(authority.vault_id)
	if !valid_vid || vid!=expected_vid do return
	cmd := job.command
	cmd.artifact_id,cmd.artifact_sealed=artifact_id,art.content
	cmd.channel,cmd.fallback_sealed=job.channel,fallback_sealed
	cmd.command_id=platform.generate_id(s.ids,"cmd_vn_")
	wire, enc_err := json.marshal(cmd,allocator=context.temp_allocator)
	if enc_err!=nil || len(wire)>contracts.VOICE_NOTE_MAX_COMMAND_BYTES do return
	reply, received, _ := project.bridge_command_send_runtime_wait(svc.bridge_command_sink,
		{bridge_id=job.bridge_id,command_id=cmd.command_id,body_json=string(wire)},contracts.VOICE_NOTE_TIMEOUT_MS)
	defer delete(reply)
	if !received do return
	result: contracts.Speech_Transcribe_Result
	if json.unmarshal_string(reply,&result,allocator=context.temp_allocator)!=nil ||
	   result.type!="speech_transcribe_result" || result.command_id!=cmd.command_id {return}
	current, current_err := channel_vault_authority(s,job.owner,job.bridge_id)
	if current_err.code!=.None || current!=authority do return
	if !result.ok {
		reason=contracts.voice_note_failure_reason(result.error)
		if fallback_sealed!="" && reason!=contracts.VOICE_NOTE_GENERIC_FAILURE &&
		   voice_note_envelope_valid(result.fallback_sealed,expected_vid,current.vault_epoch,contracts.BOT_CHANNEL_VAULT_MAX_PLAINTEXT) {
			body=result.fallback_sealed
		}
		return
	}
	if !voice_note_envelope_valid(result.transcript_sealed,expected_vid,current.vault_epoch,contracts.VOICE_NOTE_MAX_TRANSCRIPT_BYTES) ||
	   !voice_note_envelope_valid(result.metadata_sealed,expected_vid,current.vault_epoch,contracts.VOICE_NOTE_MAX_METADATA_BYTES) {return}
	meta, meta_err := json.marshal(struct {voice: string}{result.metadata_sealed},allocator=context.temp_allocator)
	if meta_err!=nil do return
	return result.transcript_sealed,string(meta),""
}

voice_note_envelope_valid :: proc(token: string, vid: vault.Vault_Id, epoch: u32, limit: int) -> bool {
	if len(token)>domain.vault_armored_max_bytes(limit) do return false
	out_id, out_epoch, cipher, parsed := vault.envelope_parse(token,context.temp_allocator)
	defer delete(cipher,context.temp_allocator)
	return parsed==.Ok && out_id==vid && out_epoch==epoch && len(cipher)>vault.HEADER_BYTES && len(cipher)<=limit+vault.HEADER_BYTES
}

voice_note_rate_allowed :: proc(repo: ^iface.Content_Repository, owner: domain.User_ID, now: string) -> bool {
	if repo.count_recent_voice_notes==nil do return false
	ms, ok := platform.rfc3339_to_unix_ms(now)
	if !ok do return false
	cutoff := platform.format_rfc3339_utc(time.Time{_nsec=(ms-3_600_000)*1_000_000})
	n, err := repo.count_recent_voice_notes(repo.ctx,owner,cutoff)
	return err.code==.None && n<30
}

// If the Hub stops between durable intake and completion, release the stored
// sealed fallback once the original caller's maximum budget has elapsed.
recover_expired_voice_notes :: proc(s: ^Bots_Service) {
	svc := s.canonical_content
	if svc==nil || svc.content==nil || svc.content.list_expired_transcribing==nil do return
	now, valid := platform.rfc3339_to_unix_ms(platform.clock_now(s.clock))
	if !valid do return
	cutoff := platform.format_rfc3339_utc(time.Time{_nsec=(now-contracts.VOICE_NOTE_TIMEOUT_MS-15_000)*1_000_000})
	rows, err := svc.content.list_expired_transcribing(svc.content.ctx,cutoff,8)
	if err.code!=.None do return
	for pending in rows {
		m, won, generation, _ := content.finalize_transcribing_user_message(svc,pending,"","")
		if !won do continue
		owner := string(m.owner_user_id)
		publish_canonical_channel_change(s,m,"message_created")
		if m.message_status!="complete" do continue
		auth := contracts.Auth_Context{kind=.Internal_User,user_id=owner}
		_ = deliver_canonical_message(s,svc,auth,m,generation)
	}
}
