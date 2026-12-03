#+feature dynamic-literals
package speech

import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import "core:time"
import c "odin_test:contracts"
import httpc "odin_test:lib/httpc"

Realtime_STT :: struct {
	socket: httpc.WebSocket,
	buffer: [dynamic]byte,
	connected, deepgram, ending: bool,
	elevenlabs: bool,
	scribe: ElevenLabs_Realtime,
	final_text: [dynamic]byte,
	pcm_tail: [3]i16,
	pcm_count: int,
}

realtime_open :: proc(stt: ^Realtime_STT, p: Provider, settings: Settings) -> Speech_Error {
	if stt.connected || !c.voice_realtime_stt_protocol(p.config.protocol) do return "voice_unsupported_protocol"
	persistent := context.allocator
	context.allocator = context.temp_allocator
	if p.config.protocol == c.VOICE_STT_ELEVENLABS_REALTIME do return elevenlabs_realtime_open(stt, p, settings, persistent)
	deepgram := p.config.protocol == c.VOICE_STT_DEEPGRAM
	suffix := "listen" if deepgram else "realtime"
	req, err := provider_request(p, .GET, {suffix}, settings.cancel)
	if err != "" do return err
	query := make([dynamic]httpc.Query_Param, context.temp_allocator)
	append(&query, ..req.query)
	language := stt_language(settings.language, p.config.language)
	if deepgram {
		append(&query, ..[]httpc.Query_Param{{"encoding", "linear16"}, {"sample_rate", "16000"},
			{"channels", "1"}, {"interim_results", "true"}, {"endpointing", "false"}})
		if language != "" do append(&query, httpc.Query_Param{"language", language})
	} else {
		append(&query, httpc.Query_Param{"intent", "transcription"})
	}
	if p.config.model != "" do append(&query, httpc.Query_Param{"model", p.config.model})
	socket, dial_err := realtime_dial(req, query[:])
	if dial_err != "" do return dial_err
	stt.socket, stt.connected, stt.deepgram = socket, true, deepgram
	stt.buffer = make([dynamic]byte, persistent)
	if deepgram {
		stt.final_text = make([dynamic]byte, persistent)
		return ""
	}
	transcription := json.Object{"model" = json.String(p.config.model)}
	if language != "" do transcription["language"] = json.String(language)
	// Client VAD owns turn boundaries. The engine must not commit them itself.
	session := json.Object{
		"type" = json.String("transcription"),
		"audio" = json.Object{"input" = json.Object{
			"format" = json.Object{"type" = json.String("audio/pcm"), "rate" = json.Integer(24000)},
			"transcription" = transcription,
			"turn_detection" = json.Null{},
		}},
	}
	if !realtime_send(stt, json.Object{"type" = json.String("session.update"), "session" = session}) {
		realtime_close(stt)
		return "voice_realtime_send_failed"
	}
	return ""
}

@(private)
realtime_dial :: proc(req: httpc.Request, query: []httpc.Query_Param) -> (httpc.WebSocket, Speech_Error) {
	url, url_err := httpc.build_url(req.url, req.path, query, context.temp_allocator)
	if url_err != .None do return {}, "voice_bad_target"
	scheme, suffix: string
	if strings.has_prefix(url, "https://") {
		scheme, suffix = "wss://", url[8:]
	} else if strings.has_prefix(url, "http://") {
		scheme, suffix = "ws://", url[7:]
	} else { return {}, "voice_bad_target" }
	url = strings.concatenate({scheme, suffix}, context.temp_allocator)
	socket, dial_err, _ := httpc.websocket_connect(url, "",
		timeout_ms = clamp(req.connect_timeout_ms, 1, 30_000),
		options = {headers = req.headers, tls_skip_verify = req.tls_skip_verify, tls_ca_pem = req.tls_ca_pem})
	if dial_err != .None do return {}, Speech_Error(httpc.error_string(dial_err))
	return socket, ""
}

@(private)
realtime_send :: proc(stt: ^Realtime_STT, payload: json.Object) -> bool {
	bytes, err := json.marshal(payload, allocator = context.temp_allocator)
	return err == nil && httpc.websocket_send(&stt.socket, bytes, timeout = 2*time.Second)
}

