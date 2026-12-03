package speech

import "core:strings"
import "core:testing"
import "core:time"
import httpc "odin_test:lib/httpc"
import fake "odin_test:lib/speech/testengine"

test_provider :: proc(e: ^fake.Engine, protocol: string) -> Provider {
	url, _ := httpc.url_from_parts("http", "127.0.0.1", e.port)
	return {url = url, config = {protocol = protocol, base_path = "/v1", model = "test-model", voice = "test-voice",
		speed = 1, tls_verify = true, request_timeout_ms = 3000}}
}

@(test)
test_speech_openai_file_formats_and_language :: proc(t: ^testing.T) {
	for clip, i in ([2][]byte{fake.wav(1), fake.ogg()}) {
		engine: fake.Engine
		if !testing.expect(t, fake.start(&engine, `{"text":"नमस्ते", "language":"hi"}`)) do return
		defer fake.destroy(&engine)
		p := test_provider(&engine, "openai-transcriptions")
		p.config.auth_style = "header"
		p.config.auth_name = "X-Engine-Key"
		p.secrets.api_key = "fake-key"
		p.config.extra_json = `{"prompt":"Indian Hindi","model":"must-not-override","stream":true,"STREAM":true}`
		stt := stt_open(p, {language = "auto" if i == 0 else "hi"})
		defer stt_destroy(&stt)
		testing.expect(t, stt_write(&stt, clip[:len(clip)/2]))
		testing.expect(t, stt_write(&stt, clip[len(clip)/2:]))
		result, meter, err := stt_finish(&stt)
		fake.stop(&engine)
		testing.expect_value(t, string(err), "")
		testing.expect_value(t, result.text, "नमस्ते")
		testing.expect_value(t, result.language, "hi")
		testing.expect_value(t, meter.stt_seconds, 1.0 if i == 0 else 0.02)
		testing.expect(t, strings.has_prefix(engine.request, "POST /v1/audio/transcriptions HTTP/1.1\r\n"))
		testing.expect(t, strings.contains(engine.request, "\r\nX-Engine-Key: fake-key\r\n"))
		testing.expect(t, strings.contains(engine.request, "filename=\"clip.wav\"" if i == 0 else "filename=\"clip.ogg\""))
		testing.expect(t, strings.contains(engine.request, string(clip)))
		testing.expect(t, strings.contains(engine.request, `name="language"`) == (i == 1))
		testing.expect(t, strings.contains(engine.request, "Indian Hindi") && !strings.contains(engine.request, "must-not-override"))
		testing.expect(t, !strings.contains(strings.to_lower(engine.request, context.temp_allocator), `name="stream"`),
			"batch requests must not ask for streaming, even if extras set it")
	}
}

@(test)
test_speech_stream_before_completion_and_cancel :: proc(t: ^testing.T) {
	for abort in ([2]bool{false, true}) {
		engine: fake.Engine
		if !testing.expect(t, fake.start(&engine, "" if abort else "D", first = "ABC")) do return
		defer fake.destroy(&engine)
		p := test_provider(&engine, "openai-speech")
		Stream :: struct {
			engine: ^fake.Engine,
			got: [dynamic]byte,
			abort, flag: bool,
			observed: string,
		}
		s := Stream{engine = &engine, got = make([dynamic]byte, context.temp_allocator), abort = abort}
		first_byte_ms: f64
		out, meter, err := speak(p, "नमस्ते", {voice = "hindi-voice", cancel = &s.flag}, consume = proc(ctx: rawptr, bytes: []byte) -> bool {
			s := (^Stream)(ctx)
			append(&s.got, ..bytes)
			if len(s.got) >= 2 {
				fake.ack_first(s.engine)
				if s.abort do cancel(&s.flag)
			}
			return true
		}, userdata = &s, first_byte_ms = &first_byte_ms, observe_text = proc(opaque: rawptr, text: string) {
			(^Stream)(opaque).observed = text
		})
		fake.stop(&engine)
		testing.expect_value(t, s.observed, "नमस्ते")
		testing.expect(t, first_byte_ms > 0 && first_byte_ms <= out.first_audio_ms, "the first response byte must precede decoded audio")
		testing.expect(t, engine.first_observed, "provider withheld the final bytes until the consumer saw the first")
		testing.expect(t, out.first_audio_ms >= 0 && out.first_audio_ms < 2000)
		if abort {
			testing.expect_value(t, string(err), "aborted")
			testing.expect_value(t, string(s.got[:]), "AB")
			testing.expect(t, engine.peer_closed)
		} else {
			testing.expect_value(t, string(err), "")
			testing.expect_value(t, string(s.got[:]), "ABCD")
			testing.expect_value(t, meter.tts_chars, char_count("नमस्ते"))
		}
		testing.expect(t, strings.contains(engine.request, `"voice":"hindi-voice"`))
		testing.expect(t, strings.contains(engine.request, `"response_format":"pcm"`))
	}
}

