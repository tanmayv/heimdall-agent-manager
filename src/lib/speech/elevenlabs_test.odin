package speech

import "core:bytes"
import "core:fmt"
import "core:encoding/base64"
import "core:encoding/json"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import c "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"
import engine "odin_test:lib/speech/testengine"

Eleven_Fake :: struct {
	listener: net.TCP_Socket,
	handshake, init, text, eos: bool,
	opus, use_defaults, language_hint, bulk_pcm: bool,
	failure, authorization, cookie, want_text: string,
}

eleven_fake_server :: proc(data: rawptr) {
	fake := (^Eleven_Fake)(data)
	_ = net.set_option(fake.listener, .Receive_Timeout, 3*time.Second)
	socket, _, ae := net.accept_tcp(fake.listener)
	if ae != nil do return
	defer net.close(socket)
	_ = net.set_option(socket, .Receive_Timeout, 3*time.Second)
	head, upgraded := speech_fake_upgrade(socket)
	if !upgraded do return
	fake.handshake = strings.contains(head, "GET /v1/text-to-speech/voice-override/stream-input?") &&
		strings.contains(head, "output_format=opus_48000_64" if fake.opus else "output_format=pcm_24000") &&
		strings.contains(head, "model_id=eleven_flash_v2_5" if fake.use_defaults else "model_id=fake-model") &&
		strings.contains(head, "auto_mode=true") &&
		(strings.contains(head, "language_code=hi") if fake.language_hint else !strings.contains(head, "language_code=")) && strings.contains(head, "xi-api-key: sealed-fixture") &&
		strings.contains(head, "X-Fixture: private-header-fixture") && !strings.contains(head, "fixture-untrusted")
	if fake.authorization != "" {
		fake.handshake = fake.handshake && strings.contains(head, fake.authorization)
	}
	if fake.cookie != "" do fake.handshake = fake.handshake && strings.contains(head, fake.cookie)
	frame: [4096]byte
	init := realtime_fake_frame(socket, frame[:])
	fake.init = strings.contains(init, `"text":" "`) && strings.contains(init, `"speed":1.0` if fake.use_defaults else `"speed":1.1`) &&
		strings.contains(init, `"similarity_boost":0.75`) &&
		strings.contains(init, `"stability":0.5` if fake.use_defaults else `"stability":0.65`) && !strings.contains(init, "fixture-untrusted")
	text := realtime_fake_frame(socket, frame[:])
	input: struct {text: string, flush: bool}
	fake.text = json.unmarshal(transmute([]byte)text, &input, allocator = context.temp_allocator) == nil &&
		input.text == (fake.want_text if fake.want_text != "" else "नमस्ते. ") && input.flush
	eos := realtime_fake_frame(socket, frame[:])
	fake.eos = eos == `{"text":""}`
	if fake.failure != "" {
		_ = ws.write_server_text(socket, fake.failure, false)
		return
	}
	if fake.opus {
		encoded := base64.encode(engine.ogg(), allocator = context.temp_allocator)
		_ = ws.write_server_text(socket, strings.concatenate({`{"audio":"`, string(encoded), `","isFinal":true}`}, context.temp_allocator), false)
		return
	}
	if fake.bulk_pcm {
		// A valid provider event can hold more audio than the live bridge's
		// entire queue. Give the three events distinct PCM samples.
		bulk := strings.repeat("\x02\x00", 256*1024+1, context.temp_allocator)
		b64 := base64.encode(transmute([]byte)bulk, allocator = context.temp_allocator)
		if ws.write_server_text(socket, `{"audio":"AQA=","isFinal":false}`, false) != .Ok do return
		event := strings.concatenate({`{"audio":"`, string(b64), `","isFinal":false}`}, context.temp_allocator)
		if ws.write_server_text(socket, event, true) != .Ok do return
		_ = ws.write_server_text(socket, `{"audio":"AwA=","isFinal":true}`, false)
		return
	}
	// First event exceeds one receive buffer and its decoded PCM ends
	// mid-sample. Alignment fields are not forwarded as provider text.
	padding := strings.repeat(" ", 9000, context.temp_allocator)
	first := strings.concatenate({`{"audio":"AQID","alignment":{"chars":["न"]},`, padding, `"isFinal":false}`}, context.temp_allocator)
	if ws.write_server_text(socket, first, false) != .Ok do return
	_ = ws.write_server_text(socket, `{"audio":"BAUG","isFinal":true}`, false)
}

