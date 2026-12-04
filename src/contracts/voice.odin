package contracts

import "core:strings"

VOICE_STT_ELEVENLABS :: "elevenlabs-speech-to-text"
VOICE_STT_DEEPGRAM :: "deepgram-live"
VOICE_STT_ELEVENLABS_REALTIME :: "elevenlabs-realtime-stt"
VOICE_ELEVENLABS_REALTIME_MODEL :: "scribe_v2_realtime"

voice_realtime_stt_protocol :: proc(protocol: string) -> bool {
	return protocol == "openai-realtime-transcription" || protocol == VOICE_STT_DEEPGRAM || protocol == VOICE_STT_ELEVENLABS_REALTIME
}

voice_batch_stt_protocol :: proc(protocol: string) -> bool {
	return protocol == "openai-transcriptions" || protocol == VOICE_STT_ELEVENLABS
}

Voice_Location :: struct {
	kind: string,
	app_id, env, service: string,
	bridge_id, host, scheme: string,
	port: int,
	url, run_from_bridge_id: string,
	allow_plain_http: bool,
}

Voice_Header :: struct {
	name, value: string,
	secret: bool,
}

// Configuration contains no credentials. Secret headers have only names here.
Voice_Provider_Config :: struct {
	name, kind, protocol: string,
	location: Voice_Location,
	base_path, auth_style, auth_name: string,
	headers: []Voice_Header,
	tls_verify: bool,
	ca_pem: string,
	connect_timeout_ms, request_timeout_ms: int,
	model, voice, language: string,
	speed: f64,
	sample_rate: int,
	response_format: string,
	extra_json: string,
}

voice_provider_defaults :: proc() -> Voice_Provider_Config {
	return {base_path = "/v1", auth_style = "bearer", tls_verify = true,
		connect_timeout_ms = 5000, request_timeout_ms = 30000, speed = 1, sample_rate = 24000, response_format = "pcm", extra_json = "{}"}
}

// Keep discovery independent of display/audio edits. The Hub validates a copy
// for routing; the bridge derives the same delivery config from sealed draft bytes.
voice_discovery_config :: proc(draft: Voice_Provider_Config) -> Voice_Provider_Config {
	config := draft
	config.name, config.model, config.voice, config.language = "Discovery", "", "", ""
	config.speed, config.sample_rate, config.response_format, config.extra_json = 1, 24000, "pcm", "{}"
	if config.location.kind == "bridge" {
		if config.location.host == "" do config.location.host = "127.0.0.1"
		if config.location.scheme == "" do config.location.scheme = "http"
	}
	return config
}

Voice_Provider :: struct {
	id, owner_user_id: string,
	using config: Voice_Provider_Config,
	secret_bridge_id, secret_version: string,
	connection_revision: string `json:"connection_revision,omitempty"`,
	last_test: Maybe(Voice_Last_Test) `json:"last_test,omitempty"`,
	created_at, updated_at: string,
}

Voice_Last_Test :: struct {
	at, op, error: string,
	ok: bool,
	metrics: map[string]f64,
}

DEFAULT_VOICE_BARGE_IN_MS :: 1500
MAX_VOICE_BARGE_IN_MS :: 10000

DEFAULT_VOICE_SPEAKER_THRESHOLD :: 0.65
VOICE_SPEAKER_MODEL :: "3dspeaker_speech_campplus_sv_en_voxceleb_16k"
VOICE_SPEAKER_DIM :: 512

Voice_Speaker_Lock :: struct {
	enabled: bool,
	threshold: f64,
	model: string,
	dim: int,
	embedding: []f32,
	seconds: f64,
	enrolled_at: string,
}

Voice_Profile :: struct {
	enabled: bool,
	stt_provider_id, tts_provider_id, language: string,
	voice_by_language: map[string]string,
	vad: struct {
		threshold: f64,
		min_speech_ms, silence_ms, barge_in_ms: int,
	},
	interrupt_policy: string,
	tool_cue: bool,
	auto_hangup_min: int,
	speaker_lock: Voice_Speaker_Lock,
}

Voice_Target :: struct {
	bridge_id, address, run_id: string,
	port: int,
	generation: i64,
}

Voice_Secret_Header :: struct {
	name, value: string,
}

Voice_Secrets :: struct {
	api_key: string,
	secret_headers: []Voice_Secret_Header,
}

// Only the bridge opens this body. The Hub relays a bound, opaque vault token.
Voice_Secret_Op :: struct {
	provider_id, bridge_id, boot_id, version, nonce: string,
	ts: i64,
	body: Voice_Secrets,
}

Voice_Secret_Input :: struct {
	bridge_id, version, sealed, connection_revision: string,
}

Voice_Secret_Command :: struct {
	type, command_id, provider_id, version, sealed: string,
}

Voice_Secret_Result :: struct {
	type, command_id: string,
	ok: bool,
	error: string,
}

voice_token_valid :: proc(s: string, max_len: int) -> bool {
	if len(s) == 0 || len(s) > max_len do return false
	for c in transmute([]byte)s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') do return false
	}
	return true
}

voice_field_clean :: proc(s: string, max_size: int) -> bool {
	if len(s) > max_size do return false
	for b in transmute([]byte)s do if b < 32 || b == 127 do return false
	return true
}

