package speech

import "core:strings"
import "core:testing"
import fake "odin_test:lib/speech/testengine"

@(test)
test_webm_recorder_audio_uses_packet_timestamps_and_original_bytes :: proc(t: ^testing.T) {
	clip:=fake.webm()
	format,duration:=audio_info(clip)
	testing.expect_value(t,format,Audio_Format.WebM_Opus)
	testing.expect(t,duration>1.039 && duration<1.041)
	truncated,_:=audio_info(clip[:len(clip)-1])
	testing.expect_value(t,truncated,Audio_Format.Unknown)
	server: fake.Engine
	if !testing.expect(t,fake.start(&server,`{"text":"web note","language":"en"}`)) do return
	defer fake.destroy(&server)
	p:=test_provider(&server,"openai-transcriptions")
	_,_,cap_err:=transcribe(p,clip,{},1.0)
	testing.expect_value(t,string(cap_err),"voice_invalid_audio")
	result,meter,err:=transcribe(p,clip,{detect_language=true})
	fake.stop(&server)
	testing.expect(t,err=="" && result.text=="web note" && meter.stt_seconds>1.039)
	testing.expect(t,strings.contains(server.request,`filename="clip.webm"`) &&
		strings.contains(server.request,"Content-Type: audio/webm") && strings.contains(server.request,string(clip)))
}