@(test)
speech_elevenlabs_stream_input_uses_sealed_auth_and_preserves_pcm :: proc(t: ^testing.T) {
	for mode in ([11]string{"collected", "streamed", "settings-rejected", "credential-echo",
		"compound-bearer", "compound-basic", "cookie", "nested", "oversize", "opus", "cancelled"}) {
		listener, le := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
		if !testing.expect(t, le == nil) do return
		defer net.close(listener)
		endpoint, be := net.bound_endpoint(listener)
		if !testing.expect(t, be == nil) do return
		settings_test := mode == "settings-rejected"
		fake := Eleven_Fake{listener = listener, use_defaults = settings_test, language_hint = !settings_test, opus = mode == "opus"}
		expected_error: string
		switch mode {
		case "settings-rejected":
			fake.authorization = "Bearer compound-token-fixture"
			fake.failure = `{"error":"invalid_voice_settings","message":"The selected voice does not support these settings."}`
			expected_error = ELEVEN_ERROR_CODE + ": invalid_voice_settings - The selected voice does not support these settings."
		case "credential-echo":
			// Cover bare echoes in both fields, not just a header prefix.
			fake.failure = `{"error":"sealed-fixture","code":"invalid_api_key","message":"The server echoed private-header-fixture"}`
			expected_error = ELEVEN_ERROR_CODE + ": invalid_api_key"
		case "compound-bearer":
			fake.authorization = "Bearer compound-token-fixture"
			fake.failure = `{"code":"compound-token-fixture","status":"compound-token-fixture","message":"Got compound-token-fixture."}`
			expected_error = ELEVEN_ERROR_CODE
		case "compound-basic":
			coded := base64.encode(transmute([]byte)string("fixture-user:fixture-pass"), allocator = context.temp_allocator)
			fake.authorization = strings.concatenate({"Basic ", string(coded)}, context.temp_allocator)
			fake.failure = strings.concatenate({`{"code":"fixture-user","status":"fixture-user","error":"`, string(coded), `","message":"Got fixture-pass."}`}, context.temp_allocator)
			expected_error = ELEVEN_ERROR_CODE
		case "cookie":
			fake.cookie = "session=private-session-fixture"
			fake.failure = `{"code":"private-session-fixture","status":"private-session-fixture","message":"Got private-session-fixture."}`
			expected_error = ELEVEN_ERROR_CODE
		case "nested":
			fake.failure = `{"detail":{"code":"voice_not_found","message":"AUTHORIZATION: Bearer example"}}`
			expected_error = ELEVEN_ERROR_CODE + ": voice_not_found"
		case "oversize":
			fake.failure = strings.concatenate({`{"error":"quota_exceeded","message":"`,
				strings.repeat("a", ELEVEN_ERROR_MESSAGE_LIMIT+1, context.temp_allocator), `"}`}, context.temp_allocator)
			expected_error = ELEVEN_ERROR_CODE + ": quota_exceeded"
		}
		worker := thread.create_and_start_with_data(&fake, eleven_fake_server)
		if !testing.expect(t, worker != nil) do return
		defer {
			_ = net.shutdown(net.Any_Socket(listener), .Both)
			thread.join(worker)
			thread.destroy(worker)
		}
		url, ue := httpc.url_from_parts("http", "127.0.0.1", endpoint.port)
		if !testing.expect_value(t, ue, httpc.Error.None) do return
		provider := Provider{url = url, config = {
			protocol = "elevenlabs-stream-input", base_path = "/v1", model = "fake-model", voice = "default-voice",
			connect_timeout_ms = 1500, request_timeout_ms = 3000, speed = 1.1, auth_style = "header", auth_name = "xi-api-key",
			headers = {{name = "X-Fixture", secret = true}},
			extra_json = `{"xi_api_key":"fixture-untrusted","xi-api-key":"fixture-untrusted","authorization":"fixture-untrusted","text":"fixture-untrusted","voice_settings":{"stability":0.65}}`,
		}, secrets = {api_key = "sealed-fixture", secret_headers = {{name = "X-Fixture", value = "private-header-fixture"}}}}
		if fake.authorization != "" {
			provider.config.headers = {{name = "X-Fixture", secret = true}, {name = "Authorization", secret = true}}
			provider.secrets.secret_headers = {{name = "X-Fixture", value = "private-header-fixture"},
				{name = "Authorization", value = fake.authorization}}
		}
		if fake.cookie != "" {
			provider.config.headers = {{name = "X-Fixture", secret = true}, {name = "Cookie", secret = true}}
			provider.secrets.secret_headers = {{name = "X-Fixture", value = "private-header-fixture"},
				{name = "Cookie", value = fake.cookie}}
		}
		if settings_test {
			provider.config.kind = "tts"
			provider.config.voice = "voice-override"
			provider.config.model = "eleven_flash_v2_5"
			provider.config.speed = 1
			provider.config.extra_json = "{}"
			result := run_provider_test(provider, c.Voice_Test_Command{op = "tts", text = "नमस्ते."})
			testing.expect(t, !result.ok && result.audio_b64 == "")
			testing.expect_value(t, result.error, expected_error)
			thread.join(worker)
			testing.expect(t, fake.handshake && fake.init && fake.text && fake.eos,
				fmt.tprintf("Settings TTS upgrade=%v init=%v text=%v eos=%v", fake.handshake, fake.init, fake.text, fake.eos))
			continue
		}
		collected := make([dynamic]byte)
		defer delete(collected)
		consumer: httpc.Body_Consumer
		if mode == "streamed" {
			consumer = proc(state: rawptr, pcm: []byte) -> bool {
				if len(pcm)%2 != 0 do return false
				append((^[dynamic]byte)(state), ..pcm)
				return true
			}
		}
		if mode == "cancelled" do consumer = proc(_: rawptr, _: []byte) -> bool { return false }
		first_byte_ms: f64
		observed: string
		observe :: proc(opaque: rawptr, text: string) { (cast(^string)opaque)^ = text }
		debug := mode == "collected"
		out, meter, err := speak(provider, "नमस्ते.", {voice = "voice-override", language = "hi-IN"},
			format = .Opus if fake.opus else .PCM, consume = consumer, userdata = rawptr(&observed) if debug else rawptr(&collected),
			observe_text = observe if debug else nil, first_byte_ms = &first_byte_ms if debug else nil)
		if debug {
			// Match the fake's actual input assertion below, including the adapter's required trailing space.
			testing.expect_value(t, observed, "नमस्ते. ")
			testing.expect(t, first_byte_ms > 0 && first_byte_ms <= out.first_audio_ms)
		}
		if expected_error != "" {
			testing.expect_value(t, err, Speech_Error(expected_error))
			testing.expect(t, len(err) <= len(ELEVEN_ERROR_CODE) + 2 + 48 + 3 + ELEVEN_ERROR_MESSAGE_LIMIT)
			testing.expect_value(t, len(out.audio), 0)
			testing.expect_value(t, meter.tts_chars, 0)
		} else if mode == "cancelled" {
			testing.expect_value(t, err, Speech_Error("voice_cancelled"))
			testing.expect_value(t, len(out.audio), 0)
		} else if mode == "opus" {
			testing.expect_value(t, err, Speech_Error(""))
			testing.expect(t, bytes.equal(out.audio, engine.ogg()))
			testing.expect(t, out.duration_s > 0)
		} else {
			testing.expect_value(t, err, Speech_Error(""))
			expected := []byte{1, 2, 3, 4, 5, 6}
			testing.expect(t, bytes.equal(out.audio if consumer == nil else collected[:], expected))
			testing.expect_value(t, len(out.audio), 6 if consumer == nil else 0)
			testing.expect_value(t, out.duration_s, 6.0/48_000)
			testing.expect_value(t, meter.tts_chars, char_count("नमस्ते."))
		}
		thread.join(worker)
		testing.expect(t, fake.handshake && fake.init && fake.text && fake.eos,
			fmt.tprintf("%s upgrade=%v init=%v text=%v eos=%v", mode, fake.handshake, fake.init, fake.text, fake.eos))
	}
}

