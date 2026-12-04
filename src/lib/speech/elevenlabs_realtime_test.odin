package speech

import "core:encoding/base64"
import "core:encoding/json"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import c "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import fake_http "odin_test:lib/speech/testengine"
import ws "odin_test:lib/ws"

Scribe_Fake_Mode :: enum { Call, Settings, Delayed_Segment, Idle, Cancel, Error, Closed, Bad_Frame }
Scribe_Fake :: struct {
	listener: net.TCP_Socket,
	mode: Scribe_Fake_Mode,
	upgrade_ok, audio_ok, commit_ok, extra_ok: bool,
}

scribe_fake_chunk :: proc(socket: net.TCP_Socket) -> (pcm: []byte, commit, ok: bool) {
	frame: [8192]byte
	body: struct {message_type, audio_base_64: string, sample_rate: int, commit: bool}
	if json.unmarshal_string(realtime_fake_frame(socket, frame[:]), &body, allocator = context.temp_allocator) != nil ||
		body.message_type != "input_audio_chunk" || body.sample_rate != 16000 {
		return nil, false, false
	}
	bytes, err := base64.decode(body.audio_base_64, allocator = context.temp_allocator)
	return bytes, body.commit, err == nil
}

scribe_fake_commit :: proc(socket: net.TCP_Socket) -> bool {
	pcm, commit, ok := scribe_fake_chunk(socket)
	return ok && commit && len(pcm) == 0
}

scribe_fake_server :: proc(data: rawptr) {
	f := (^Scribe_Fake)(data)
	socket, _, accept_err := net.accept_tcp(f.listener)
	if accept_err != nil do return
	defer net.close(socket)
	_ = net.set_option(socket, .Receive_Timeout, 3*time.Second)
	head, upgraded := speech_fake_upgrade(socket)
	if !upgraded do return
	line := strings.split_lines(head, context.temp_allocator)[0]
	f.upgrade_ok = strings.has_prefix(line, "GET /v1/speech-to-text/realtime?") &&
		strings.contains(line, "model_id=scribe_v2_realtime") && strings.contains(line, "audio_format=pcm_16000") &&
		strings.contains(line, "commit_strategy=manual") && strings.contains(line, "language_code=hi") &&
		!strings.contains(line, "sealed-scribe-fixture") && strings.contains(head, "xi-api-key: sealed-scribe-fixture\r\n")
	pcm, commit, ok := scribe_fake_chunk(socket)
	f.audio_ok = ok && !commit && string(pcm) == "\x04\x00\x08\x00"
	if !f.audio_ok do return
	_ = ws.write_server_text(socket, `{"message_type":"session_started","session_id":"fixture"}`, false)
	_ = ws.write_server_text(socket, `{"message_type":"partial_transcript","text":"draft"}`, false)
	_ = ws.write_server_text(socket, `{"message_type":"partial_transcript","text":"revised draft"}`, false)
	if f.mode == .Closed {
		_ = ws.write_server_text(socket, `{"message_type":"committed_transcript","text":"prefix"}`, false)
		_, _ = net.send_tcp(socket, {0x88, 2, 3, 232})
		return
	}
	if f.mode == .Cancel {
		buf: [1]byte
		n, err := net.recv_tcp(socket, buf[:])
		f.extra_ok = n == 0 && err == nil
		return
	}
	if f.mode == .Delayed_Segment {
		segment := scribe_fake_commit(socket)
		pcm, commit, ok = scribe_fake_chunk(socket)
		f.extra_ok = segment && ok && !commit && string(pcm) == "\x04\x00\x08\x00"
	}
	if f.mode == .Idle {
		pcm, commit, ok = scribe_fake_chunk(socket)
		f.extra_ok = ok && !commit && len(pcm) == ELEVENLABS_CHUNK_BYTES
		for b in pcm do f.extra_ok = f.extra_ok && b == 0
	}
	// Model the service's startup buffer. Expect only silence in the
	// additional PCM used to flush very short clips.
	padded_from := 4+ELEVENLABS_CHUNK_BYTES if f.mode == .Idle else 4
	if f.mode != .Delayed_Segment {
		for padded_from < ELEVENLABS_STARTUP_BYTES {
			pcm, commit, ok = scribe_fake_chunk(socket)
			if !ok || commit || len(pcm) != min(ELEVENLABS_CHUNK_BYTES, ELEVENLABS_STARTUP_BYTES-padded_from) do return
			for sample in pcm do if sample != 0 do return
			padded_from += len(pcm)
		}
	}
	f.commit_ok = scribe_fake_commit(socket)
	if !f.commit_ok do return
	if f.mode == .Error {
		_ = ws.write_server_text(socket, `{"message_type":"auth_error","error":"denied xi-api-key: sealed-scribe-fixture"}`, false)
		return
	}
	if f.mode == .Bad_Frame {
		_ = ws.write_server_text(socket, `{"message_type":"committed_transcript"}`, false)
		return
	}
	if f.mode == .Delayed_Segment {
		_ = ws.write_server_text(socket, `{"message_type":"committed_transcript","text":"पहला"}`, false)
	}
	_ = ws.write_server_text(socket, `{"message_type":"committed_transcript","text":"दूसरा"}`, false)
}

