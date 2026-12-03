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
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"
import engine "odin_test:lib/speech/testengine"

Eleven_Fake :: struct {
	listener: net.TCP_Socket,
	handshake, init, text, eos: bool,
	fail_provider, opus: bool,
	bulk_pcm: bool,
	want_text: string,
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
		strings.contains(head, "output_format=opus_48000_64" if fake.opus else "output_format=pcm_24000") && strings.contains(head, "model_id=fake-model") &&
		strings.contains(head, "language_code=hi") && strings.contains(head, "xi-api-key: sealed-fixture") &&
		!strings.contains(head, "fixture-untrusted")
	frame: [4096]byte
	init := realtime_fake_frame(socket, frame[:])
	fake.init = strings.contains(init, `"text":" "`) && strings.contains(init, `"speed":1.1`) &&
		strings.contains(init, `"stability":0.5`) && !strings.contains(init, "fixture-untrusted")
	text := realtime_fake_frame(socket, frame[:])
	input: struct {text: string, flush: bool}
	fake.text = json.unmarshal(transmute([]byte)text, &input, allocator = context.temp_allocator) == nil &&
		input.text == (fake.want_text if fake.want_text != "" else "नमस्ते. ") && input.flush
	eos := realtime_fake_frame(socket, frame[:])
	fake.eos = eos == `{"text":""}`
	if fake.fail_provider {
		_ = ws.write_server_text(socket, `{"error":"auth","message":"this string must not escape"}`, false)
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
	for mode in ([5]string{"collected", "streamed", "rejected", "opus", "cancelled"}) {
		listener, le := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
		if !testing.expect(t, le == nil) do return
		defer net.close(listener)
		endpoint, be := net.bound_endpoint(listener)
		if !testing.expect(t, be == nil) do return
		fake := Eleven_Fake{listener = listener, fail_provider = mode == "rejected", opus = mode == "opus"}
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
			extra_json = `{"xi_api_key":"fixture-untrusted","text":"fixture-untrusted","voice_settings":{"stability":0.5}}`,
		}, secrets = {api_key = "sealed-fixture"}}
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
		out, meter, err := speak(provider, "नमस्ते.", {voice = "voice-override", language = "hi-IN"},
			format = .Opus if fake.opus else .PCM, consume = consumer, userdata = &collected)
		if mode == "rejected" {
			testing.expect_value(t, err, Speech_Error("voice_elevenlabs_provider_error"))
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