realtime_write :: proc(stt: ^Realtime_STT, pcm: []byte) -> bool {
	if !stt.connected || stt.ending || len(pcm) == 0 || len(pcm)%2 != 0 do return false
	context.allocator = context.temp_allocator
	if stt.deepgram || stt.elevenlabs {
		data := realtime_resample_16k(stt, pcm)
		return len(data) == 0 || realtime_write_linear16(stt, data)
	}
	audio := base64.encode(pcm, allocator = context.temp_allocator)
	return realtime_send(stt, json.Object{"type" = json.String("input_audio_buffer.append"), "audio" = json.String(audio)})
}

realtime_commit :: proc(stt: ^Realtime_STT) -> bool {
	context.allocator = context.temp_allocator
	if stt.deepgram || stt.elevenlabs {
		if !stt.connected || stt.ending do return false
		// Flush a final incomplete group with its last sample, not silence.
		if stt.pcm_count != 0 {
			pad: [4]byte
			last := u16(stt.pcm_tail[stt.pcm_count-1])
			pad = {byte(last), byte(last>>8), byte(last), byte(last>>8)}
			if !realtime_write(stt, pad[:(3-stt.pcm_count)*2]) do return false
		}
		if stt.elevenlabs {
			stt.ending = elevenlabs_finish_turn(stt)
			return stt.ending
		}
		stt.ending = realtime_send(stt, json.Object{"type" = json.String("CloseStream")})
		return stt.ending
	}
	return stt.connected && realtime_send(stt, json.Object{"type" = json.String("input_audio_buffer.commit")})
}

Realtime_Event :: struct {
	text: string,
	final, replacement: bool,
	error: Speech_Error,
}

realtime_poll :: proc(stt: ^Realtime_STT, received_text: ^bool = nil) -> (event: Realtime_Event, more: bool) {
	if !stt.connected do return {}, false
	if stt.elevenlabs && cancelled(stt.scribe.cancel) {
		realtime_close(stt)
		return {error = "voice_elevenlabs_cancelled"}, false
	}
	buf: [4096]byte
	n, chunk, ok := httpc.websocket_receive(&stt.socket, buf[:])
	if !ok || chunk.kind == .Close {
		// Only a completed CloseStream may submit. Never dispatch a finalized
		// prefix on an abnormal close, even if earlier segments were valid.
		if ok && stt.deepgram && stt.ending && (n == 0 || n >= 2 && buf[0] == 3 && buf[1] == 232) {
			return {text = strings.clone(string(stt.final_text[:]), context.temp_allocator), final = true}, false
		}
		return {error = "voice_realtime_closed"}, false
	}
	if chunk.kind == .Again {
		if stt.elevenlabs && !elevenlabs_keepalive(stt, time.tick_since(stt.scribe.last_write)) {
			return {error = "voice_elevenlabs_keepalive_failed"}, false
		}
		return {}, false
	}
	if chunk.kind != .Text do return {}, true
	if received_text != nil && n > 0 do received_text^ = true
	if n > 256*1024-len(stt.buffer) do return {error = "voice_realtime_frame_limit"}, false
	append(&stt.buffer, ..buf[:n])
	if chunk.bytes_left != 0 || chunk.continuation do return {}, true
	defer clear(&stt.buffer)
	if stt.deepgram do return deepgram_result(stt)
	if stt.elevenlabs do return elevenlabs_realtime_result(stt)
	body: struct{ type, delta, transcript: string }
	if json.unmarshal(stt.buffer[:], &body, allocator = context.temp_allocator) != nil do return {error = "voice_realtime_bad_frame"}, false
	switch body.type {
	case "conversation.item.input_audio_transcription.delta": return {text = body.delta}, true
	case "conversation.item.input_audio_transcription.completed": return {text = body.transcript, final = true}, true
	case "error", "conversation.item.input_audio_transcription.failed": return {error = "voice_realtime_provider_error"}, false
	}
	return {}, true
}

// These engines use one socket per browser utterance.
realtime_close_after_turn :: proc(stt: ^Realtime_STT) -> bool {
	return stt.deepgram || stt.elevenlabs
}

@(private)
realtime_write_linear16 :: proc(stt: ^Realtime_STT, pcm: []byte) -> bool {
	if stt.elevenlabs do return elevenlabs_write_pcm(stt, pcm)
	return deepgram_write_pcm(stt, pcm)
}

realtime_close :: proc(stt: ^Realtime_STT) {
	if !stt.connected do return
	httpc.websocket_close(&stt.socket)
	delete(stt.buffer)
	delete(stt.final_text)
	stt^ = {}
}
