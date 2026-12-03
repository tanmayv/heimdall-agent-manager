package main

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import c "odin_test:contracts"
import fake "odin_test:lib/speech/testengine"
import ws "odin_test:lib/ws"

@(test)
test_voice_command_checks_local_app_generation_before_speech :: proc(t: ^testing.T) {
	engine: fake.Engine
	if !testing.expect(t, fake.start(&engine, "ABCD")) do return
	defer fake.destroy(&engine)
	m := &bridge_shell_session_map
	ID :: "sh_voice_fake_test"
	RUN :: "run_voice_fake_test"
	session := Bridge_Shell_Session{session_id = ID, shell_id = ID, kind = .App,
		status = .Running, run_seq = 4, server_port = engine.port,
		app = {run_id = RUN, process = "speech"}}
	cloned := bridge_shell_session_clone(session, bridge_shell_session_map_allocator(m))
	bridge_shell_session_register(m, &cloned)
	defer {
		sync.mutex_guard(&m.mu)
		if stored, ok := m.sessions[ID]; ok {
			bridge_shell_session_free_fields(stored, bridge_shell_session_map_allocator(m))
			delete_key(&m.sessions, ID)
		}
	}
	listener, le := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil) do return
	defer net.close(listener)
	address, _ := net.bound_endpoint(listener)
	peer, de := net.dial_tcp(address)
	if !testing.expect(t, de == nil) do return
	defer net.close(peer)
	sock, _, ae := net.accept_tcp(listener)
	if !testing.expect(t, ae == nil) do return
	defer net.close(sock)
	_ = net.set_option(peer, .Receive_Timeout, time.Second)
	bridge_conn := ws.Connection{socket = sock, connected = true}
	hub_conn := ws.Connection{socket = peer, connected = true}
	defer {delete(bridge_conn.pending_bytes); delete(hub_conn.pending_bytes)}
	command := c.Voice_Test_Command{type = "voice_test", command_id = "test_voice_cmd", provider_id = "vp_voice_fake",
		op = "tts", text = "A test.", config = {kind = "tts", protocol = "openai-speech",
			base_path = "/v1", request_timeout_ms = 2000, speed = 1, tls_verify = true,
			location = {kind = "app", service = "speech", port = 1}}}
	relay :: proc(t: ^testing.T, bridge, hub: ^ws.Connection, cmd: c.Voice_Test_Command) -> c.Voice_Test_Result {
		wire, err := json.marshal(cmd, allocator = context.temp_allocator)
		if !testing.expect(t, err == nil) do return {}
		bridge_hub_handle_command(bridge, string(wire))
		frame, _, got := ws.poll_frame(hub)
		if !testing.expect(t, got) do return {}
		defer delete(frame)
		result: c.Voice_Test_Result
		testing.expect(t, json.unmarshal_string(string(frame), &result, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, result.type, "voice_test_result")
		testing.expect_value(t, result.command_id, cmd.command_id)
		return result
	}
	command.app = c.Voice_Test_App{RUN, "speech", 4}
	old := relay(t, &bridge_conn, &hub_conn, command)
	testing.expect_value(t, old.error, c.APP_STREAM_REASON_STALE_GENERATION)
	command.app = c.Voice_Test_App{"run_nonlocal", "speech", 5}
	other := relay(t, &bridge_conn, &hub_conn, command)
	testing.expect_value(t, other.error, c.APP_STREAM_REASON_SERVICE_GONE)
	command.app = c.Voice_Test_App{RUN, "speech", 5}
	current := relay(t, &bridge_conn, &hub_conn, command)
	fake.stop(&engine)
	testing.expect(t, current.ok)
	testing.expect_value(t, current.audio_b64, "QUJDRA==")
	testing.expect(t, strings.has_prefix(engine.request, "POST /v1/audio/speech "))
}

