package main

import "core:strings"
import "core:encoding/json"
import "core:sync"
import "core:testing"
import c "odin_test:contracts"
import fake "odin_test:lib/speech/testengine"
import vault "odin_test:lib/vault"

@(test)
test_speech_transcribe_opens_owned_artifact_and_seals_result :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	f: fake.Engine
	if !testing.expect(t,fake.start(&f,`{"text":"नमस्ते", "language":"hi"}`)) do return
	defer fake.destroy(&f)
	vid: vault.Vault_Id
	vid[0]=42
	key: [32]byte
	key[0]=19
	kr, ok := vault.keyring_from_single_key("owner_fixture",vid,2,key[:])
	if !testing.expect(t,ok) do return
	defer vault.keyring_wipe(&kr)
	audio := fake.wav(2)
	sealed, seal_ok := vault.seal(audio,&kr,context.temp_allocator)
	if !testing.expect(t,seal_ok) do return
	cmd := c.Speech_Transcribe_Command{type="speech_transcribe",command_id="cmd_fixture",owner_user_id="wrong_owner",
		provider_id="vp_fixture",artifact_id="art_fixture",artifact_sealed=sealed,language_hint="auto",channel="telegram",
		config={kind="stt",protocol="openai-transcriptions",base_path="/v1",model="fake-model",request_timeout_ms=2000,
			location={kind="bridge",bridge_id=bridge_config.daemon_id,scheme="http",host="127.0.0.1",port=f.port}}}
	denied := bridge_speech_transcribe(cmd,&kr,0)
	testing.expect(t,!denied.ok && denied.error=="vault_unavailable" && denied.transcript_sealed=="")
	cmd.owner_user_id="owner_fixture"
	r := bridge_speech_transcribe(cmd,&kr,0)
	fake.stop(&f)
	testing.expect(t,r.ok && r.type=="speech_transcribe_result" && r.command_id==cmd.command_id)
	testing.expect(t,strings.has_prefix(r.transcript_sealed,"vault:v2:") && !strings.contains(r.transcript_sealed,"नमस्ते"))
	raw, meta_opened := vault.open(r.metadata_sealed,&kr,context.temp_allocator)
	meta: c.Voice_Note_Metadata
	testing.expect(t,meta_opened==.Ok && json.unmarshal_string(raw,&meta,allocator=context.temp_allocator)==nil &&
		meta.language=="hi" && meta.duration_s==2 && meta.source=="voice_note" && meta.channel=="telegram")
	wire,_:=json.marshal(r,allocator=context.temp_allocator)
	testing.expect(t,!strings.contains(string(wire),"duration_s") && !strings.contains(string(wire),"language") &&
		!strings.contains(string(wire),"telegram"))
	txt, opened := vault.open(r.transcript_sealed,&kr,context.temp_allocator)
	testing.expect(t,opened==.Ok && txt=="नमस्ते")
	testing.expect(t,strings.contains(f.request,"/v1/audio/transcriptions") &&
		strings.contains(f.request,`name="response_format"`) && strings.contains(f.request,"verbose_json"))
}

@(test)
test_speech_transcribe_seals_specific_channel_failure_with_caption :: proc(t: ^testing.T) {
	vid: vault.Vault_Id
	vid[0]=43
	key: [32]byte
	key[0]=20
	kr, ok := vault.keyring_from_single_key("owner_fixture",vid,2,key[:])
	if !testing.expect(t,ok) do return
	defer vault.keyring_wipe(&kr)
	fallback,_ := vault.seal_string("A caption\n\nnot transcribed: transcription failed",&kr,context.temp_allocator)
	for err_code in ([]string{"unsupported_audio","queue_unavailable"}) {
		audio := transmute([]byte)string("unsupported fixture")
		if err_code=="queue_unavailable" do audio=fake.wav(1)
		token,_ := vault.seal(audio,&kr,context.temp_allocator)
		cmd := c.Speech_Transcribe_Command{owner_user_id="owner_fixture",channel="whatsapp",provider_id="vp_fixture",
			artifact_id="art_fixture",artifact_sealed=token,fallback_sealed=fallback}
		r := bridge_speech_transcribe(cmd,&kr,1) // Expired queue budget, no clock waiting or engine.
		body, opened := vault.open(r.fallback_sealed,&kr,context.temp_allocator)
		testing.expect(t,!r.ok)
		testing.expect_value(t,r.error,err_code)
		testing.expect(t,opened==.Ok,"the response must include an owner-sealed fallback")
		testing.expect_value(t,body,strings.concatenate({"A caption\n\nnot transcribed: ",c.voice_note_failure_reason(err_code)},context.temp_allocator))
	}
}
