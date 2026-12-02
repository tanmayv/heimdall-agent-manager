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
