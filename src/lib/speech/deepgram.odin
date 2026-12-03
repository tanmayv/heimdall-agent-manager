package speech

import "core:encoding/json"
import "core:strings"
import "core:time"
import httpc "odin_test:lib/httpc"

@(private)
deepgram_write_pcm :: proc(stt: ^Realtime_STT, pcm: []byte) -> bool {
	return httpc.websocket_send(&stt.socket, pcm, binary = true, timeout = 2*time.Second)
}

@(private)
deepgram_result :: proc(stt: ^Realtime_STT) -> (Realtime_Event, bool) {
	body: struct {
		type: string,
		is_final, speech_final: bool,
		channel: struct { alternatives: []struct { transcript: string } },
	}
	if json.unmarshal(stt.buffer[:], &body, allocator = context.temp_allocator) != nil do return {error = "voice_realtime_bad_frame"}, false
	switch body.type {
	case "Error", "error":
		return {error = "voice_realtime_provider_error"}, false
	case "Results":
		text := ""
		if len(body.channel.alternatives) != 0 do text = strings.trim_space(body.channel.alternatives[0].transcript)
		sep := " " if len(stt.final_text) > 0 && text != "" else ""
		final := body.is_final || body.speech_final
		if len(stt.final_text)+len(sep)+len(text) > REALTIME_TRANSCRIPT_LIMIT {
			if final do return {error = "voice_transcript_limit"}, false
			return {}, true
		}
		if final {
			append(&stt.final_text, ..transmute([]byte)sep)
			append(&stt.final_text, ..transmute([]byte)text)
			text, sep = "", ""
		}
		// A provider speech boundary may be mid-turn. Only the browser's
		// speech.end and the resulting clean CloseStream commit the user turn.
		return {text = strings.concatenate({string(stt.final_text[:]), sep, text}, context.temp_allocator), replacement = true}, true
	}
	return {}, true
}