voice_header_name_valid :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 do return false
	for b in transmute([]byte)s {
		if !(b >= 'A' && b <= 'Z' || b >= 'a' && b <= 'z' || b >= '0' && b <= '9' || strings.index_byte("!#$%&'*+-.^`_|~", b) >= 0) do return false
	}
	switch strings.to_lower(s, context.temp_allocator) {
	case "host", "connection", "keep-alive", "proxy-connection", "proxy-authorization", "proxy-authenticate", "te", "trailer", "transfer-encoding", "upgrade", "content-length":
		return false
	}
	return true
}

// The test route accepts one operation for one provider. Test audio always
// uses standard base64 and is limited to ten seconds in either direction.
VOICE_TEST_MAX_SECONDS :: 10
VOICE_TEST_MAX_AUDIO_BYTES :: 4*1024*1024
VOICE_TEST_MAX_AUDIO_B64 :: ((VOICE_TEST_MAX_AUDIO_BYTES+2)/3)*4
// Includes the encoded clip plus the serialized provider and command envelope.
VOICE_TEST_MAX_COMMAND_BYTES :: VOICE_TEST_MAX_AUDIO_B64 + 1024*1024
VOICE_TEST_TIMEOUT_MS :: 60_000
// A provider synthesis can outlast a single browser audio buffer. Bound
// the result by bytes on the existing speech-result transport, independently
// of the shorter pieces the browser queues for playback.
VOICE_PLAYBACK_MAX_AUDIO_BYTES :: 4*1024*1024

Voice_Test_Input :: struct {
	op, audio_b64, text: string,
}

Voice_Test_App :: struct {
	run_id, service: string,
	generation: i64,
}

Voice_Test_Command :: struct {
	type, command_id, provider_id, secret_version: string,
	op, audio_b64, text: string,
	config: Voice_Provider_Config,
	app: Maybe(Voice_Test_App) `json:"app,omitempty"`,
	playback: bool `json:"playback,omitempty"`,
	playback_voice: string `json:"playback_voice,omitempty"`,
	draft_sealed: string `json:"draft_sealed,omitempty"`,
	draft_config_json: string `json:"draft_config_json,omitempty"`,
}

Voice_Test_Model :: struct {
	id: string,
	voices: []string `json:"voices,omitempty"`,
}

Voice_Test_Result :: struct {
	type, command_id: string,
	ok: bool,
	playback: bool `json:"playback,omitempty"`,
	error, text, language, audio_b64, audio_format: string,
	sample_rate: int,
	metrics: map[string]f64,
	models: []Voice_Test_Model `json:"models,omitempty"`,
	voices: []string `json:"voices,omitempty"`,
}

VOICE_NOTE_MAX_SECONDS :: 600
VOICE_NOTE_TIMEOUT_MS :: 60_000
VOICE_NOTE_MAX_TRANSCRIPT_BYTES :: 64*1024
VOICE_NOTE_MAX_METADATA_BYTES :: 512
VOICE_NOTE_GENERIC_FAILURE :: "transcription failed"
VOICE_NOTE_MAX_COMMAND_BYTES :: BOT_CHANNEL_ARTIFACT_MAX_TOKEN + 1024*1024

// The Hub loads the owned artifact by ID and relays only its ordinary vault
// envelope. A command never carries raw audio or a generic artifact read key.
Speech_Transcribe_Command :: struct {
	type, command_id, owner_user_id, provider_id, secret_version: string,
	artifact_id, artifact_sealed, language_hint: string,
	channel, fallback_sealed: string,
	config: Voice_Provider_Config,
	app: Maybe(Voice_Test_App) `json:"app,omitempty"`,
}

Speech_Transcribe_Result :: struct {
	type, command_id: string,
	ok: bool,
	error, transcript_sealed, metadata_sealed, fallback_sealed: string,
}

Voice_Note_Metadata :: struct {
	source, channel, language: string,
	duration_s: f64,
}

voice_note_channel_valid :: proc(channel: string) -> bool {
	return channel=="telegram" || channel=="whatsapp" || channel=="web"
}

voice_note_failure_reason :: proc(code: string) -> string {
	switch code {
	case "too_large": return "too large"
	case "too_long": return "too long"
	case "unsupported_audio": return "unsupported audio"
	case "queue_unavailable": return "speech service busy"
	}
	return VOICE_NOTE_GENERIC_FAILURE
}

// Output is sealed for ordinary artifact storage. Mobile audio is also returned
// for the already-authorized provider send and is never persisted in plaintext.
VOICE_REPLY_MAX_AUDIO_BYTES :: 2*1024*1024
VOICE_REPLY_WHATSAPP_MAX_BYTES :: 512*1024
VOICE_REPLY_MAX_SECONDS :: 90
VOICE_REPLY_MAX_COMMAND_BYTES :: 2*1024*1024 // Owner envelope of the maximum ACP assistant text plus configuration.
VOICE_REPLY_MAX_RESULT_BYTES :: 6*1024*1024 // One sealed and one transient base64 copy, plus framing.
#assert(((VOICE_PLAYBACK_MAX_AUDIO_BYTES+2)/3)*4 + 4096 <= VOICE_REPLY_MAX_RESULT_BYTES)

Speech_Synthesize_Command :: struct {
	type, command_id, owner_user_id, provider_id, secret_version: string,
	channel, text_sealed, input_voice_sealed, language: string,
	voice_by_language: map[string]string,
	config: Voice_Provider_Config,
	app: Maybe(Voice_Test_App) `json:"app,omitempty"`,
}

Speech_Synthesize_Result :: struct {
	type, command_id: string,
	ok: bool,
	error, audio_sealed, audio_b64: string,
	duration_s: f64,
}