@(test)
test_speech_opus_note_and_redacted_provider_failure :: proc(t: ^testing.T) {
	for status in ([2]int{200, 401}) {
		engine: fake.Engine
		audio := fake.ogg()
		if !testing.expect(t, fake.start(&engine, string(audio) if status == 200 else "injected secret", status = status)) do return
		defer fake.destroy(&engine)
		p := test_provider(&engine, "openai-speech")
		p.config.extra_json = `{"input":"must-not-override","response_format":"mp3","custom":true}`
		out, _, err := speak(p, "A note.", format = .Opus)
		fake.stop(&engine)
		if status == 200 {
			testing.expect_value(t, string(out.audio), string(audio))
			testing.expect_value(t, string(err), "")
		} else {
			testing.expect_value(t, string(err), "voice_provider_http_error")
			testing.expect(t, len(out.audio) == 0)
		}
		testing.expect(t, strings.contains(engine.request, `"response_format":"opus"`))
		testing.expect(t, strings.contains(engine.request, `"custom":true`))
		testing.expect(t, !strings.contains(engine.request, "must-not-override"))
	}
}

@(test)
test_speech_playback_clip_preserves_long_unicode_reply :: proc(t: ^testing.T) {
	// Both an ordinary word boundary and a token longer than one clip.
	raw := strings.concatenate({strings.repeat("नमस्ते ", 74, context.temp_allocator),
		strings.repeat("防", 128, context.temp_allocator), ". Last sentence."}, context.temp_allocator)
	tail := raw
	played := strings.builder_make(context.temp_allocator)
	for count := 0; tail != "" && count < 12; count += 1 {
		clip, used := playback_clip(tail)
		if !testing.expect(t, used > 0 && char_count(clip) <= 120) do return
		testing.expect_value(t, clip, tail[:used])
		strings.write_string(&played, clip)
		tail = tail[used:]
		for len(tail) > 0 && tail[0] == ' ' {
			strings.write_byte(&played, tail[0])
			tail = tail[1:]
		}
	}
	testing.expect_value(t, strings.to_string(played), raw)
}

@(test)
test_speech_speakable_filter_and_note_cap :: proc(t: ^testing.T) {
	input := "Introduction.\n" + "```odin\n" + "not_for_speech()\n" + "```\n" +
		"1. One\n2. Two\n3. Three\n4. Four\n\nKeep [the label](https://example.invalid) and omit `inline()`."
	text := speakable(input)
	testing.expect(t, !strings.contains(text, "not_for_speech") && !strings.contains(text, "inline()") && !strings.contains(text, "Four"))
	testing.expect(t, strings.contains(text, "One Two Three") && strings.contains(text, "the label"))
	testing.expect_value(t, speakable(input, .Tool), "")
	filter: Speakable_Filter
	testing.expect_value(t, filter_lines(&filter, "Before.\n```odin"), "Before.")
	testing.expect_value(t, filter_lines(&filter, "never speak this source"), "")
	testing.expect_value(t, filter_lines(&filter, "```\nAfter."), "After.")
	testing.expect(t, strings.has_suffix(speakable(input, note = true), DETAILS_TAIL))
	long := speakable(strings.repeat("नमस्ते ", 700, context.temp_allocator), note = true)
	testing.expect(t, char_count(long) <= NOTE_CHAR_LIMIT && strings.has_suffix(long, DETAILS_TAIL))
}

@(test)
test_speech_hindi_chunking_and_group_deadline :: proc(t: ^testing.T) {
	one, rest := next_sentence("नमस्ते। Price is 2.75. Done!")
	two, rest2 := next_sentence(rest)
	three, final := next_sentence(rest2)
	testing.expect_value(t, one, "नमस्ते।")
	testing.expect_value(t, two, "Price is 2.75.")
	testing.expect_value(t, three, "Done!")
	testing.expect_value(t, final, "")
	partial, _ := next_sentence("Partial")
	testing.expect_value(t, partial, "")
	g: Grouper
	testing.expect_value(t, group_push(&g, one, 0)[0], one)
	testing.expect_value(t, len(group_push(&g, two, 10*time.Millisecond)), 0)
	testing.expect_value(t, len(group_push(&g, three, 100*time.Millisecond)), 0)
	testing.expect_value(t, group_flush_due(&g, 129*time.Millisecond), "")
	testing.expect_value(t, group_flush_due(&g, 130*time.Millisecond), "Price is 2.75. Done!")
	chunks := group_push(&g, strings.repeat("अ", 650, context.temp_allocator), 140*time.Millisecond)
	testing.expect_value(t, len(chunks), 2)
	testing.expect_value(t, char_count(chunks[0]), 300)
	testing.expect_value(t, char_count(group_flush_due(&g, 140*time.Millisecond, true)), 50)
}

