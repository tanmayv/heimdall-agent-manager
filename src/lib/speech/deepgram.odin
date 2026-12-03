package speech

import "core:encoding/json"
import "core:strings"
import "core:time"
import httpc "odin_test:lib/httpc"

DEEPGRAM_TRANSCRIPT_LIMIT :: 4096

// Browser voice PCM is 24 kHz. WhisperLiveKit accepts only 16 kHz mono
// linear16. Average over each 1.5-sample output window and keep the
// incomplete input group across frames to avoid dropping chunk edges.
@(private)
deepgram_resample :: proc(stt: ^Realtime_STT, pcm: []byte) -> []byte {
	out := make([]byte, (stt.pcm_count+len(pcm)/2)/3*4, context.temp_allocator)
	at := 0
	for i := 0; i < len(pcm); i += 2 {
		stt.pcm_tail[stt.pcm_count] = i16(le16(pcm[i:]))
		stt.pcm_count += 1
		if stt.pcm_count != 3 do continue
		a, b, c := i32(stt.pcm_tail[0]), i32(stt.pcm_tail[1]), i32(stt.pcm_tail[2])
		left, right := u16((2*a+b)/3), u16((b+2*c)/3)
		out[at], out[at+1], out[at+2], out[at+3] = byte(left), byte(left>>8), byte(right), byte(right>>8)
		at += 4
		stt.pcm_count = 0
	}
	return out
}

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
		if len(stt.final_text)+len(sep)+len(text) > DEEPGRAM_TRANSCRIPT_LIMIT {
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

@(private)
deepgram_test_clip :: proc(p: Provider, wav: []byte) -> (Transcription, Meter, Speech_Error) {
	// test_clip has already validated RIFF lengths and audio duration.
	// Settings converts both the built-in sample and recordings to this format.
	format, duration := audio_info(wav)
	if format != .WAV do return {}, {}, "voice_invalid_audio"
	pcm: []byte
	for off := 12; off < len(wav); {
		size := int(le32(wav[off+4:]))
		data := wav[off+8:off+8+size]
		switch string(wav[off:off+4]) {
		case "fmt ":
			if le16(data[2:]) != 1 || le32(data[4:]) != 16000 || le16(data[14:]) != 16 do return {}, {}, "voice_invalid_audio"
		case "data":
			pcm = data
		}
		off += 8+size+size%2
	}
	stt: Realtime_STT
	if err := realtime_open(&stt, p, {}); err != "" do return {}, {}, err
	defer realtime_close(&stt)
	start := time.tick_now()
	budget := time.Duration(clamp(p.config.request_timeout_ms, 1, 600_000))*time.Millisecond
	for off := 0; off < len(pcm); off += 3200 {
		if time.tick_since(start) >= budget do return {}, {}, "voice_realtime_timeout"
		if !deepgram_write_pcm(&stt, pcm[off:min(off+3200, len(pcm))]) do return {}, {}, "voice_realtime_write_failed"
		for _ in 0..<8 {
			event, more := realtime_poll(&stt)
			if event.error != "" do return {}, {}, event.error
			if !more do break
		}
	}
	if !realtime_commit(&stt) do return {}, {}, "voice_realtime_commit_failed"
	for time.tick_since(start) < budget {
		event, more := realtime_poll(&stt)
		if event.error != "" do return {}, {}, event.error
		if event.final do return {text = event.text}, {stt_seconds = duration}, ""
		if !more do time.sleep(5*time.Millisecond)
	}
	return {}, {}, "voice_realtime_timeout"
}