@(test)
test_read_aloud_long_pcm_crosses_dispatch_without_replay_cache :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	worker := &bridge_dispatch_workers[0]
	old_worker := worker^
	old_outputs, old_bytes := bridge_dispatch_outputs, bridge_dispatch_outbox_bytes
	defer {
		for out in bridge_dispatch_outputs do delete(out.text, runtime.default_allocator())
		delete(bridge_dispatch_outputs)
		delete(worker.last_result, runtime.default_allocator())
		worker^ = old_worker
		bridge_dispatch_outputs, bridge_dispatch_outbox_bytes = old_outputs, old_bytes
	}
	worker^ = {current_command_id = "cmd_playback_fixture", current_generation = 1}
	bridge_dispatch_outputs = make([dynamic]Bridge_Dispatch_Output, runtime.default_allocator())
	bridge_dispatch_outbox_bytes = 0

	pcm := fake.wav(23, 24_000)[44:]
	for &b, i in pcm do b = byte(i % 251)
	engine: fake.Engine
	if !testing.expect(t, fake.start(&engine, string(pcm))) do return
	defer fake.destroy(&engine)
	command := c.Voice_Test_Command{type = "voice_test", command_id = worker.current_command_id,
		provider_id = "vp_fixture", op = "tts", text = "The final totals were 192837, 495768, 812356, 951732, 861293 and 319856.",
		playback = true, config = {kind = "tts", protocol = "openai-speech", base_path = "/v1",
			model = "fixture", voice = "default", speed = 1, request_timeout_ms = 3000,
			location = {kind = "bridge", bridge_id = bridge_config.daemon_id, scheme = "http", host = "127.0.0.1", port = engine.port}}}
	wire, err := json.marshal(command, allocator = context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	bridge_hub_handle_voice_test(&worker.sink_conn, string(wire))
	if !testing.expect(t, len(bridge_dispatch_outputs) == 1) do return
	output := bridge_dispatch_outputs[0]
	testing.expect(t, output.sensitive && !worker.output_failed && worker.last_result == "")
	testing.expect(t, len(output.text) > BRIDGE_DISPATCH_COMMAND_BYTES_LIMIT && len(output.text) < c.VOICE_REPLY_MAX_RESULT_BYTES)
	frames := bridge_hub_chunk_frames_with_payload(output.text, c.BRIDGE_WS_HUB_RUNTIME_CHUNK_PAYLOAD_BYTES)
	defer {
		for frame in frames do delete(frame)
		delete(frames)
	}
	if !testing.expect(t, len(frames) > 1) do return
	reassemblies := make([dynamic]ws.Chunk_Reassembly)
	defer ws.chunk_reassemblies_free(&reassemblies)
	assembled := ""
	defer delete(assembled)
	for frame, i in frames {
		testing.expect(t, len(frame) < 16*1024, "each frame fits the conservative proxy limit")
		message, complete, valid := ws.reassemble_chunk(&reassemblies, frame)
		if !testing.expect(t, valid && complete == (i+1 == len(frames))) do return
		if complete do assembled = message
	}
	testing.expect(t, assembled == output.text, "transport reassembles the original synthesis message")
	result: c.Voice_Test_Result
	if !testing.expect(t, json.unmarshal_string(assembled, &result, allocator = context.temp_allocator) == nil && result.ok) do return
	got, decode_err := base64.decode(result.audio_b64, allocator = context.temp_allocator)
	testing.expect(t, decode_err == nil && string(got) == string(pcm), "bridge output contains the original unbroken synthesis")

	// An ordinary diagnostic result does not get the larger playback budget.
	result.playback = false
	ordinary, _ := json.marshal(result, allocator = context.temp_allocator)
	testing.expect(t, bridge_command_worker_capture_send(&worker.sink_conn, string(ordinary)))
	testing.expect(t, worker.output_failed)
}

