#+feature dynamic-literals
package speech

import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import "core:time"
import httpc "odin_test:lib/httpc"

Realtime_STT :: struct {
	socket: httpc.WebSocket,
	buffer: [dynamic]byte,
	connected: bool,
}

realtime_open :: proc(stt: ^Realtime_STT, p: Provider, settings: Settings) -> Speech_Error {
	if stt.connected || p.config.protocol != "openai-realtime-transcription" do return "voice_unsupported_protocol"
	persistent := context.allocator
	context.allocator = context.temp_allocator
	req, err := provider_request(p, .GET, {"realtime"}, settings.cancel)
	if err != "" do return err
	query := make([dynamic]httpc.Query_Param, context.temp_allocator)
	append(&query, ..req.query)
	append(&query, httpc.Query_Param{"intent", "transcription"})
	if p.config.model != "" do append(&query, httpc.Query_Param{"model", p.config.model})
	url, url_err := httpc.build_url(req.url, req.path, query[:], context.temp_allocator)
	if url_err != .None do return "voice_bad_target"
	scheme, suffix: string
	if strings.has_prefix(url, "https://") {
		scheme, suffix = "wss://", url[8:]
	} else if strings.has_prefix(url, "http://") {
		scheme, suffix = "ws://", url[7:]
	} else { return "voice_bad_target" }
	url = strings.concatenate({scheme, suffix}, context.temp_allocator)
	socket, dial_err, _ := httpc.websocket_connect(url, "",
		timeout_ms = clamp(req.connect_timeout_ms, 1, 30_000),
		options = {headers = req.headers, tls_skip_verify = req.tls_skip_verify, tls_ca_pem = req.tls_ca_pem})
	if dial_err != .None do return Speech_Error(httpc.error_string(dial_err))
	stt.socket, stt.connected = socket, true
	stt.buffer = make([dynamic]byte, persistent)
	language := stt_language(settings.language, p.config.language)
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
realtime_send :: proc(stt: ^Realtime_STT, payload: json.Object) -> bool {
	bytes, err := json.marshal(payload, allocator = context.temp_allocator)
	return err == nil && httpc.websocket_send(&stt.socket, bytes, timeout = 2*time.Second)
}

realtime_write :: proc(stt: ^Realtime_STT, pcm: []byte) -> bool {
	if !stt.connected || len(pcm) == 0 || len(pcm)%2 != 0 do return false
	context.allocator = context.temp_allocator
	audio := base64.encode(pcm, allocator = context.temp_allocator)
	return realtime_send(stt, json.Object{"type" = json.String("input_audio_buffer.append"), "audio" = json.String(audio)})
}

realtime_commit :: proc(stt: ^Realtime_STT) -> bool {
	context.allocator = context.temp_allocator
	return stt.connected && realtime_send(stt, json.Object{"type" = json.String("input_audio_buffer.commit")})
}

Realtime_Event :: struct {
	text: string,
	final: bool,
	error: Speech_Error,
}

realtime_poll :: proc(stt: ^Realtime_STT) -> (event: Realtime_Event, more: bool) {
	if !stt.connected do return {}, false
	buf: [4096]byte
	n, chunk, ok := httpc.websocket_receive(&stt.socket, buf[:])
	if !ok || chunk.kind == .Close do return {error = "voice_realtime_closed"}, false
	if chunk.kind == .Again do return {}, false
	if chunk.kind != .Text do return {}, true
	if n > 256*1024-len(stt.buffer) do return {error = "voice_realtime_frame_limit"}, false
	append(&stt.buffer, ..buf[:n])
	if chunk.bytes_left != 0 || chunk.continuation do return {}, true
	defer clear(&stt.buffer)
	body: struct{ type, delta, transcript: string }
	if json.unmarshal(stt.buffer[:], &body, allocator = context.temp_allocator) != nil do return {error = "voice_realtime_bad_frame"}, false
	switch body.type {
	case "conversation.item.input_audio_transcription.delta": return {text = body.delta}, true
	case "conversation.item.input_audio_transcription.completed": return {text = body.transcript, final = true}, true
	case "error", "conversation.item.input_audio_transcription.failed": return {error = "voice_realtime_provider_error"}, false
	}
	return {}, true
}

realtime_close :: proc(stt: ^Realtime_STT) {
	if !stt.connected do return
	httpc.websocket_close(&stt.socket)
	delete(stt.buffer)
	stt^ = {}
}
