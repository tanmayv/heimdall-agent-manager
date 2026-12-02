package voice

import "core:testing"
import c "odin_test:contracts"

@(test)
voice_elevenlabs_credentials_must_not_be_stored_in_public_config :: proc(t: ^testing.T) {
	provider := provider_defaults()
	provider.name, provider.kind, provider.protocol = "ElevenLabs", "tts", "elevenlabs-stream-input"
	provider.location = c.Voice_Location{kind = "bridge", bridge_id = "bridge", scheme = "https", host = "voice.example.test", port = 443}
	provider.headers = []c.Voice_Header{{name = "Xi-Api-Key", value = "fixture"}}
	if err := normalize_provider(&provider); err.code == .None do testing.fail(t, "accepted an unsealed ElevenLabs credential")
	provider.headers[0] = {name = "Xi-Api-Key", secret = true}
	provider.extra_json = `{"xi_api_key":"fixture"}`
	if err := normalize_provider(&provider); err.code == .None do testing.fail(t, "accepted an unsealed ElevenLabs credential in initialization JSON")
	provider.extra_json = `{"voice_settings":{"stability":0.5}}`
	testing.expect(t, normalize_provider(&provider).code == .None)
}