@(test)
test_speech_auto_lock_pinned_and_voice_fallback :: proc(t: ^testing.T) {
	policy: Language_Policy
	testing.expect_value(t, language_observe(&policy, "en", 900*time.Millisecond), "")
	testing.expect_value(t, language_observe(&policy, "hi", 2700*time.Millisecond), "hi")
	testing.expect_value(t, language_observe(&policy, "en", 5*time.Second), "hi")
	pin := Language_Policy{pinned = "en"}
	testing.expect_value(t, language_observe(&pin, "hi", 0), "en")
	voices := make(map[string]string)
	voices["hi"], voices["en-GB"] = "Hindi", "UK"
	defer delete(voices)
	testing.expect_value(t, language_voice(voices, "hi-IN", "default"), "Hindi")
	testing.expect_value(t, language_voice(voices, "en-gb", "default"), "UK")
	testing.expect_value(t, language_voice(voices, "ja", "default"), "default")
}


@(test)
test_speech_discovery_filters_speaches_tasks_without_guessing_untagged_models :: proc(t: ^testing.T) {
	listing :: `{"data":[{"id":"whisper","task":"automatic-speech-recognition"},{"id":"kokoro","task":"text-to-speech","voices":[{"id":"af_heart"},"echo-fixture-key","echo-private-header"]},{"id":"silero","task":"voice-activity-detection"},{"id":"untagged","voices":["generic"]},{"id":"echo-fixture-key"}]}`
	for kind in ([2]string{"stt", "tts"}) {
		engine: fake.Engine
		if !testing.expect(t, fake.start(&engine, listing)) do return
		defer fake.destroy(&engine)
		p := test_provider(&engine, "openai-transcriptions" if kind == "stt" else "openai-speech")
		p.config.kind = kind
		p.config.auth_style = "bearer"
		p.secrets = {api_key = "fixture-key", secret_headers = {{"X-Private", "private-header"}}}
		result := run_provider_test(p, {op = "discover"})
		if testing.expect(t, result.ok) && testing.expect_value(t, len(result.models), 2) {
			testing.expect_value(t, result.models[0].id, "whisper" if kind == "stt" else "kokoro")
			testing.expect_value(t, result.models[1].id, "untagged")
			if kind == "tts" && testing.expect_value(t, len(result.models[0].voices), 1) {
				testing.expect_value(t, result.models[0].voices[0], "af_heart")
			}
		}
	}
}

@(test)
test_speech_discovery_reads_optional_voice_endpoint_without_error_on_404 :: proc(t: ^testing.T) {
	for exists in ([2]bool{true, false}) {
		engine: fake.Engine
		if !testing.expect(t, fake.start(&engine, `{"voices":[{"voice_id":"af_heart"},"af_heart"]}`, status = 200 if exists else 404)) do return
		defer fake.destroy(&engine)
		p := test_provider(&engine, "openai-speech")
		p.config.base_path = "/v1"
		voices := discover_voices(p, 1000)
		if testing.expect_value(t, len(voices), 1 if exists else 0) && exists do testing.expect_value(t, voices[0], "af_heart")
		fake.stop(&engine)
		testing.expect(t, strings.has_prefix(engine.request, "GET /v1/audio/speech/voices "))
	}
}

@(test)
test_speech_health_probe_uses_configured_base_and_sealed_headers :: proc(t: ^testing.T) {
	engine: fake.Engine
	if !testing.expect(t, fake.start(&engine, `{"data":[{"id":"kokoro","owned_by":"not for the client","voices":[{"id":"af_heart","name":"Heart"},{"name":"hf_alpha"},"af_heart",{"id":"bad\nvalue"},5]},{"id":"whisper"},{"id":"kokoro"},{"voice":"no model ID"}]}`)) do return
	defer fake.destroy(&engine)
	p := test_provider(&engine, "openai-speech")
	p.config.kind = "tts"
	p.config.base_path = "/speech/v1"
	p.config.auth_style = "query"
	p.config.auth_name = "key"
	p.config.headers = {{name = "X-Fixture", secret = true}}
	p.secrets = {api_key = "fake + key", secret_headers = {{name = "x-fixture", value = "sealed fixture"}}}
	r := run_provider_test(p, {command_id = "test", op = "health"})
	fake.stop(&engine)
	testing.expectf(t, r.ok, "health error: %s", r.error)
	testing.expect_value(t, r.metrics["http_status"], 200.0)
	if testing.expect_value(t, len(r.models), 2) {
		testing.expect_value(t, r.models[0].id, "kokoro")
		if testing.expect_value(t, len(r.models[0].voices), 2) {
			testing.expect_value(t, r.models[0].voices[0], "af_heart")
			testing.expect_value(t, r.models[0].voices[1], "hf_alpha")
		}
		testing.expect_value(t, r.models[1].id, "whisper")
		testing.expect_value(t, len(r.models[1].voices), 0)
	}
	testing.expect(t, strings.has_prefix(engine.request, "GET /speech/v1/models?key=fake"))
	testing.expect(t, strings.contains(engine.request, "%2b") || strings.contains(engine.request, "%2B"))
	testing.expect(t, strings.contains(engine.request, "\r\nX-Fixture: sealed fixture\r\n"))
}


