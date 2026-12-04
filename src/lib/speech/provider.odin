package speech

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:time"
import c "odin_test:contracts"
import httpc "odin_test:lib/httpc"

Provider :: struct {
	config: c.Voice_Provider_Config,
	url: httpc.Url,
	secrets: c.Voice_Secrets,
}

Meter :: struct {
	stt_seconds: f64,
	tts_chars: int,
}

Speech_Error :: string

Transcription :: struct {
	text, language: string,
	// These flags require usable evidence from every returned segment.
	weak_confidence, likely_no_speech: bool,
}

Settings :: struct {
	language, voice: string,
	// Ask an auto-detect engine for verbose metadata on a language probe.
	// The normal OpenAI transcription uses response_format=json.
	detect_language: bool,
	// Whisper verbose JSON also exposes segment confidence with a pinned language.
	whisper_confidence: bool,
	cancel: ^bool,
}

@(private)
provider_request :: proc(p: Provider, method: httpc.Method, suffix: []string, cancel: ^bool) -> (httpc.Request, Speech_Error) {
	cfg := p.config
	path := make([dynamic]string, context.temp_allocator)
	base := strings.trim(cfg.base_path, "/")
	if base != "" {
		for part in strings.split(base, "/", context.temp_allocator) do if part != "" do append(&path, part)
	}
	append(&path, ..suffix)
	req := httpc.Request{method = method, url = p.url, path = path[:], cancel = cancel,
		connect_timeout_ms = cfg.connect_timeout_ms, timeout_ms = cfg.request_timeout_ms,
		tls_skip_verify = !cfg.tls_verify, tls_ca_pem = cfg.ca_pem}
	headers := make([dynamic]httpc.Header, context.temp_allocator)
	for h in cfg.headers {
		value := h.value
		if h.secret {
			found := false
			for secret in p.secrets.secret_headers {
				if strings.equal_fold(secret.name, h.name) {
					value, found = secret.value, true
					break
				}
			}
			if !found do return {}, "voice_credentials_missing"
		}
		if strings.equal_fold(h.name, "Content-Type") do continue // adapter sets it
		append(&headers, httpc.Header{h.name, value})
	}
	if key := p.secrets.api_key; key != "" {
		name, value := "", key
		switch cfg.auth_style {
		case "bearer": name, value = "Authorization", strings.concatenate({"Bearer ", key}, context.temp_allocator)
		case "token": name, value = "Authorization", strings.concatenate({"Token ", key}, context.temp_allocator)
		case "header": name = cfg.auth_name
		case "query":
			req.query = make([]httpc.Query_Param, 1, context.temp_allocator)
			req.query[0] = {cfg.auth_name, key}
		}
		if name != "" {
			for h in headers do if strings.equal_fold(h.name, name) do return {}, "voice_duplicate_auth_header"
			append(&headers, httpc.Header{name, value})
		}
	}
	req.headers = headers[:]
	return req, ""
}

// Even for failed HTTP responses, never forward provider text or CURLOPT's
// diagnostic string, which can contain credential-bearing URLs.
@(private)
result_error :: proc(status: int, err: httpc.Error) -> Speech_Error {
	if err != .None do return Speech_Error(httpc.error_string(err))
	if !httpc.ok_status(status) do return "voice_provider_http_error"
	return ""
}

