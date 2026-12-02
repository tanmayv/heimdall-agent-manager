package main

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import c "odin_test:contracts"
import speech "odin_test:lib/speech"
import fake "odin_test:lib/speech/testengine"
import vault "odin_test:lib/vault"

@(test)
test_voice_note_synthesis_filters_caps_selects_voice_and_seals_opus :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	vid: vault.Vault_Id
	vid[0]=42
	key: [32]byte
	key[0]=19
	kr, ok := vault.keyring_from_single_key("owner_fixture",vid,2,key[:])
	if !testing.expect(t,ok) do return
	defer vault.keyring_wipe(&kr)
	f: fake.Engine
	ogg := fake.ogg()
	if !testing.expect(t,fake.start(&f,string(ogg))) do return
	defer fake.destroy(&f)
	text := strings.concatenate({"The answer is ready.\n\n```odin\nMUST_NOT_BE_SPOKEN\n```\n",strings.repeat("More detail. ",150,context.temp_allocator)},context.temp_allocator)
	sealed,_ := vault.seal_string(text,&kr,context.temp_allocator)
	meta,_ := vault.seal_string(`{"source":"voice_note","channel":"web","language":"hi-IN","duration_s":2}`,&kr,context.temp_allocator)
	voices := make(map[string]string,context.temp_allocator)
	voices["hi"]="Hindi voice"
	cmd := c.Speech_Synthesize_Command{type="speech_synthesize",command_id="cmd_fixture",owner_user_id="wrong_owner",
		provider_id="vp_fixture",text_sealed=sealed,input_voice_sealed=meta,language="auto",channel="web",
		voice_by_language=voices,
		config={kind="tts",protocol="openai-speech",base_path="/v1",model="fake-model",voice="default",request_timeout_ms=2000,
			location={kind="bridge",bridge_id=bridge_config.daemon_id,scheme="http",host="127.0.0.1",port=f.port}}}
	denied := bridge_speech_synthesize(cmd,&kr,0)
	testing.expect(t,!denied.ok && denied.error=="vault_unavailable" && denied.audio_sealed=="")
	cmd.owner_user_id="owner_fixture"
	cmd.channel="telegram"
	wrong_channel := bridge_speech_synthesize(cmd,&kr,0)
	testing.expect(t,!wrong_channel.ok && wrong_channel.error=="invalid_reply")
	cmd.channel="web"
	reply := bridge_speech_synthesize(cmd,&kr,0)
	fake.stop(&f)
	plain, opened := vault.open(reply.audio_sealed,&kr,context.temp_allocator)
	testing.expect(t,reply.ok && reply.audio_b64=="" && reply.duration_s>0 && opened==.Ok && plain==string(ogg))
	first := strings.index(f.request,"\r\n\r\n")
	if !testing.expect(t,first>=0) do return
	request: struct {input,voice,response_format: string}
	if !testing.expect(t,json.unmarshal_string(f.request[first+4:],&request,allocator=context.temp_allocator)==nil) do return
	testing.expect(t,strings.has_prefix(request.input,"The answer is ready.") && strings.has_suffix(request.input,speech.DETAILS_TAIL) &&
		len(request.input)<=speech.NOTE_CHAR_LIMIT && !strings.contains(request.input,"MUST_NOT_BE_SPOKEN"))
	testing.expect_value(t,request.voice,"Hindi voice")
	testing.expect_value(t,request.response_format,"opus")
}

@(test)
test_voice_note_synthesis_large_mobile_result_is_not_cached :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	worker := &bridge_dispatch_workers[0]
	old_worker := worker^
	old_outputs, old_bytes := bridge_dispatch_outputs, bridge_dispatch_outbox_bytes
	defer {
		for out in bridge_dispatch_outputs do delete(out.text,runtime.default_allocator())
		delete(bridge_dispatch_outputs)
		worker^=old_worker
		bridge_dispatch_outputs,bridge_dispatch_outbox_bytes=old_outputs,old_bytes
	}
	worker^={current_command_id="cmd_synthesis_fixture",current_generation=1}
	bridge_dispatch_outputs=make([dynamic]Bridge_Dispatch_Output,runtime.default_allocator())
	bridge_dispatch_outbox_bytes=0
	result := strings.concatenate({`{"type":"speech_synthesize_result","audio_b64":"`,
		strings.repeat("A", BRIDGE_DISPATCH_COMMAND_BYTES_LIMIT, context.temp_allocator),`"}`},context.temp_allocator)
	testing.expect(t,bridge_command_worker_capture_send(&worker.sink_conn,result))
	if !testing.expect(t,len(bridge_dispatch_outputs)==1) do return
	testing.expect(t,bridge_dispatch_outputs[0].text==result && bridge_dispatch_outputs[0].sensitive &&
		worker.last_result=="" && !worker.output_failed)
}

@(test)
test_voice_note_synthesis_code_only_speaks_only_public_tail :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	vid: vault.Vault_Id
	vid[0]=53
	key: [32]byte
	key[0]=17
	kr, ok := vault.keyring_from_single_key("owner_fixture",vid,2,key[:])
	if !testing.expect(t,ok) do return
	defer vault.keyring_wipe(&kr)
	f: fake.Engine
	ogg := fake.ogg()
	if !testing.expect(t,fake.start(&f,string(ogg))) do return
	defer fake.destroy(&f)
	sealed,_ := vault.seal_string("```odin\nDO_NOT_READ_IMPLEMENTATION()\n```",&kr,context.temp_allocator)
	meta,_ := vault.seal_string(`{"source":"voice_note","channel":"telegram","language":"en","duration_s":2}`,&kr,context.temp_allocator)
	reply := bridge_speech_synthesize({
		type="speech_synthesize",command_id="cmd_code_only",owner_user_id="owner_fixture",
		provider_id="vp_fixture",text_sealed=sealed,input_voice_sealed=meta,language="auto",channel="telegram",
		config={kind="tts",protocol="openai-speech",base_path="/v1",model="fake-model",voice="default",request_timeout_ms=2000,
			location={kind="bridge",bridge_id=bridge_config.daemon_id,scheme="http",host="127.0.0.1",port=f.port}},
	},&kr,0)
	fake.stop(&f)
	plain, opened := vault.open(reply.audio_sealed,&kr,context.temp_allocator)
	testing.expect(t,reply.ok && reply.audio_b64!="" && opened==.Ok && plain==string(ogg))
	first := strings.index(f.request,"\r\n\r\n")
	if !testing.expect(t,first>=0) do return
	request: struct {input: string}
	if !testing.expect(t,json.unmarshal_string(f.request[first+4:],&request,allocator=context.temp_allocator)==nil) do return
	testing.expect_value(t,request.input,speech.DETAILS_TAIL)
}