@(test)
speech_scribe_realtime_discovery_checks_authenticated_models_and_offers_live_choices :: proc(t: ^testing.T) {
	engine: fake_http.Engine
	if !testing.expect(t, fake_http.start(&engine, `[{"model_id":"eleven_flash_v2_5","can_do_text_to_speech":true}]`)) do return
	defer fake_http.destroy(&engine)
	p := test_provider(&engine, c.VOICE_STT_ELEVENLABS_REALTIME)
	p.config.auth_style, p.config.auth_name = "header", "xi-api-key"
	p.secrets.api_key = "fixture-scribe-realtime-health"
	status, models, err := health(p, filter_kind = true)
	fake_http.stop(&engine)
	testing.expect(t, status == 200 && err == "")
	testing.expect(t, strings.has_prefix(engine.request, "GET /v1/models HTTP/1.1\r\n") &&
		strings.contains(engine.request, "\r\nxi-api-key: fixture-scribe-realtime-health\r\n"))
	if !testing.expect_value(t, len(models), 2) do return
	testing.expect_value(t, models[0].id, "scribe_v2_realtime")
	testing.expect_value(t, models[1].id, "scribe_v3_live")
}

@(test)
speech_scribe_realtime_replaces_drafts_and_commits_on_browser_end :: proc(t: ^testing.T) {
	scribe_fake_round_trip(t, .Call)
}

@(test)
speech_scribe_realtime_settings_uses_the_saved_protocol :: proc(t: ^testing.T) {
	scribe_fake_round_trip(t, .Settings)
}

@(test)
speech_scribe_realtime_waits_for_final_commit_after_delayed_segment_ack :: proc(t: ^testing.T) {
	scribe_fake_round_trip(t, .Delayed_Segment)
}

@(test)
speech_scribe_realtime_sends_silence_during_idle :: proc(t: ^testing.T) {
	scribe_fake_round_trip(t, .Idle)
}

@(test)
speech_scribe_realtime_cancellation_disconnects_without_commit :: proc(t: ^testing.T) {
	scribe_fake_round_trip(t, .Cancel)
}

@(test)
speech_scribe_realtime_reports_static_error_without_echoing_credentials :: proc(t: ^testing.T) {
	scribe_fake_round_trip(t, .Error)
}

@(test)
speech_scribe_realtime_early_close_never_submits_a_final :: proc(t: ^testing.T) {
	scribe_fake_round_trip(t, .Closed)
}

@(test)
speech_scribe_realtime_rejects_a_commit_without_text :: proc(t: ^testing.T) {
	scribe_fake_round_trip(t, .Bad_Frame)
}

