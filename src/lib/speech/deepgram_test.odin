package speech

import "core:encoding/base64"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import c "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"

// Mono linear16 PCM at 16 kHz, with the two expected wire samples.
DEEPGRAM_TEST_WAV :: "RIFF\x28\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00data\x04\x00\x00\x00\x04\x00\x08\x00"

@(test)
speech_deepgram_admits_browser_sized_base64_wav_clips :: proc(t: ^testing.T) {
	// Cover both sizes observed on the browser wire plus the 10 s cap.
	sizes := []int{96_324, 319_828, 320_000, 320_002}
	for size in sizes {
		clip := make([]byte, 44+size, context.temp_allocator)
		copy(clip, DEEPGRAM_TEST_WAV[:44])
		for i in 0..<4 {
			clip[4+i] = byte(u32(len(clip)-8)>>uint(8*i))
			clip[40+i] = byte(u32(size)>>uint(8*i))
		}
		clip[len(clip)-1] = 0x29
		b64, err := base64.encode(clip, allocator = context.temp_allocator)
		if !testing.expect(t, err == nil) do return
		decoded, ok := test_clip(b64)
		testing.expectf(t, ok == (size <= 320_000), "wrong admission for %d PCM bytes", size)
		if ok && testing.expect_value(t, len(decoded), len(clip)) {
			testing.expect_value(t, decoded[len(decoded)-1], byte(0x29))
		}
	}
}

@(test)
speech_deepgram_rejects_incomplete_wav_chunks_before_dial :: proc(t: ^testing.T) {
	cases := []string{
		"RIFF\x08\x00\x00\x00WAVEfmt ",                         // Incomplete chunk header.
		"RIFF\x0c\x00\x00\x00WAVEJUNK\xff\xff\xff\xff",         // Size cannot fit in the input.
		"RIFF\x0d\x00\x00\x00WAVEJUNK\x01\x00\x00\x00x",        // Missing odd-chunk pad.
		"RIFF\x0e\x00\x00\x00WAVEfmt \x02\x00\x00\x00\x01\x00", // Too short for fmt fields.
	}
	for clip in cases {
		_, _, err := realtime_test_linear16_clip({}, transmute([]byte)clip)
		testing.expect_value(t, err, Speech_Error("voice_invalid_audio"))
	}
}

@(test)
speech_deepgram_rejects_non_mono_or_non_linear16_wav_before_dial :: proc(t: ^testing.T) {
	for mode in 0..<3 {
		clip: [len(DEEPGRAM_TEST_WAV)]byte
		copy(clip[:], DEEPGRAM_TEST_WAV)
		// Keep valid generic PCM WAV headers so format tests reach the
		// Deepgram-specific admission check rather than failing earlier.
		switch mode {
		case 0: // 16 kHz stereo, 16-bit.
			clip[22], clip[28], clip[29], clip[32] = 2, 0x00, 0xfa, 4
		case 1: // 8 kHz mono, 16-bit.
			clip[24], clip[25], clip[28], clip[29] = 0x40, 0x1f, 0x80, 0x3e
		case 2: // 16 kHz mono, 8-bit.
			clip[28], clip[29], clip[32], clip[34] = 0x80, 0x3e, 1, 8
		}
		format, _ := audio_info(clip[:])
		testing.expect_value(t, format, Audio_Format.WAV)
		_, _, err := realtime_test_linear16_clip({}, clip[:])
		testing.expect_value(t, err, Speech_Error("voice_invalid_audio"))
	}
}

Deepgram_Fake :: struct {
	listener: net.TCP_Socket,
	mode: enum { Call, Settings, Settings_Padded, Error, Rejected_Close, Early_Close },
	query_ok, token_ok, audio_ok, close_ok: bool,
}

deepgram_fake_server :: proc(data: rawptr) {
	f := (^Deepgram_Fake)(data)
	socket, _, accept_err := net.accept_tcp(f.listener)
	if accept_err != nil do return
	defer net.close(socket)
	_ = net.set_option(socket, .Receive_Timeout, 3*time.Second)
	head, upgraded := speech_fake_upgrade(socket)
	if !upgraded do return
	line := strings.split_lines(head, context.temp_allocator)[0]
	f.query_ok = strings.has_prefix(line, "GET /v1/listen?") &&
		strings.contains(line, "encoding=linear16") && strings.contains(line, "sample_rate=16000") &&
		strings.contains(line, "channels=1") && strings.contains(line, "interim_results=true") &&
		strings.contains(line, "endpointing=false") && strings.contains(line, "model=fixture%26model") &&
		strings.contains(line, "language=hi")
	f.token_ok = strings.contains(head, "Authorization: Token sealed-fixture\r\n")
	buf: [512]byte
	audio := realtime_fake_frame(socket, buf[:], 0x82)
	f.audio_ok = audio == "\x04\x00\x08\x00"
	_ = ws.write_server_text(socket, `{"type":"Metadata","duration":0}`, false)
	_ = ws.write_server_text(socket, `{"type":"Results","channel":{"alternatives":[{"transcript":"draft"}]}}`, false)
	_ = ws.write_server_text(socket, `{"type":"Results","channel":{"alternatives":[{"transcript":"revised draft"}]}}`, false)
	_ = ws.write_server_text(socket, `{"type":"Results","is_final":true,"speech_final":true,"channel":{"alternatives":[{"transcript":"पहला"}]}}`, false)
	close_ok: []byte = {0x88, 2, 3, 232}
	if f.mode == .Early_Close {
		_, _ = net.send_tcp(socket, close_ok)
		return
	}
	f.close_ok = realtime_fake_frame(socket, buf[:]) == `{"type":"CloseStream"}`
	if f.mode == .Error {
		_ = ws.write_server_text(socket, `{"type":"Error","description":"private provider details"}`, false)
		return
	}
	if f.mode == .Rejected_Close {
		_, _ = net.send_tcp(socket, {0x88, 2, 0x11, 0x30}) // 4400
		return
	}
	_ = ws.write_server_text(socket, `{"type":"Results","is_final":true,"channel":{"alternatives":[{"transcript":"दूसरा"}]}}`, false)
	_ = ws.write_server_text(socket, `{"type":"Metadata","duration":1}`, false)
	_, _ = net.send_tcp(socket, close_ok)
}