health :: proc(p: Provider, cancel: ^bool = nil, filter_kind := false) -> (status: int, models: []c.Voice_Test_Model, err: Speech_Error) {
	req, re := provider_request(p, .GET, {"models"}, cancel)
	if re != "" do return 0, nil, re
	req.max_response_bytes = 1024*1024
	scribe := p.config.protocol == c.VOICE_STT_ELEVENLABS
	scribe_realtime := p.config.protocol == c.VOICE_STT_ELEVENLABS_REALTIME
	elevenlabs := scribe || scribe_realtime || p.config.protocol == "elevenlabs-stream-input"
	listing: json.Value
	meta, err_http := httpc.send_json(req, &listing, context.temp_allocator)
	if e := result_error(meta.status, err_http); e != "" do return meta.status, nil, e
	rows: json.Array
	ok: bool
	if elevenlabs {
		rows, ok = listing.(json.Array)
	} else if obj, is_object := listing.(json.Object); is_object {
		rows, ok = obj["data"].(json.Array)
	}
	if !ok do return meta.status, nil, "voice_invalid_model_listing"
	// GET /v1/models has no batch STT capability in its documented schema.
	// Offer the documented batch IDs after checking the connection, not
	// unfiltered TTS/realtime IDs from the listing. The model field stays editable.
	// https://elevenlabs.io/docs/overview/models/
	if scribe {
		models := make([]c.Voice_Test_Model, 3, context.temp_allocator)
		models[0].id, models[1].id = "scribe_v2", "scribe_v3"
		models[2].id = "scribe_v2_medical"
		return meta.status, models, ""
	}
	if scribe_realtime {
		models := make([]c.Voice_Test_Model, 2, context.temp_allocator)
		models[0].id, models[1].id = c.VOICE_ELEVENLABS_REALTIME_MODEL, "scribe_v3_live"
		return meta.status, models, ""
	}
	// Forward only bounded identifiers, never the engine's raw JSON.
	models_out := make([dynamic]c.Voice_Test_Model, context.temp_allocator)
	seen_models := make(map[string]bool, context.temp_allocator)
	voices_left := 256
	for raw in rows {
		row, is_object := raw.(json.Object)
		if !is_object do continue
		if elevenlabs {
			if capable, known := row["can_do_text_to_speech"].(json.Boolean); known && !bool(capable) do continue
		}
		if filter_kind && !model_matches_kind(row, p.config.kind) do continue
		id := voice_safe_option_id(row["model_id"] if elevenlabs else row["id"], p.secrets)
		if id == "" || seen_models[id] do continue
		seen_models[id] = true
		voices: []string
		if entries, listed := row["voices"].(json.Array); listed {
			voices = voice_options(entries, p.secrets, min(128, voices_left))
			voices_left -= len(voices)
		}
		append(&models_out, c.Voice_Test_Model{id, voices})
		if len(models_out) == 64 do break
	}
	return meta.status, models_out[:], ""
}

@(private)
model_matches_kind :: proc(row: json.Object, kind: string) -> bool {
	for field in ([3]string{"task", "type", "kind"}) {
		if tag, ok := row[field].(json.String); ok {
			switch strings.to_lower(string(tag), context.temp_allocator) {
			case "automatic-speech-recognition", "speech-to-text", "transcription", "asr", "stt": return kind == "stt"
			case "text-to-speech", "speech-synthesis", "tts": return kind == "tts"
			case "voice-activity-detection", "vad": return false
			}
		}
	}
	return true // No recognized capability, so keep the provider's choice.
}

@(private)
voice_safe_option_id :: proc(value: json.Value, secrets: c.Voice_Secrets) -> string {
	id, ok := value.(json.String)
	if !ok || !c.voice_field_clean(string(id), 512) do return ""
	// Never echo a credential even if an engine includes it in a listing.
	if secrets.api_key != "" && strings.contains(string(id), secrets.api_key) do return ""
	for h in secrets.secret_headers do if h.value != "" && strings.contains(string(id), h.value) do return ""
	return string(id)
}

@(private)
voice_options :: proc(entries: json.Array, secrets: c.Voice_Secrets, limit: int) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	for entry in entries {
		if len(out) >= limit do break
		value := voice_safe_option_id(entry, secrets)
		if obj, is_voice := entry.(json.Object); is_voice {
			id := obj["id"] if obj["id"] != nil else obj["voice_id"]
			if id == nil do id = obj["name"]
			value = voice_safe_option_id(id, secrets)
		}
		if value == "" || seen[value] do continue
		seen[value] = true
		append(&out, value)
	}
	return out[:]
}

