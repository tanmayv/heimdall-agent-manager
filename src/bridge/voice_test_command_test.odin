package main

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
