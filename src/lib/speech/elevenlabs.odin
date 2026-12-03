#+feature dynamic-literals
package speech

import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import "core:time"
import httpc "odin_test:lib/httpc"

ELEVEN_AUDIO_LIMIT :: 8 * 1024 * 1024
ELEVEN_FRAME_LIMIT :: 2 * 1024 * 1024
ELEVEN_WIRE_LIMIT :: 16 * 1024 * 1024

@(private)
ELEVEN_PCM_CHUNK_BYTES :: 8 * 1024

@(private)
elevenlabs_speak :: proc(p: Provider, text: string, settings: Settings, format: Synthesis_Format,
                         consume: httpc.Body_Consumer, userdata: rawptr) -> (out: Synthesis, meter: Meter, err: Speech_Error) {
	start := time.tick_now()
	voice := settings.voice if settings.voice != "" else p.config.voice
	if strings.trim_space(voice) == "" do return {}, {}, "voice_missing_voice"
	if cancelled(settings.cancel) do return {}, {}, "voice_cancelled"
	req, reason := provider_request(p, .GET, {"text-to-speech", voice, "stream-input"}, settings.cancel)
	if reason != "" do return {}, {}, reason
	query := make([dynamic]httpc.Query_Param, context.temp_allocator)
	for param in req.query {
		switch param.name {
		case "model_id", "output_format", "auto_mode", "language_code":
			return {}, {}, "voice_duplicate_auth_parameter"
		}
		append(&query, param)
	}
	if p.config.model != "" do append(&query, httpc.Query_Param{"model_id", p.config.model})
	append(&query, httpc.Query_Param{"output_format", "pcm_24000" if format == .PCM else "opus_48000_64"})
	append(&query, httpc.Query_Param{"auto_mode", "true"})
	// ElevenLabs accepts ISO 639-1 here, not a BCP-47 region or script.
	language := stt_language(settings.language, p.config.language)
	if len(language) >= 2 && (len(language) == 2 || language[2] == '-') {
		append(&query, httpc.Query_Param{"language_code", language[:2]})
	}
	raw, ue := httpc.build_url(req.url, req.path, query[:], context.temp_allocator)
	if ue != .None do return {}, {}, "voice_bad_target"
	url: string
	if strings.has_prefix(raw, "https://") { url = strings.concatenate({"wss://", raw[8:]}, context.temp_allocator) }
	else if strings.has_prefix(raw, "http://") { url = strings.concatenate({"ws://", raw[7:]}, context.temp_allocator) }
	else { return {}, {}, "voice_bad_target" }

	timeout := time.Duration(clamp(req.timeout_ms, 1, 600_000)) * time.Millisecond
	remaining :: proc(start: time.Tick, timeout: time.Duration) -> time.Duration { return timeout - time.tick_since(start) }
	dial_ms := min(clamp(req.connect_timeout_ms, 1, 120_000), max(1, int(remaining(start, timeout)/time.Millisecond)))
	socket, dial_err, _ := httpc.websocket_connect(url, "", timeout_ms = dial_ms,
		options = {headers = req.headers, tls_skip_verify = req.tls_skip_verify, tls_ca_pem = req.tls_ca_pem})
	if dial_err != .None do return {}, {}, Speech_Error(httpc.error_string(dial_err))
	defer httpc.websocket_close(&socket)

	// Provider extras are initialization fields (e.g. voice_settings). The
	// adapter, not extras, owns text/lifecycle and credentials.
	init := make(json.Object, context.temp_allocator)
	if p.config.extra_json != "" {
		fields, ok := extra_fields(p.config.extra_json)
		if !ok do return {}, {}, "voice_invalid_extra_fields"
		init = fields
	}
	delete_key(&init, "xi_api_key")
	voice_settings, has := init["voice_settings"].(json.Object)
	if !has do voice_settings = make(json.Object, context.temp_allocator)
	voice_settings["speed"] = json.Float(p.config.speed if p.config.speed > 0 else 1)
	init["voice_settings"] = voice_settings
	init["text"] = json.String(" ")
	send :: proc(socket: ^httpc.WebSocket, payload: json.Object, start: time.Tick, timeout: time.Duration, cancel: ^bool) -> bool {
		if cancelled(cancel) do return false
		data, je := json.marshal(payload, allocator = context.temp_allocator)
		return je == nil && httpc.websocket_send(socket, data, timeout = min(2*time.Second, remaining(start, timeout)))
	}
	input := make(json.Object, context.temp_allocator)
	input["text"] = json.String(strings.concatenate({strings.trim_space(text), " "}, context.temp_allocator))
	input["flush"] = json.Boolean(true)
	end := make(json.Object, context.temp_allocator)
	end["text"] = json.String("")
	if !send(&socket, init, start, timeout, settings.cancel) ||
	   !send(&socket, input, start, timeout, settings.cancel) ||
	   !send(&socket, end, start, timeout, settings.cancel) {
		return {}, {}, "voice_cancelled" if cancelled(settings.cancel) else "voice_elevenlabs_send_failed"
	}

	message := make([dynamic]byte)
	defer delete(message)
	audio := make([dynamic]byte, context.temp_allocator)
	packet: [8192]byte
	received, wire := 0, 0
	pending: Maybe(byte)
	final := false
	deliver :: proc(consume: httpc.Body_Consumer, userdata: rawptr, audio: ^[dynamic]byte, bytes: []byte, format: Synthesis_Format) -> bool {
		if len(bytes) == 0 do return true
		if consume == nil {
			append(audio, ..bytes)
			return true
		}
		if format != .PCM do return consume(userdata, bytes)
		// A single valid provider event can exceed the live bridge's entire
		// PCM queue. Its boundaries are not playback boundaries. Offer
		// sample-aligned chunks so the bridge can apply normal backpressure.
		for i := 0; i < len(bytes); i += ELEVEN_PCM_CHUNK_BYTES {
			if !consume(userdata, bytes[i:min(i+ELEVEN_PCM_CHUNK_BYTES, len(bytes))]) do return false
		}
		return true
	}
	for !final {
		if cancelled(settings.cancel) do return out, meter, "voice_cancelled"
		if remaining(start, timeout) <= 0 do return out, meter, "voice_elevenlabs_timeout"
		n, chunk, ok := httpc.websocket_receive(&socket, packet[:])
		if !ok || chunk.kind == .Close do return out, meter, "voice_elevenlabs_closed"
		if chunk.kind == .Again { time.sleep(5*time.Millisecond); continue }
		if chunk.kind != .Text do continue
		if n > ELEVEN_FRAME_LIMIT - len(message) do return out, meter, "voice_elevenlabs_frame_limit"
		if n > ELEVEN_WIRE_LIMIT - wire do return out, meter, "voice_elevenlabs_wire_limit"
		wire += n
		append(&message, ..packet[:n])
		if chunk.bytes_left != 0 || chunk.continuation do continue
		// Each event may also include character alignments. The call bridge
		// retains its provider-independent, playback-based segment markers.
		event: struct {
			audio: string,
			isFinal, is_final: bool,
			error, message: string,
		}
		if json.unmarshal(message[:], &event, allocator = context.temp_allocator) != nil do return out, meter, "voice_elevenlabs_bad_frame"
		clear(&message)
		if event.error != "" || event.message != "" do return out, meter, "voice_elevenlabs_provider_error"
		final = event.isFinal || event.is_final
		if event.audio == "" do continue
		bytes, decode_err := base64.decode(event.audio, allocator = context.temp_allocator)
		if decode_err != nil do return out, meter, "voice_elevenlabs_bad_audio"
		if len(bytes) == 0 do continue
		if len(bytes) > ELEVEN_AUDIO_LIMIT - received do return out, meter, "voice_elevenlabs_audio_limit"
		if received == 0 {
			out.first_audio_ms = time.duration_milliseconds(time.tick_since(start))
			meter.tts_chars = char_count(text)
		}
		received += len(bytes)
		if format == .PCM {
			if carry, has_carry := pending.?; has_carry {
				pair := [2]byte{carry, bytes[0]}
				if !deliver(consume, userdata, &audio, pair[:], format) do return out, meter, "voice_cancelled"
				pending = nil
				bytes = bytes[1:]
			}
			if len(bytes)%2 != 0 {
				pending = bytes[len(bytes)-1]
				bytes = bytes[:len(bytes)-1]
			}
		}
		if !deliver(consume, userdata, &audio, bytes, format) do return out, meter, "voice_cancelled"
	}
	if received == 0 do return {}, {}, "voice_empty_audio"
	if _, odd := pending.?; odd do return out, meter, "voice_incomplete_pcm_sample"
	out.audio = audio[:]
	if format == .PCM { out.duration_s = f64(received)/48000 }
	else if consume == nil {
		audio_format, seconds := audio_info(out.audio)
		if audio_format != .Ogg_Opus do return {}, {}, "voice_invalid_opus"
		out.duration_s = seconds
	}
	return
}