@(private)
discover_voices :: proc(p: Provider, timeout_ms: int) -> []string {
	suffix := []string{"audio", "speech", "voices"}
	if p.config.protocol == "elevenlabs-stream-input" do suffix = []string{"voices"}
	req, re := provider_request(p, .GET, suffix, nil)
	if re != "" do return nil
	req.max_response_bytes = 1024*1024
	req.timeout_ms = timeout_ms
	req.connect_timeout_ms = min(req.connect_timeout_ms, timeout_ms)
	listing: json.Value
	meta, err := httpc.send_json(req, &listing, context.temp_allocator)
	if result_error(meta.status, err) != "" do return nil // Optional endpoint.
	if rows, ok := listing.(json.Array); ok do return voice_options(rows, p.secrets, 256)
	if obj, ok := listing.(json.Object); ok {
		if rows, listed := obj["voices"].(json.Array); listed do return voice_options(rows, p.secrets, 256)
		if rows, listed := obj["data"].(json.Array); listed do return voice_options(rows, p.secrets, 256)
	}
	return nil
}

// Batch STT collects a single utterance. Callers own the input buffer and
// the cancellation flag. An unset/auto language leaves detection to the engine.
transcribe :: proc(p: Provider, audio: []byte, settings: Settings = {}, max_seconds: f64 = 600,
	http_status: ^int = nil, first_byte_ms: ^f64 = nil) -> (Transcription, Meter, Speech_Error) {
	if http_status != nil do http_status^ = 0
	if !c.voice_batch_stt_protocol(p.config.protocol) do return {}, {}, "voice_unsupported_protocol"
	if len(audio) > 25*1024*1024 do return {}, {}, "voice_invalid_audio"
	format, duration := audio_info(audio)
	if format == .Unknown || duration > max_seconds do return {}, {}, "voice_invalid_audio"
	scribe := p.config.protocol == c.VOICE_STT_ELEVENLABS
	// https://elevenlabs.io/docs/api-reference/speech-to-text/convert
	suffix := []string{"speech-to-text"} if scribe else []string{"audio", "transcriptions"}
	req, err := provider_request(p, .POST, suffix, settings.cancel)
	if err != "" do return {}, {}, err
	req.max_response_bytes = 256*1024
	req.first_byte_ms = first_byte_ms
	filename, content_type := "clip.wav", "audio/wav"
	if format == .Ogg_Opus do filename, content_type = "clip.ogg", "audio/ogg"
	if format == .MP3 do filename, content_type = "clip.mp3", "audio/mpeg"
	if format == .WebM_Opus do filename, content_type = "clip.webm", "audio/webm"
	parts := make([dynamic]httpc.Multipart_Part, context.temp_allocator)
	append(&parts, httpc.Multipart_Part{name = "file", filename = filename, content_type = content_type, value = audio})
	add_field :: proc(parts: ^[dynamic]httpc.Multipart_Part, name, value: string) {
		append(parts, httpc.Multipart_Part{name = name, value = transmute([]byte)value})
	}
	language := stt_language(settings.language, p.config.language)
	if scribe {
		add_field(&parts, "model_id", p.config.model)
		add_field(&parts, "timestamps_granularity", "none")
		add_field(&parts, "tag_audio_events", "false")
		// Call/profile hints can be BCP 47. Scribe accepts ISO 639-1 and
		// ISO 639-3, so send only the primary language subtag.
		if dash := strings.index_byte(language, '-'); dash >= 0 do language = language[:dash]
		if len(language) == 2 || len(language) == 3 do add_field(&parts, "language_code", strings.to_lower(language, context.temp_allocator))
	} else {
		add_field(&parts, "model", p.config.model)
		verbose := (settings.detect_language && language == "") ||
			(settings.whisper_confidence && strings.contains(strings.to_lower(p.config.model, context.temp_allocator), "whisper"))
		add_field(&parts, "response_format", "verbose_json" if verbose else "json")
		if language != "" do add_field(&parts, "language", language)
	}
	if p.config.extra_json != "" {
		fields, ok := extra_fields(p.config.extra_json)
		if !ok do return {}, {}, "voice_invalid_extra_fields"
		for name, value in fields {
			// A batch adapter cannot consume SSE. Leave stream absent so engines
			// without streaming support still accept the request.
			if strings.equal_fold(name, "stream") do continue
			switch name {
			case "file", "model", "response_format", "language": continue
			}
			if scribe {
				switch strings.to_lower(name, context.temp_allocator) {
				// This adapter uploads a clip and consumes one synchronous text response.
				case "model_id", "language_code", "timestamps_granularity", "tag_audio_events", "file_format",
					"file", "source_url", "cloud_storage_url", "webhook", "webhook_id", "webhook_metadata",
					"use_multi_channel", "multichannel_output_style", "additional_formats",
					"xi_api_key", "xi-api-key", "api_key", "token": continue
				}
			}
			if str, ok := value.(json.String); ok {
				add_field(&parts, name, string(str))
			} else {
				bytes, err := json.marshal(value, allocator = context.temp_allocator)
				if err != nil do return {}, {}, "voice_invalid_extra_fields"
				add_field(&parts, name, string(bytes))
			}
		}
	}
	req.body = httpc.multipart_body(parts[:])
	body: json.Object
	meta, he := httpc.send_json(req, &body, context.temp_allocator)
	if http_status != nil do http_status^ = meta.status
	if e := result_error(meta.status, he); e != "" do return {}, {}, e
	text, ok := body["text"].(json.String)
	if !ok do return {}, {}, Speech_Error(httpc.error_string(.Decode))
	code, _ := body["language_code" if scribe else "language"].(json.String)
	result := Transcription{text = string(text), language = string(code)}
	if !scribe {
		if segments, has_segments := body["segments"].(json.Array); has_segments && len(segments) > 0 {
			result.weak_confidence, result.likely_no_speech = true, true
			for raw in segments {
				segment, is_object := raw.(json.Object)
				if !is_object {
					result.weak_confidence, result.likely_no_speech = false, false
					break
				}
				no_speech, has_probability := transcription_number(segment["no_speech_prob"])
				logprob, has_logprob := transcription_number(segment["avg_logprob"])
				high_silence := has_probability && no_speech >= 0.6 && no_speech <= 1
				low_confidence := has_logprob && logprob <= -1
				result.weak_confidence = result.weak_confidence && (high_silence || low_confidence)
				result.likely_no_speech = result.likely_no_speech && high_silence && low_confidence
			}
		}
	}
	return result, Meter{stt_seconds = duration}, ""
}

