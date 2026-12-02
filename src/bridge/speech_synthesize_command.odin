package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import c "odin_test:contracts"
import channelvault "odin_test:lib/channelvault"
import speech "odin_test:lib/speech"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

bridge_speech_synthesize :: proc(cmd: c.Speech_Synthesize_Command, kr: ^vault.Vault_Keyring, deadline: i64) -> (r: c.Speech_Synthesize_Result) {
	r.type, r.command_id = "speech_synthesize_result", cmd.command_id
	if kr==nil || vault.keyring_user_id(kr)!=cmd.owner_user_id {
		r.error="vault_unavailable"
		return
	}
	if !c.voice_note_channel_valid(cmd.channel) || !c.voice_token_valid(cmd.provider_id,128) ||
	   len(cmd.input_voice_sealed)>1024 || len(cmd.text_sealed)>c.VOICE_REPLY_MAX_COMMAND_BYTES {
		r.error="invalid_reply"
		return
	}
	meta, meta_open := vault.open(cmd.input_voice_sealed,kr,context.temp_allocator)
	defer channelvault.wipe(meta)
	input: c.Voice_Note_Metadata
	if meta_open!=.Ok || len(meta)>c.VOICE_NOTE_MAX_METADATA_BYTES ||
	   json.unmarshal_string(meta,&input,allocator=context.temp_allocator)!=nil ||
	   input.source!="voice_note" || input.channel!=cmd.channel ||
	   !(input.duration_s>0 && input.duration_s<=c.VOICE_NOTE_MAX_SECONDS) ||
	   !c.voice_field_clean(input.language,32) {
		r.error="invalid_reply"
		return
	}
	plain, text_open := vault.open(cmd.text_sealed,kr,context.temp_allocator)
	defer channelvault.wipe(plain)
	if text_open!=.Ok || len(plain)>c.ACP_ASSISTANT_MAX_BYTES || !utf8.valid_string(plain) || strings.trim_space(plain)=="" {
		r.error="invalid_reply"
		return
	}
	text := speech.speakable(plain,note=true)
	// For an entirely omitted reply, speakable can return the static public
	// fallback. Only the other, caller-owned filtered strings may be wiped.
	defer if text!=speech.DETAILS_TAIL do channelvault.wipe(text)
	if text=="" {
		r.error="invalid_reply"
		return
	}
	end := deadline
	if end<=0 do end=time.to_unix_nanoseconds(time.now())+i64(c.VOICE_NOTE_TIMEOUT_MS)*i64(time.Millisecond)
	left := proc(end: i64) -> time.Duration {
		return time.Duration(end-time.to_unix_nanoseconds(time.now()))-250*time.Millisecond
	}
	if err:=speech.queue_acquire(&bridge_speech_queue,.Voice_Note,timeout=min(60*time.Second,left(end))); err!="" {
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
	if reason!="" || cmd.config.kind!="tts" {
		r.error="provider_unavailable"
		return
	}
	p.url=url
	remaining := int(left(end)/time.Millisecond)
	if remaining<=0 {
		r.error="queue_unavailable"
		return
	}
	p.config.request_timeout_ms=clamp(p.config.request_timeout_ms,1,remaining)
	language := speech.stt_language(cmd.language,"auto")
	if language=="" do language=input.language
	voice := speech.language_voice(cmd.voice_by_language,language,p.config.voice)
	out, _, err := speech.speak(p,text,{voice=voice},.Opus)
	defer channelvault.wipe(string(out.audio))
	limit := c.VOICE_REPLY_WHATSAPP_MAX_BYTES if cmd.channel=="whatsapp" else c.VOICE_REPLY_MAX_AUDIO_BYTES
	if err!="" || len(out.audio)==0 || len(out.audio)>limit || !(out.duration_s>0 && out.duration_s<=c.VOICE_REPLY_MAX_SECONDS) {
		r.error="synthesis_failed"
		return
	}
	sealed, sealed_ok := vault.seal(out.audio,kr,context.temp_allocator)
	if !sealed_ok {
		r.error="vault_unavailable"
		return
	}
	if cmd.channel!="web" {
		encoded, enc_err := base64.encode(out.audio,allocator=context.temp_allocator)
		if enc_err!=nil {
			r.error="synthesis_failed"
			return
		}
		r.audio_b64=encoded
	}
	r.audio_sealed,r.duration_s,r.ok=sealed,out.duration_s,true
	return
}

bridge_hub_handle_speech_synthesize :: proc(conn: ^ws.Connection, text: string) {
	cmd: c.Speech_Synthesize_Command
	if json.unmarshal_string(text,&cmd,allocator=context.temp_allocator)!=nil || cmd.command_id=="" do return
	kr, unlocked := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	result := bridge_speech_synthesize(cmd,&kr if unlocked else nil,bridge_command_worker_deadline_ns(conn))
	defer channelvault.wipe(result.audio_b64)
	wire, err := json.marshal(result,allocator=context.temp_allocator)
	defer channelvault.wipe(string(wire))
	if err==nil && conn!=nil do _=bridge_hub_send(conn,string(wire))
}
