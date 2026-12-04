package contracts

import "core:strings"

Voice_Live_Error_Source :: enum { Unknown, STT, TTS }

// The live relay carries a classification, never a provider-supplied string.
// Keep the browser compatibility list in services/voice/diagnostics.ts aligned.
voice_live_error_code :: proc(reason: string, source := Voice_Live_Error_Source.Unknown) -> string {
	switch reason {
	case "voice_audio_outside_utterance", "voice_backpressure", "voice_bad_app_target", "voice_bad_open",
	     "voice_bad_request", "voice_bad_target", "voice_bridge_capacity", "voice_bridge_closed",
	     "voice_bridge_disconnected", "voice_bridge_unavailable", "voice_cancelled", "voice_credentials_missing",
	     "voice_credentials_unavailable", "voice_duplicate_auth_header", "voice_duplicate_auth_parameter",
	     "voice_elevenlabs_audio_limit", "voice_elevenlabs_bad_audio", "voice_elevenlabs_bad_frame",
	     "voice_elevenlabs_closed", "voice_elevenlabs_frame_limit", "voice_elevenlabs_provider_error",
	     "voice_elevenlabs_send_failed", "voice_elevenlabs_timeout", "voice_elevenlabs_wire_limit",
	     "voice_elevenlabs_auth_error", "voice_elevenlabs_quota_exceeded", "voice_elevenlabs_transcriber_error",
	     "voice_elevenlabs_input_error", "voice_elevenlabs_invalid_request", "voice_elevenlabs_commit_throttled",
	     "voice_elevenlabs_unaccepted_terms", "voice_elevenlabs_rate_limited", "voice_elevenlabs_queue_overflow",
	     "voice_elevenlabs_resource_exhausted", "voice_elevenlabs_session_time_limit_exceeded",
	     "voice_elevenlabs_chunk_size_exceeded", "voice_elevenlabs_insufficient_audio_activity",
	     "voice_elevenlabs_cancelled", "voice_elevenlabs_keepalive_failed",
	     "voice_empty_audio", "voice_encoding_failed", "voice_incomplete_pcm_sample", "voice_invalid_audio",
	     "voice_invalid_extra_fields", "voice_invalid_opus", "voice_missing_voice", "voice_provider_http_error",
	     "voice_realtime_bad_frame", "voice_realtime_closed", "voice_realtime_commit_failed",
	     "voice_realtime_frame_limit", "voice_realtime_provider_error", "voice_realtime_send_failed",
	     "voice_realtime_timeout", "voice_realtime_write_failed", "voice_speech_connection_failed",
	     "voice_speech_failed", "voice_speech_invalid_response", "voice_speech_response_limit", "voice_speech_timeout",
	     "voice_stt_busy", "voice_stt_connection_failed", "voice_stt_failed", "voice_stt_invalid_response",
	     "voice_stt_response_limit", "voice_stt_timeout", "voice_stt_worker_unavailable", "voice_transcript_limit",
	     "voice_tts_connection_failed", "voice_tts_failed", "voice_tts_queue_full", "voice_tts_text_limit",
	     "voice_tts_timeout", "voice_tts_unavailable", "voice_tts_worker_unavailable",
	     "voice_unsupported_protocol", "voice_utterance_limit", "voice_wrong_provider_kind", "voice_wrong_target":
		return reason
	case "response did not decode", "malformed HTTP response":
		if source == .STT do return "voice_stt_invalid_response"
		if source == .Unknown do return "voice_speech_invalid_response"
	case "response too large":
		if source == .STT do return "voice_stt_response_limit"
		if source == .Unknown do return "voice_speech_response_limit"
	case "timed out", "timeout":
		return "voice_stt_timeout" if source == .STT else "voice_tts_timeout" if source == .TTS else "voice_speech_timeout"
	case "DNS resolution failed", "connect failed", "TLS handshake failed", "TLS certificate verification failed",
	     "send failed", "receive failed":
		return "voice_stt_connection_failed" if source == .STT else "voice_tts_connection_failed" if source == .TTS else "voice_speech_connection_failed"
	case APP_STREAM_REASON_SERVICE_GONE, APP_STREAM_REASON_STALE_GENERATION:
		return "voice_bad_app_target"
	}
	// Older ElevenLabs playback uses a compound error. Only retain the known prefix.
	if strings.has_prefix(reason, "voice_elevenlabs_provider_error: ") do return "voice_elevenlabs_provider_error"
	return "voice_stt_failed" if source == .STT else "voice_tts_failed" if source == .TTS else "voice_speech_failed"
}
