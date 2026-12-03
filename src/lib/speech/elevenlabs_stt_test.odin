package speech

import "core:strings"
import "core:testing"
import c "odin_test:contracts"
import fake "odin_test:lib/speech/testengine"

@(test)
test_scribe_health_checks_authenticated_models_endpoint_and_offers_batch_choices :: proc(t: ^testing.T) {
	engine: fake.Engine
	if !testing.expect(t, fake.start(&engine, `[{"model_id":"eleven_flash_v2_5","can_do_text_to_speech":true},{"model_id":"scribe_v2_realtime"}]`)) do return
	defer fake.destroy(&engine)
	p := test_provider(&engine, c.VOICE_STT_ELEVENLABS)
	p.config.auth_style, p.config.auth_name = "header", "xi-api-key"
	p.secrets.api_key = "fixture-scribe-health"
	status, models, err := health(p)
	fake.stop(&engine)
	testing.expect(t, status == 200 && err == "")
	testing.expect(t, strings.has_prefix(engine.request, "GET /v1/models HTTP/1.1\r\n") &&
		strings.contains(engine.request, "\r\nxi-api-key: fixture-scribe-health\r\n"))
	if !testing.expect_value(t, len(models), 3) do return
	testing.expect_value(t, models[0].id, "scribe_v2")
	testing.expect_value(t, models[1].id, "scribe_v3")
	testing.expect_value(t, models[2].id, "scribe_v2_medical")
}

@(test)
test_scribe_transcription_distinguishes_no_speech_from_an_invalid_response :: proc(t: ^testing.T) {
	cases := [?]struct{status: int, body, error: string}{
		{200, `{"text":"","language_code":"en","words":[]}`, ""},
		{200, `{"message":"unexpected response without text"}`, "response did not decode"},
		{422, `{"detail":"fixture-private-provider-detail"}`, "voice_provider_http_error"},
	}
	for fixture in cases {
		engine: fake.Engine
		if !testing.expect(t, fake.start(&engine, fixture.body, status = fixture.status)) do return
		defer fake.destroy(&engine)
		p := test_provider(&engine, c.VOICE_STT_ELEVENLABS)
		p.config.model = "scribe_v3"
		p.config.extra_json = `{"model_id":"must-not-override","language_code":"must-not-override","webhook":true,"source_url":"must-not-override","no_verbatim":true}`
		result, meter, err := transcribe(p, fake.wav(1))
		fake.stop(&engine)
		testing.expect_value(t, string(err), fixture.error)
		testing.expect_value(t, result.text, "")
		testing.expect_value(t, meter.stt_seconds, 1.0 if fixture.error == "" else 0.0)
		testing.expect(t, strings.contains(engine.request, "name=\"model_id\"\r\n\r\nscribe_v3\r\n") &&
			strings.contains(engine.request, "name=\"no_verbatim\"\r\n\r\ntrue\r\n") &&
			!strings.contains(engine.request, "must-not-override") && !strings.contains(engine.request, `name="webhook"`))
	}
}