@(test)
test_voice_command_admission_carries_full_stereo_clip_to_engine :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, !bridge_dispatch_initialized) do return
	// This test consumes one job with the production dispatcher, without
	// starting permanent worker threads or altering other queues.
	old_queue, old_claims := bridge_dispatch_general_io, bridge_dispatch_claims
	old_owned, old_cost, old_metrics := bridge_dispatch_owned_bytes, bridge_dispatch_queued_cost, bridge_dispatch_metrics
	old_voice_bytes := bridge_dispatch_voice_large_bytes
	bridge_dispatch_general_io = make([dynamic]Bridge_Dispatch_Job, runtime.default_allocator())
	bridge_dispatch_claims = make([dynamic]Bridge_Dispatch_Claim, runtime.default_allocator())
	bridge_dispatch_owned_bytes, bridge_dispatch_queued_cost, bridge_dispatch_voice_large_bytes = 0, 0, 0
	defer {
		sync.mutex_lock(&bridge_dispatch_mu)
		bridge_command_dispatch_drop_stale_queue_locked(&bridge_dispatch_general_io, -1)
		sync.mutex_unlock(&bridge_dispatch_mu)
		delete(bridge_dispatch_general_io)
		for claim in bridge_dispatch_claims {
			delete(claim.command_id)
			delete(claim.result_json)
		}
		delete(bridge_dispatch_claims)
		bridge_dispatch_general_io, bridge_dispatch_claims = old_queue, old_claims
		bridge_dispatch_owned_bytes, bridge_dispatch_queued_cost, bridge_dispatch_metrics = old_owned, old_cost, old_metrics
		bridge_dispatch_voice_large_bytes = old_voice_bytes
	}

	engine: fake.Engine
	if !testing.expect(t, fake.start(&engine, `{"text":"Accepted full-size audio"}`)) do return
	defer fake.destroy(&engine)
	m := &bridge_shell_session_map
	ID :: "sh_voice_large_clip_fixture"
	RUN :: "run_voice_large_clip_fixture"
	session := Bridge_Shell_Session{session_id = ID, shell_id = ID, kind = .App,
		status = .Running, run_seq = 3, server_port = engine.port,
		app = {run_id = RUN, process = "speech"}}
	cloned := bridge_shell_session_clone(session, bridge_shell_session_map_allocator(m))
	bridge_shell_session_register(m, &cloned)
	defer {
		sync.mutex_guard(&m.mu)
		if stored, ok := m.sessions[ID]; ok {
			bridge_shell_session_free_fields(stored, bridge_shell_session_map_allocator(m))
			delete_key(&m.sessions, ID)
		}
	}

	listener, le := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil) do return
	defer net.close(listener)
	address, _ := net.bound_endpoint(listener)
	peer, de := net.dial_tcp(address)
	if !testing.expect(t, de == nil) do return
	defer net.close(peer)
	sock, _, ae := net.accept_tcp(listener)
	if !testing.expect(t, ae == nil) do return
	defer net.close(sock)
	_ = net.set_option(peer, .Receive_Timeout, time.Second)
	bridge, hub := ws.Connection{socket = sock, connected = true}, ws.Connection{socket = peer, connected = true}
	defer {delete(bridge.pending_bytes); delete(hub.pending_bytes)}
	clip := fake.wav(10, 48_000, 2)
	clip[44], clip[len(clip)-1] = 0x41, 0x42
	audio, enc_err := base64.encode(clip, allocator = context.temp_allocator)
	if !testing.expect(t, enc_err == nil) do return
	command := c.Voice_Test_Command{type = "voice_test", command_id = "voice_large_stereo", provider_id = "vp_stereo",
		op = "stt", audio_b64 = audio, config = {kind = "stt", protocol = "openai-transcriptions", base_path = "/v1",
			model = "mock", request_timeout_ms = 2500, tls_verify = true, location = {kind = "app", service = "speech"}},
		app = c.Voice_Test_App{RUN, "speech", 4}}
	send :: proc(t: ^testing.T, bridge, hub: ^ws.Connection, cmd: c.Voice_Test_Command, generation: i64, want: string) {
		wire, err := json.marshal(cmd, allocator = context.temp_allocator)
		if !testing.expect(t, err == nil && len(wire) > BRIDGE_DISPATCH_COMMAND_BYTES_LIMIT) do return
		testing.expect(t, bridge_command_dispatch(bridge, string(wire), generation))
		ack, _, got := ws.poll_frame(hub)
		defer delete(ack)
		testing.expectf(t, got && strings.contains(string(ack), want), "expected %q, got %q", want, string(ack))
	}
	oversize := command
	oversize.audio_b64 = strings.repeat("A", c.VOICE_TEST_MAX_COMMAND_BYTES, context.temp_allocator)
	send(t, &bridge, &hub, oversize, 1, "command_too_large")
	unrelated := command
	unrelated.type = "provider_profile_op"
	send(t, &bridge, &hub, unrelated, 1, "command_too_large")
	send(t, &bridge, &hub, command, 1, `"status":"accepted"`)
	testing.expect(t, bridge_dispatch_voice_large_bytes > BRIDGE_DISPATCH_COMMAND_BYTES_LIMIT)
	testing.expect_value(t, bridge_dispatch_owned_bytes, 0)
	second := command
	second.command_id = "voice_large_second"
	send(t, &bridge, &hub, second, 1, "bridge_busy")
	// A queued command discarded on reconnect frees both the reservation
	// and its claim, so the same ID can be admitted on the new connection.
	sync.mutex_lock(&bridge_dispatch_mu)
	bridge_command_dispatch_drop_stale_queue_locked(&bridge_dispatch_general_io, 2)
	sync.mutex_unlock(&bridge_dispatch_mu)
	testing.expect_value(t, bridge_dispatch_voice_large_bytes, 0)
	send(t, &bridge, &hub, command, 2, `"status":"accepted"`)
	job, queued := bridge_command_dispatch_take(.General_IO)
	if !testing.expect(t, queued, "full clip reached the real command queue") do return
	worker: Bridge_Dispatch_Worker
	defer testing.expect_value(t, bridge_dispatch_voice_large_bytes, 0)
	defer bridge_command_dispatch_finish(&worker, &job)
	bridge_hub_handle_command(&bridge, job.text)
	raw, _, got := ws.poll_frame(&hub)
	defer delete(raw)
	result: c.Voice_Test_Result
	if !testing.expect(t, got && json.unmarshal_string(string(raw), &result, allocator = context.temp_allocator) == nil) do return
	testing.expect(t, result.ok)
	testing.expect_value(t, result.text, "Accepted full-size audio")
	testing.expect_value(t, result.metrics["stt_seconds"], 10.0)
	fake.stop(&engine)
	testing.expect(t, strings.has_prefix(engine.request, "POST /v1/audio/transcriptions "))
	testing.expect(t, strings.contains(engine.request, string(clip)), "fake engine received the entire byte-exact WAV")
}