@(private)
transcription_number :: proc(value: json.Value) -> (f64, bool) {
	#partial switch n in value {
	case json.Float: return f64(n), true
	case json.Integer: return f64(n), true
	}
	return 0, false
}

File_Transcription :: struct {
	provider: Provider,
	settings: Settings,
	audio: [dynamic]byte,
}

stt_open :: proc(p: Provider, settings: Settings = {}, allocator := context.allocator) -> File_Transcription {
	return {p, settings, make([dynamic]byte, allocator)}
}

stt_write :: proc(stt: ^File_Transcription, data: []byte) -> bool {
	if cancelled(stt.settings.cancel) || len(data) > 25*1024*1024-len(stt.audio) do return false
	append(&stt.audio, ..data)
	return true
}

stt_finish :: proc(stt: ^File_Transcription, max_seconds: f64 = 600) -> (Transcription, Meter, Speech_Error) {
	return transcribe(stt.provider, stt.audio[:], stt.settings, max_seconds)
}

stt_destroy :: proc(stt: ^File_Transcription) {
	delete(stt.audio)
	stt^ = {}
}

cancel :: proc(flag: ^bool) {
	if flag != nil do sync.atomic_store(flag, true)
}

@(private)
cancelled :: proc(flag: ^bool) -> bool {
	return flag != nil && sync.atomic_load(flag)
}

