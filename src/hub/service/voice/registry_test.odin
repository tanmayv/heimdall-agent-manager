package voice

import "core:testing"
import c "odin_test:contracts"

@(test)
voice_scribe_is_batch_stt_and_rejects_public_credentials :: proc(t: ^testing.T) {
	provider := provider_defaults()
	provider.name, provider.kind, provider.protocol = "Scribe", "stt", c.VOICE_STT_ELEVENLABS
	provider.auth_style, provider.auth_name, provider.model = "header", "xi-api-key", "scribe_v2"
	provider.location = {kind = "url", url = "https://api.elevenlabs.io", run_from_bridge_id = "bridge"}
	testing.expect(t, normalize_provider(&provider).code == .None)
	provider.kind = "tts"
	testing.expect(t, normalize_provider(&provider).code == .Validation_Failed)
	provider.kind = "stt"
	provider.headers = []c.Voice_Header{{name = "Xi-Api-Key", value = "fake-key"}}
	testing.expect(t, normalize_provider(&provider).code == .Validation_Failed)
	provider.headers = nil
	for input in ([2]string{`{"xi_api_key":"fake-key"}`, `{"token":"fake-key"}`}) {
		provider.extra_json = input
		testing.expect(t, normalize_provider(&provider).code == .Validation_Failed)
	}
}

@(test)
voice_scribe_realtime_accepts_only_sealed_header_auth_for_stt :: proc(t: ^testing.T) {
	provider := provider_defaults()
	provider.name, provider.kind, provider.protocol = "Scribe live", "stt", c.VOICE_STT_ELEVENLABS_REALTIME
	provider.auth_style, provider.auth_name = "header", "xi-api-key"
	provider.location = {kind = "url", url = "https://api.elevenlabs.io", run_from_bridge_id = "bridge"}
	testing.expect(t, normalize_provider(&provider).code == .None)
	provider.kind = "tts"
	testing.expect(t, normalize_provider(&provider).code == .Validation_Failed)
	provider.kind = "stt"
	provider.auth_style, provider.auth_name = "query", "token"
	testing.expect(t, normalize_provider(&provider).code == .Validation_Failed)
	provider.auth_style, provider.auth_name = "header", "xi-api-key"
	provider.headers = []c.Voice_Header{{name = "Xi-Api-Key", value = "fixture"}}
	testing.expect(t, normalize_provider(&provider).code == .Validation_Failed)
	provider.headers = nil
	provider.extra_json = `{"xi_api_key":"fixture"}`
	testing.expect(t, normalize_provider(&provider).code == .Validation_Failed)
}

@(test)
voice_elevenlabs_credentials_must_not_be_stored_in_public_config :: proc(t: ^testing.T) {
	provider := provider_defaults()
	provider.name, provider.kind, provider.protocol = "ElevenLabs", "tts", "elevenlabs-stream-input"
	provider.location = c.Voice_Location{kind = "bridge", bridge_id = "bridge", scheme = "https", host = "voice.example.test", port = 443}
	provider.headers = []c.Voice_Header{{name = "Xi-Api-Key", value = "fixture"}}
	testing.expect(t, normalize_provider(&provider).code != .None, "accepted an unsealed ElevenLabs credential")
	provider.headers[0] = {name = "Xi-Api-Key", secret = true}
	provider.extra_json = `{"xi_api_key":"fixture"}`
	testing.expect(t, normalize_provider(&provider).code != .None, "accepted an unsealed ElevenLabs credential in initialization JSON")
	provider.extra_json = `{"voice_settings":{"stability":0.5}}`
	testing.expect(t, normalize_provider(&provider).code == .None)
}

@(test)
voice_deepgram_accepts_sealed_token_or_local_no_auth_but_not_public_credentials :: proc(t: ^testing.T) {
	provider := provider_defaults()
	provider.name, provider.kind, provider.protocol = "Live STT", "stt", c.VOICE_STT_DEEPGRAM
	provider.auth_style = "token"
	provider.location = {kind = "url", url = "https://api.deepgram.com", run_from_bridge_id = "bridge"}
	testing.expect(t, normalize_provider(&provider).code == .None)
	provider.headers = []c.Voice_Header{{name = "authorization", value = "Token fixture"}}
	testing.expect(t, normalize_provider(&provider).code == .Validation_Failed)
	provider.headers = nil
	provider.auth_style = "none"
	testing.expect(t, normalize_provider(&provider).code == .None)
	provider.kind = "tts"
	testing.expect(t, normalize_provider(&provider).code == .Validation_Failed)
}