@(test)
speech_elevenlabs_large_pcm_event_streams_without_skipping_paragraph_tail :: proc(t: ^testing.T) {
	// The reported reply's first sentence already has its own synthesis
	// group. The next job contains the rest of that paragraph.
	text :: "ElevenLabs charges it per character, so a minute of spoken reply costs roughly 5 to 15 cents depending on your plan. Speech to text is charged per minute of audio, at about half a cent to a cent and a half per minute. Prices change, so those are rough figures."
	listener, le := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil) do return
	defer net.close(listener)
	endpoint, be := net.bound_endpoint(listener)
	if !testing.expect(t, be == nil) do return
	fixture := Eleven_Fake{listener = listener, bulk_pcm = true, want_text = text + " "}
	worker := thread.create_and_start_with_data(&fixture, eleven_fake_server)
	if !testing.expect(t, worker != nil) do return
	defer {
		_ = net.shutdown(net.Any_Socket(listener), .Both)
		thread.join(worker)
		thread.destroy(worker)
	}
	url, ue := httpc.url_from_parts("http", "127.0.0.1", endpoint.port)
	if !testing.expect_value(t, ue, httpc.Error.None) do return
	provider := Provider{url = url, config = {
		protocol = "elevenlabs-stream-input", base_path = "/v1", model = "fake-model",
		connect_timeout_ms = 1500, request_timeout_ms = 3000,
	}}
	audio := make([dynamic]byte)
	defer delete(audio)
	_, meter, err := speak(provider, text, {voice = "voice-override"},
		consume = proc(state: rawptr, pcm: []byte) -> bool {
			// The real bridge cannot enqueue a callback larger than 512 KiB.
			if len(pcm) > 512*1024 || len(pcm)%2 != 0 do return false
			append((^[dynamic]byte)(state), ..pcm)
			return true
		}, userdata = &audio)
	testing.expect_value(t, err, Speech_Error(""))
	testing.expect_value(t, meter.tts_chars, char_count(text))
	thread.join(worker)
	testing.expect(t, fixture.text && fixture.eos)
	if !testing.expect_value(t, len(audio), 512*1024+6) do return
	testing.expect(t, bytes.equal(audio[:2], []byte{1, 0}))
	for i := 2; i < len(audio)-2; i += 2 {
		if !testing.expect(t, audio[i] == 2 && audio[i+1] == 0) do return
	}
	testing.expect(t, bytes.equal(audio[len(audio)-2:], []byte{3, 0}))
}
