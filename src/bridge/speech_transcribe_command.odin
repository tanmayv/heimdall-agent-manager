package main

import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import c "odin_test:contracts"
import channelvault "odin_test:lib/channelvault"
import speech "odin_test:lib/speech"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

bridge_speech_transcribe :: proc(cmd: c.Speech_Transcribe_Command, kr: ^vault.Vault_Keyring, deadline: i64) -> c.Speech_Transcribe_Result {
	result := bridge_speech_transcribe_attempt(cmd,kr,deadline)
	if !result.ok && kr!=nil && vault.keyring_user_id(kr)==cmd.owner_user_id {
		result.fallback_sealed=bridge_voice_note_failure_body(cmd,kr,result.error)
	}
	return result
}

@(private="file")
bridge_speech_transcribe_attempt :: proc(cmd: c.Speech_Transcribe_Command, kr: ^vault.Vault_Keyring, deadline: i64) -> (r: c.Speech_Transcribe_Result) {
	r.type, r.command_id = "speech_transcribe_result", cmd.command_id
	if kr==nil || vault.keyring_user_id(kr)!=cmd.owner_user_id {
		r.error="vault_unavailable"
		return
	}
	if !c.voice_note_channel_valid(cmd.channel) || !c.voice_token_valid(cmd.provider_id,128) || !strings.has_prefix(cmd.artifact_id,"art_") ||
	   !c.voice_token_valid(cmd.artifact_id,128) || len(cmd.artifact_sealed)>c.BOT_CHANNEL_ARTIFACT_MAX_TOKEN {
		r.error="invalid_audio"
		return
	}
	audio, opened := vault.open(cmd.artifact_sealed,kr,context.temp_allocator)
	defer channelvault.wipe(audio)
	if opened!=.Ok || len(audio)==0 {
		r.error="invalid_audio"
		return
	}
	if len(audio)>c.ARTIFACT_MAX_CONTENT_BYTES {
		r.error="too_large"
		return
	}
	format, duration := speech.audio_info(transmute([]byte)audio)
	if format==.Unknown {
		r.error="unsupported_audio"
		return
	}
	if duration>c.VOICE_NOTE_MAX_SECONDS {
		r.error="too_long"
		return
	}
	deadline := deadline
	if deadline<=0 do deadline=time.to_unix_nanoseconds(time.now())+i64(time.Duration(c.VOICE_NOTE_TIMEOUT_MS)*time.Millisecond)
	left :: proc(end: i64) -> time.Duration {
		return time.Duration(end-time.to_unix_nanoseconds(time.now()))-250*time.Millisecond
	}
	if queue_err:=speech.queue_acquire(&bridge_speech_queue,.Voice_Note,timeout=min(60*time.Second,left(deadline))); queue_err!="" {
		r.error="queue_unavailable"
		return
	}
	defer speech.queue_release(&bridge_speech_queue)
	p := speech.Provider{config=cmd.config}
	if cmd.secret_version!="" {
		secret, ok := bridge_voice_load_secrets(cmd.provider_id,cmd.secret_version)
		if !ok {
			r.error="provider_unavailable"
			return
		}
		p.secrets=secret
	}
	url, reason := bridge_voice_test_target({provider_id=cmd.provider_id,config=cmd.config,app=cmd.app})
	if reason!="" || cmd.config.kind!="stt" {
		r.error="provider_unavailable"
		return
	}
	p.url=url
	remaining := int(left(deadline)/time.Millisecond)
	if remaining<=0 {
		r.error="queue_unavailable"
		return
	}
	p.config.request_timeout_ms=clamp(p.config.request_timeout_ms,1,remaining)
	transcript, _, err := speech.transcribe(p,transmute([]byte)audio,{language=cmd.language_hint,detect_language=true},c.VOICE_NOTE_MAX_SECONDS)
	defer channelvault.wipe(transcript.text)
	text := strings.trim_space(transcript.text)
	if err!="" || text=="" || !utf8.valid_string(text) || len(text)>c.VOICE_NOTE_MAX_TRANSCRIPT_BYTES {
		r.error="transcription_failed"
		return
	}
	sealed, ok := vault.seal_string(text,kr,context.temp_allocator)
	if !ok {
		r.error="vault_unavailable"
		return
	}
	language := speech.stt_language(cmd.language_hint,p.config.language)
	if language=="" && c.voice_field_clean(transcript.language,32) do language=transcript.language
	meta, meta_err := json.marshal(c.Voice_Note_Metadata{"voice_note",cmd.channel,language,duration},allocator=context.temp_allocator)
	if meta_err!=nil || len(meta)>c.VOICE_NOTE_MAX_METADATA_BYTES {
		r.error="transcription_failed"
		return
	}
	metadata, meta_ok := vault.seal(meta,kr,context.temp_allocator)
	defer channelvault.wipe(string(meta))
	if !meta_ok {
		r.error="vault_unavailable"
		return
	}
	r.transcript_sealed,r.metadata_sealed,r.ok=sealed,metadata,true
	return
}

bridge_hub_handle_speech_transcribe :: proc(conn: ^ws.Connection, text: string) {
	cmd: c.Speech_Transcribe_Command
	if json.unmarshal_string(text,&cmd,allocator=context.temp_allocator)!=nil || cmd.command_id=="" do return
	kr, unlocked := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	result := bridge_speech_transcribe(cmd,&kr if unlocked else nil,bridge_command_worker_deadline_ns(conn))
	wire, err := json.marshal(result,allocator=context.temp_allocator)
	if err==nil && conn!=nil do _=bridge_hub_send(conn,string(wire))
}

// Failure notes are not supplied by the engine. Replace only the known
// fallback suffix on an already-sealed, owner-scoped channel caption.
bridge_voice_note_failure_body :: proc(cmd: c.Speech_Transcribe_Command, kr: ^vault.Vault_Keyring, code: string) -> string {
	reason := c.voice_note_failure_reason(code)
	if reason==c.VOICE_NOTE_GENERIC_FAILURE || (cmd.channel!="telegram" && cmd.channel!="whatsapp") ||
	   cmd.fallback_sealed=="" || len(cmd.fallback_sealed)>c.BOT_CHANNEL_VAULT_MAX_TOKEN {return ""}
	old, opened := vault.open(cmd.fallback_sealed,kr,context.temp_allocator)
	defer channelvault.wipe(old)
	suffix :: "not transcribed: "+c.VOICE_NOTE_GENERIC_FAILURE
	if opened!=.Ok || !utf8.valid_string(old) || !strings.has_suffix(old,suffix) do return ""
	prefix := old[:len(old)-len(suffix)]
	if prefix!="" && !strings.has_suffix(prefix,"\n\n") do return ""
	text := strings.concatenate({prefix,"not transcribed: ",reason},context.temp_allocator)
	defer channelvault.wipe(text)
	if len(text)>c.BOT_CHANNEL_VAULT_MAX_PLAINTEXT do return ""
	sealed,_ := vault.seal_string(text,kr,context.temp_allocator)
	return sealed
}
