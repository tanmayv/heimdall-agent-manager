#+feature dynamic-literals
package speech

import "core:encoding/base64"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:time"
import c "odin_test:contracts"
import httpc "odin_test:lib/httpc"

ELEVENLABS_SAMPLE_RATE :: 16000
ELEVENLABS_KEEPALIVE :: 5*time.Second
ELEVENLABS_CHUNK_BYTES :: ELEVENLABS_SAMPLE_RATE*2/10
ELEVENLABS_STARTUP_BYTES :: 2*ELEVENLABS_SAMPLE_RATE*2
ELEVENLABS_SEGMENT_BYTES :: 24*ELEVENLABS_SAMPLE_RATE*2

ElevenLabs_Realtime :: struct {
	cancel: ^bool,
	last_write: time.Tick,
	segment_bytes, pending_commits: int,
	input_bytes: int,
}

@(private)
elevenlabs_realtime_open :: proc(stt: ^Realtime_STT, p: Provider, settings: Settings, persistent: mem.Allocator) -> Speech_Error {
	// https://elevenlabs.io/docs/api-reference/speech-to-text/v-1-speech-to-text-realtime
	if cancelled(settings.cancel) do return "voice_elevenlabs_cancelled"
	if p.config.auth_style != "header" || !strings.equal_fold(p.config.auth_name, "xi-api-key") || p.secrets.api_key == "" {
		return "voice_credentials_missing"
	}
	req, err := provider_request(p, .GET, {"speech-to-text", "realtime"}, settings.cancel)
	if err != "" do return err
	model := p.config.model if p.config.model != "" else c.VOICE_ELEVENLABS_REALTIME_MODEL
	query := make([dynamic]httpc.Query_Param, context.temp_allocator)
	append(&query, ..[]httpc.Query_Param{{"model_id", model}, {"audio_format", "pcm_16000"}, {"commit_strategy", "manual"}})
	language := stt_language(settings.language, p.config.language)
	if dash := strings.index_byte(language, '-'); dash >= 0 do language = language[:dash]
	if len(language) == 2 || len(language) == 3 {
		append(&query, httpc.Query_Param{"language_code", strings.to_lower(language, context.temp_allocator)})
	}
	socket, dial_err := realtime_dial(req, query[:])
	if dial_err != "" do return dial_err
	if cancelled(settings.cancel) {
		httpc.websocket_close(&socket)
		return "voice_elevenlabs_cancelled"
	}
	stt.socket, stt.connected, stt.elevenlabs = socket, true, true
	stt.buffer = make([dynamic]byte, persistent)
	stt.final_text = make([dynamic]byte, persistent)
	stt.scribe = {cancel = settings.cancel, last_write = time.tick_now()}
	return ""
}

@(private)
elevenlabs_send_audio :: proc(stt: ^Realtime_STT, pcm: []byte, commit: bool) -> bool {
	if cancelled(stt.scribe.cancel) do return false
	context.allocator = context.temp_allocator
	audio := base64.encode(pcm, allocator = context.temp_allocator)
	ok := realtime_send(stt, json.Object{
		"message_type" = json.String("input_audio_chunk"), "audio_base_64" = json.String(audio),
		"sample_rate" = json.Integer(ELEVENLABS_SAMPLE_RATE), "commit" = json.Boolean(commit),
	})
	if ok do stt.scribe.last_write = time.tick_now()
	return ok
}

@(private)
elevenlabs_commit_segment :: proc(stt: ^Realtime_STT) -> bool {
	if !elevenlabs_send_audio(stt, nil, true) do return false
	stt.scribe.segment_bytes = 0
	stt.scribe.pending_commits += 1
	return true
}

@(private)
elevenlabs_finish_turn :: proc(stt: ^Realtime_STT) -> bool {
	// Scribe starts processing after two seconds of input. Give short turns
	// the initial buffer it needs instead of waiting for silence in real time.
	if stt.scribe.input_bytes > 0 && stt.scribe.input_bytes < ELEVENLABS_STARTUP_BYTES {
		silence: [ELEVENLABS_CHUNK_BYTES]byte
		for stt.scribe.input_bytes < ELEVENLABS_STARTUP_BYTES {
			n := min(len(silence), ELEVENLABS_STARTUP_BYTES-stt.scribe.input_bytes)
			if !elevenlabs_write_pcm(stt, silence[:n]) do return false
		}
	}
	return elevenlabs_commit_segment(stt)
}