@(test)
test_speech_filter_keeps_quoted_fences_private_across_batches :: proc(t: ^testing.T) {
	filter: Speakable_Filter
	testing.expect_value(t, filter_lines(&filter, "Before.\n> > ```odin"), "Before.")
	testing.expect_value(t, filter_lines(&filter, "> > secret_implementation()"), "")
	testing.expect_value(t, filter_lines(&filter, "> > ```\n> Quoted prose.\nAfter."), "Quoted prose. After.")
	testing.expect_value(t, filter_lines(&filter, "> ~~~shell\n> private_command"), "")
	testing.expect_value(t, filter_lines(&filter, "Outside the closed quote."), "Outside the closed quote.")
	testing.expect_value(t, filter_lines(&filter, "```md\n> ```"), "")
	testing.expect_value(t, filter_lines(&filter, "unquoted_code_stays_hidden\n```\nDone."), "Done.")
}

@(test)
test_speech_filter_backtick_info_string_keeps_next_fence_private :: proc(t: ^testing.T) {
	filter: Speakable_Filter
	testing.expect_value(t, filter_lines(&filter, "```sample```"), "")
	testing.expect_value(t, filter_lines(&filter, "```"), "")
	testing.expect_value(t, filter_lines(&filter, "private_implementation()\n```sample```\nmore_private_code()"), "")
	testing.expect_value(t, filter_lines(&filter, "```\nTrailing prose."), "Trailing prose.")

	filter = {}
	testing.expect_value(t, filter_lines(&filter, "> ~~~ info with `backticks`"), "")
	testing.expect_value(t, filter_lines(&filter, "> private_command\n> ~~~\n> Quoted prose."), "Quoted prose.")
}

@(test)
test_speech_filter_list_fences_and_quoted_indentation_across_batches :: proc(t: ^testing.T) {
	filter: Speakable_Filter
	testing.expect_value(t, filter_lines(&filter, "Before.\n- ~~~odin"), "Before.")
	testing.expect_value(t, filter_lines(&filter, "  private_list_code()"), "")
	testing.expect_value(t, filter_lines(&filter, "  ~~~\nAfter."), "After.")

	filter = {}
	testing.expect_value(t, filter_lines(&filter, "> Quoted prose.\n>     quoted_code()"), "Quoted prose.")
	testing.expect_value(t, filter_lines(&filter, ">     more_quoted_code()\n> Still quoted.\nOutside."), "Still quoted. Outside.")

	testing.expect_value(t, filter_lines(&filter, "> 12. A list explanation."), "A list explanation.")
	testing.expect_value(t, filter_lines(&filter, ">     ```text\n>     private_child_code"), "")
	testing.expect_value(t, filter_lines(&filter, ">     ```\n>     Back in the list.\n> Back in the quote."), "Back in the list. Back in the quote.")

	testing.expect_value(t, filter_lines(&filter, "1. ```md\n   - not a nested list"), "")
	testing.expect_value(t, filter_lines(&filter, "Another paragraph, outside the list."), "Another paragraph, outside the list.")

	testing.expect_value(t, filter_lines(&filter, "- > ```text"), "")
	testing.expect_value(t, filter_lines(&filter, "  > inside_both_containers\n  > ```\n  List prose.\nAfter the list."), "List prose. After the list.")
	testing.expect_value(t, filter_lines(&filter, "-     indented_list_code\nAfter the indented block."), "After the indented block.")
}

@(test)
test_speech_elevenlabs_health_projects_only_speech_model_ids :: proc(t: ^testing.T) {
	engine: fake.Engine
	body := `[{"model_id":"eleven-flash","name":"not returned","can_do_text_to_speech":true},
		{"model_id":"eleven-transcribe","can_do_text_to_speech":false},{"model_id":"eleven-flash"}]`
	if !testing.expect(t, fake.start(&engine, body)) do return
	defer fake.destroy(&engine)
	p := test_provider(&engine, "elevenlabs-stream-input")
	status, models, err := health(p)
	fake.stop(&engine)
	testing.expect_value(t, status, 200)
	testing.expect_value(t, string(err), "")
	if testing.expect_value(t, len(models), 1) do testing.expect_value(t, models[0].id, "eleven-flash")
}