scribe_fake_round_trip :: proc(t: ^testing.T, mode: Scribe_Fake_Mode) {
	listener, le := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil) do return
	defer net.close(listener)
	endpoint, be := net.bound_endpoint(listener)
	if !testing.expect(t, be == nil) do return
	url, ue := httpc.url_from_parts("http", "127.0.0.1", endpoint.port)
	if !testing.expect_value(t, ue, httpc.Error.None) do return
	fake := Scribe_Fake{listener = listener, mode = mode}
	worker := thread.create_and_start_with_data(&fake, scribe_fake_server)
	if !testing.expect(t, worker != nil) do return
	defer {
		_ = net.shutdown(net.Any_Socket(listener), .Both)
		thread.join(worker)
		thread.destroy(worker)
	}
	provider := Provider{url = url, config = {
		kind = "stt", protocol = c.VOICE_STT_ELEVENLABS_REALTIME, base_path = "/v1", language = "HI-IN",
		connect_timeout_ms = 1500, request_timeout_ms = 3000, auth_style = "header", auth_name = "xi-api-key",
	}, secrets = {api_key = "sealed-scribe-fixture"}}
	if mode == .Settings {
		wav := "RIFF\x28\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00data\x04\x00\x00\x00\x04\x00\x08\x00"
		audio := base64.encode(transmute([]byte)wav, allocator = context.temp_allocator)
		res := run_provider_test(provider, {op = "stt", audio_b64 = audio})
		testing.expect(t, res.ok, res.error)
		testing.expect_value(t, res.text, "दूसरा")
		testing.expect_value(t, res.metrics["stt_seconds"], 2.0/16000.0)
	} else {
		stt: Realtime_STT
		stop := false
		if !testing.expect_value(t, realtime_open(&stt, provider, {cancel = &stop}), Speech_Error("")) do return
		defer realtime_close(&stt)
		// Preserve partial resampling windows between caller frames.
		testing.expect(t, realtime_write(&stt, {3, 0, 6, 0}))
		testing.expect(t, realtime_write(&stt, {9, 0}))
		for draft in ([2]string{"draft", "revised draft"}) {
			event := deepgram_next_event(&stt)
			testing.expect(t, event.replacement && !event.final && event.error == "")
			testing.expect_value(t, event.text, draft)
		}
		#partial switch mode {
		case .Delayed_Segment:
			// Represent the preceding 24 s of audio without sending it or waiting.
			stt.scribe.segment_bytes, stt.scribe.input_bytes = ELEVENLABS_SEGMENT_BYTES, ELEVENLABS_SEGMENT_BYTES
			testing.expect(t, realtime_write(&stt, {3, 0, 6, 0, 9, 0}))
		case .Idle:
			stt.scribe.last_write = time.tick_add(time.tick_now(), -ELEVENLABS_KEEPALIVE)
			keepalive_event, _ := realtime_poll(&stt)
			testing.expect_value(t, keepalive_event.error, Speech_Error(""))
		case .Cancel:
			cancel(&stop)
		case .Closed:
			prefix := deepgram_next_event(&stt)
			testing.expect(t, prefix.replacement && !prefix.final)
			testing.expect_value(t, prefix.text, "prefix")
		case:
		}
		if mode != .Cancel && mode != .Closed do testing.expect(t, realtime_commit(&stt))
		event := deepgram_next_event(&stt)
		if mode == .Delayed_Segment {
			testing.expect(t, event.replacement && !event.final, "delayed segment commit is not a browser turn")
			testing.expect_value(t, event.text, "पहला")
			event = deepgram_next_event(&stt)
		}
		#partial switch mode {
		case .Cancel:
			testing.expect_value(t, event.error, Speech_Error("voice_elevenlabs_cancelled"))
			testing.expect(t, !event.final && !stt.connected)
		case .Error:
			testing.expect_value(t, event.error, Speech_Error("voice_elevenlabs_auth_error"))
			testing.expect(t, !event.final && event.text == "")
		case .Closed:
			testing.expect_value(t, event.error, Speech_Error("voice_realtime_closed"))
			testing.expect(t, !event.final && event.text == "")
		case .Bad_Frame:
			testing.expect_value(t, event.error, Speech_Error("voice_elevenlabs_bad_frame"))
			testing.expect(t, !event.final && event.text == "")
		case:
			testing.expect(t, event.final && event.error == "")
			testing.expect_value(t, event.text, "पहला दूसरा" if mode == .Delayed_Segment else "दूसरा")
		}
	}
	thread.join(worker)
	testing.expect(t, fake.upgrade_ok && fake.audio_ok)
	testing.expect_value(t, fake.commit_ok, mode != .Cancel && mode != .Closed)
	if mode == .Delayed_Segment || mode == .Idle || mode == .Cancel do testing.expect(t, fake.extra_ok)
}