@(private)
elevenlabs_write_pcm :: proc(stt: ^Realtime_STT, pcm: []byte) -> bool {
	// Manual mode still auto-commits after ~36 s of buffered audio. Stay
	// below that limit by requesting intermediate commits our client can
	// count. A delayed segment acknowledgement cannot end the browser turn.
	// https://elevenlabs.io/docs/eleven-api/guides/how-to/speech-to-text/realtime/transcripts-and-commit-strategies
	for off := 0; off < len(pcm); {
		if stt.scribe.segment_bytes == ELEVENLABS_SEGMENT_BYTES && !elevenlabs_commit_segment(stt) do return false
		n := min(ELEVENLABS_CHUNK_BYTES, ELEVENLABS_SEGMENT_BYTES-stt.scribe.segment_bytes, len(pcm)-off)
		if !elevenlabs_send_audio(stt, pcm[off:off+n], false) do return false
		stt.scribe.segment_bytes += n
		stt.scribe.input_bytes += n
		off += n
	}
	return true
}

@(private)
elevenlabs_keepalive :: proc(stt: ^Realtime_STT, idle: time.Duration) -> bool {
	if stt.ending || idle < ELEVENLABS_KEEPALIVE do return true
	// The provider closes after 15 s without client messages. It expects
	// audio, not the server-side keepalive_interval_ms option or WS pings.
	silence: [ELEVENLABS_CHUNK_BYTES]byte
	return elevenlabs_write_pcm(stt, silence[:])
}

@(private)
elevenlabs_realtime_result :: proc(stt: ^Realtime_STT) -> (Realtime_Event, bool) {
	// https://elevenlabs.io/docs/eleven-api/guides/how-to/speech-to-text/realtime/event-reference
	body: struct {message_type: string, text: json.Value}
	if json.unmarshal(stt.buffer[:], &body, allocator = context.temp_allocator) != nil {
		return {error = "voice_elevenlabs_bad_frame"}, false
	}
	switch body.message_type {
	case "partial_transcript", "committed_transcript":
		raw, ok := body.text.(json.String)
		if !ok do return {error = "voice_elevenlabs_bad_frame"}, false
		text := strings.trim_space(string(raw))
		sep := " " if len(stt.final_text) > 0 && text != "" else ""
		if len(stt.final_text)+len(sep)+len(text) > REALTIME_TRANSCRIPT_LIMIT {
			if body.message_type == "committed_transcript" do return {error = "voice_transcript_limit"}, false
			return {}, true
		}
		if body.message_type == "committed_transcript" {
			append(&stt.final_text, ..transmute([]byte)sep)
			append(&stt.final_text, ..transmute([]byte)text)
			text, sep = "", ""
			if stt.scribe.pending_commits > 0 {
				stt.scribe.pending_commits -= 1
				if stt.ending && stt.scribe.pending_commits == 0 {
					return {text = strings.clone(string(stt.final_text[:]), context.temp_allocator), final = true}, false
				}
			}
		}
		return {text = strings.concatenate({string(stt.final_text[:]), sep, text}, context.temp_allocator), replacement = true}, true
	case:
		if err := elevenlabs_realtime_error(body.message_type); err != "" do return {error = err}, false
		// session_started and optional follow-up events carry no new text.
		return {}, true
	}
}

@(private)
elevenlabs_realtime_error :: proc(message_type: string) -> Speech_Error {
	// Never forward the provider's error string (or any unrecognized code).
	switch message_type {
	case "auth_error": return "voice_elevenlabs_auth_error"
	case "quota_exceeded": return "voice_elevenlabs_quota_exceeded"
	case "transcriber_error": return "voice_elevenlabs_transcriber_error"
	case "input_error": return "voice_elevenlabs_input_error"
	case "invalid_request": return "voice_elevenlabs_invalid_request"
	case "error": return "voice_elevenlabs_provider_error"
	case "commit_throttled": return "voice_elevenlabs_commit_throttled"
	case "unaccepted_terms": return "voice_elevenlabs_unaccepted_terms"
	case "rate_limited": return "voice_elevenlabs_rate_limited"
	case "queue_overflow": return "voice_elevenlabs_queue_overflow"
	case "resource_exhausted": return "voice_elevenlabs_resource_exhausted"
	case "session_time_limit_exceeded": return "voice_elevenlabs_session_time_limit_exceeded"
	case "chunk_size_exceeded": return "voice_elevenlabs_chunk_size_exceeded"
	case "insufficient_audio_activity": return "voice_elevenlabs_insufficient_audio_activity"
	}
	return ""
}