@(private)
extra_fields :: proc(document: string) -> (json.Object, bool) {
	value, err := json.parse_string(document, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	fields, ok := value.(json.Object)
	return fields, ok && err == .None
}

Synthesis_Format :: enum { PCM, Opus }

Synthesis_Text_Observer :: #type proc(userdata: rawptr, text: string)

Synthesis :: struct {
	audio: []byte, // temp allocated; empty in streaming mode
	first_audio_ms, duration_s: f64,
}

speak :: proc(p: Provider, text: string, settings: Settings = {}, format: Synthesis_Format = .PCM,
              consume: httpc.Body_Consumer = nil, userdata: rawptr = nil, first_byte_ms: ^f64 = nil,
              observe_text: Synthesis_Text_Observer = nil) -> (Synthesis, Meter, Speech_Error) {
	if p.config.protocol == "elevenlabs-stream-input" do return elevenlabs_speak(p, text, settings, format, consume, userdata, first_byte_ms, observe_text)
	if p.config.protocol != "openai-speech" do return {}, {}, "voice_unsupported_protocol"
	req, err := provider_request(p, .POST, {"audio", "speech"}, settings.cancel)
	if err != "" do return {}, {}, err
	req.max_response_bytes = 8*1024*1024
	req.first_byte_ms = first_byte_ms
	fields := make(json.Object, context.temp_allocator)
	if p.config.extra_json != "" {
		obj, ok := extra_fields(p.config.extra_json)
		if !ok do return {}, {}, "voice_invalid_extra_fields"
		fields = obj
	}
	fields["model"] = json.String(p.config.model)
	fields["input"] = json.String(text)
	fields["voice"] = json.String(settings.voice if settings.voice != "" else p.config.voice)
	fields["response_format"] = json.String("pcm" if format == .PCM else "opus")
	fields["speed"] = json.Float(p.config.speed)
	req.body = httpc.json_body(fields)
	meter := Meter{tts_chars = char_count(text)}
	result: Synthesis
	if observe_text != nil do observe_text(userdata, text)
	start := time.tick_now()
	if consume == nil {
		resp, he := httpc.send(req, context.temp_allocator)
		if e := result_error(resp.status, he); e != "" do return {}, {}, e
		result.audio = resp.body
		if len(result.audio) == 0 do return {}, {}, "voice_empty_audio"
		if format == .PCM {
			if len(result.audio)%2 != 0 do return {}, {}, "voice_incomplete_pcm_sample"
			result.duration_s = f64(len(result.audio))/48000
		} else {
			audio_format, seconds := audio_info(result.audio)
			if audio_format != .Ogg_Opus do return {}, {}, "voice_invalid_opus"
			result.duration_s = seconds
		}
	} else {
		Stream :: struct {
			out: ^Synthesis,
			start: time.Tick,
			started: bool,
			consume: httpc.Body_Consumer,
			userdata: rawptr,
			settings_cancel: ^bool,
			pcm, pending: bool,
			carry: byte,
			played_bytes: int,
		}
		deliver :: proc(s: ^Stream, bytes: []byte) -> bool {
			if cancelled(s.settings_cancel) do return false
			if len(bytes) == 0 do return true
			if !s.started {
				s.started = true
				s.out.first_audio_ms = time.duration_milliseconds(time.tick_since(s.start))
			}
			s.played_bytes += len(bytes)
			return s.consume(s.userdata, bytes)
		}
		stream := Stream{out = &result, start = start, consume = consume, userdata = userdata,
			settings_cancel = settings.cancel, pcm = format == .PCM}
		meta, he := httpc.send_stream(req, proc(opaque: rawptr, bytes: []byte) -> bool {
			s := (^Stream)(opaque)
			if !s.pcm do return deliver(s, bytes)
			// HTTP chunk boundaries have no relationship to PCM samples.
			i := 0
			if s.pending {
				pair := [2]byte{s.carry, bytes[0]}
				s.pending = false
				if !deliver(s, pair[:]) do return false
				i = 1
			}
			end := len(bytes) - (len(bytes)-i)%2
			if end < len(bytes) {
				s.pending, s.carry = true, bytes[end]
			}
			return deliver(s, bytes[i:end])
		}, &stream)
		if stream.pcm do result.duration_s = f64(stream.played_bytes)/48000
		if e := result_error(meta.status, he); e != "" do return result, meter if stream.started else {}, e
		if stream.pending do return result, meter, "voice_incomplete_pcm_sample"
		if !stream.started do return {}, {}, "voice_empty_audio"
	}
	return result, meter, ""
}