@(test)
speech_deepgram_replaces_interims_and_drains_all_finals_on_close :: proc(t: ^testing.T) {
	deepgram_round_trip(t, .Call)
}

@(test)
speech_deepgram_settings_tests_a_saved_provider_over_the_live_socket :: proc(t: ^testing.T) {
	deepgram_round_trip(t, .Settings)
}

@(test)
speech_deepgram_settings_sends_only_pcm_after_a_padded_wav_chunk :: proc(t: ^testing.T) {
	deepgram_round_trip(t, .Settings_Padded)
}

@(test)
speech_deepgram_does_not_submit_a_prefix_on_provider_error :: proc(t: ^testing.T) {
	deepgram_round_trip(t, .Error)
}

@(test)
speech_deepgram_does_not_submit_a_prefix_on_abnormal_close :: proc(t: ^testing.T) {
	deepgram_round_trip(t, .Rejected_Close)
}

@(test)
speech_deepgram_does_not_submit_a_prefix_when_provider_closes_before_commit :: proc(t: ^testing.T) {
	deepgram_round_trip(t, .Early_Close)
}

deepgram_round_trip :: proc(t: ^testing.T, mode: type_of(Deepgram_Fake{}.mode)) {
	listener, le := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil) do return
	defer net.close(listener)
	endpoint, be := net.bound_endpoint(listener)
	if !testing.expect(t, be == nil) do return
	url, ue := httpc.url_from_parts("http", "127.0.0.1", endpoint.port)
	if !testing.expect_value(t, ue, httpc.Error.None) do return
	fake := Deepgram_Fake{listener = listener, mode = mode}
	worker := thread.create_and_start_with_data(&fake, deepgram_fake_server)
	if !testing.expect(t, worker != nil) do return
	defer {
		_ = net.shutdown(net.Any_Socket(listener), .Both)
		thread.join(worker)
		thread.destroy(worker)
	}
	provider := Provider{url = url, config = {
		kind = "stt", protocol = c.VOICE_STT_DEEPGRAM, base_path = "/v1", model = "fixture&model",
		language = "hi", connect_timeout_ms = 1500, request_timeout_ms = 3000, auth_style = "token",
	}, secrets = {api_key = "sealed-fixture"}}
	if mode == .Settings || mode == .Settings_Padded {
		wav := DEEPGRAM_TEST_WAV
		if mode == .Settings_Padded {
			wav = strings.concatenate({"RIFF\x32\x00\x00\x00WAVEJUNK\x01\x00\x00\x00x\x00",
				wav[12:]}, context.temp_allocator)
		}
		audio := base64.encode(transmute([]byte)wav, allocator = context.temp_allocator)
		res := run_provider_test(provider, {op = "stt", audio_b64 = audio})
		testing.expect(t, res.ok, res.error)
		testing.expect_value(t, res.text, "पहला दूसरा")
		testing.expect_value(t, res.metrics["stt_seconds"], 2.0/16000.0)
	} else {
		stt: Realtime_STT
		if !testing.expect_value(t, realtime_open(&stt, provider, {}), Speech_Error("")) do return
		defer realtime_close(&stt)
		// A 3-sample group crosses the frame boundary. Input 3, 6, 9 -> 4, 8.
		testing.expect(t, realtime_write(&stt, {3, 0, 6, 0}))
		testing.expect(t, realtime_write(&stt, {9, 0}))
		drafts := []string{"draft", "revised draft", "पहला"}
		for expected in drafts {
			event := deepgram_next_event(&stt)
			testing.expect(t, event.replacement && !event.final && event.error == "")
			testing.expect_value(t, event.text, expected)
		}
		if mode != .Early_Close do testing.expect(t, realtime_commit(&stt))
		if mode == .Call {
			event := deepgram_next_event(&stt)
			testing.expect(t, event.replacement && !event.final)
			testing.expect_value(t, event.text, "पहला दूसरा")
			event = deepgram_next_event(&stt)
			testing.expect(t, event.final)
			testing.expect_value(t, event.text, "पहला दूसरा")
		} else {
			event := deepgram_next_event(&stt)
			testing.expect(t, !event.final && event.text == "")
			testing.expect_value(t, event.error, Speech_Error("voice_realtime_provider_error" if mode == .Error else "voice_realtime_closed"))
		}
	}
	thread.join(worker)
	testing.expect(t, fake.query_ok && fake.token_ok && fake.audio_ok)
	testing.expect_value(t, fake.close_ok, mode != .Early_Close)
}

deepgram_next_event :: proc(stt: ^Realtime_STT) -> Realtime_Event {
	start := time.tick_now()
	for time.tick_since(start) < 2*time.Second {
		event, _ := realtime_poll(stt)
		if event.replacement || event.final || event.error != "" do return event
		thread.yield()
	}
	return {error = "fixture_timeout"}
}
