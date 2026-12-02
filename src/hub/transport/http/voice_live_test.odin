package http

import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"
import "core:thread"
import voice "odin_test:hub/service/voice"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import r "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import bridge "odin_test:hub/service/bridge"
import project "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"

Voice_Wake_Fake :: struct {
	fixture: ^Coordinator_Wake_Fixture,
	launches: int,
	fail: bool,
}

voice_wake_fake_result :: proc(ctx: rawptr, cmd: project.Runtime_Command, timeout_ms: int) -> (string, bool, d.Domain_Error) {
	fake := (^Voice_Wake_Fake)(ctx)
	f := fake.fixture.f
	if jsonx.extract_string(cmd.body_json, "type", top_level_only = true, allocator = context.temp_allocator) != "launch_agent" ||
		!jsonx.extract_bool(cmd.body_json, "confirm_start", false, true) {
		return "", false, d.domain_error(.Validation_Failed, "expected ordinary confirmed start")
	}
	fake.launches += 1
	if fake.fail do return "", false, d.domain_error(.Bridge_Timeout, "fake bridge failed to start")
	row, found, err := r.agent_get_instance(&f.ag_repo, "inst_wake")
	if !found do return "", false, err
	defer d.agent_instance_destroy(&row)
	fresh, ready, mark_err := agent.mark_instance_start_success(&f.ag_svc, {
		kind = .Instance_Token, user_id = string(f.owner), agent_instance_id = row.agent_instance_id,
	}, row.run_count)
	if !ready do return "", false, mark_err
	defer d.agent_instance_destroy(&fresh)
	return strings.concatenate({`{"ok":true,"command_id":"`, cmd.command_id,
		`","payload":{"status":"succeeded","result":{"agent_instance_id":"inst_wake","expected_run_count":`,
		fmt.tprintf("%d", row.run_count), `,"process_pid":41,"runtime_status":"running"}}}`}), true, {}
}

voice_wake_scenario :: proc(t: ^testing.T, fixture: ^Coordinator_Wake_Fixture, fail: bool) {
	f := fixture.f
	fake := Voice_Wake_Fake{fixture = fixture, fail = fail}
	f.ag_svc.bridge_command_sink = {ctx = &fake, send_runtime_command_wait = voice_wake_fake_result}
	bs := bridge.new_bridge_service(&f.br_repo, &f.clock, &f.ids)
	h := Voice_Handlers{agents = &f.ag_svc, bridge_info = &bs, event_bus = f.ah.event_bus}
	auth := c.Auth_Context{kind = .Session, user_id = string(f.owner)}
	row, found, err := agent.get_instance(&f.ag_svc, auth, "inst_wake")
	if !testing.expect(t, found, err.message) do return
	defer d.agent_instance_destroy(&row)
	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, listen_err == nil) do return
	defer net.close(listener)
	address, endpoint_err := net.bound_endpoint(listener)
	if !testing.expect(t, endpoint_err == nil) do return
	peer, dial_err := net.dial_tcp(address)
	if !testing.expect(t, dial_err == nil) do return
	defer net.close(peer)
	socket, _, accept_err := net.accept_tcp(listener)
	if !testing.expect(t, accept_err == nil) do return
	defer net.close(socket)
	testing.expect_value(t, voice_live_wake(&h, auth, &row, socket), !fail)
	testing.expect_value(t, fake.launches, 1)
	reader := bridge_ws_reader_make(peer)
	defer bridge_ws_reader_destroy(&reader)
	first, first_ok, _ := bridge_ws_read_frame(&reader, time.Second)
	testing.expect(t, first_ok && strings.contains(first, `"phase":"waking"`), first)
	second, second_ok, _ := bridge_ws_read_frame(&reader, time.Second)
	testing.expect(t, second_ok && strings.contains(second, `"phase":"failed"` if fail else `"phase":"ready"`), second)
	if fail do testing.expect(t, strings.contains(second, string(fmt.tprint(d.Error_Code.Bridge_Timeout))))
	rows, list_err := r.content_list_messages(&fixture.content_repo, "chat_wake", f.owner, 10, "")
	testing.expect_value(t, list_err.code, d.Error_Code.None)
	testing.expect_value(t, len(rows), 0)
}

@(test)
voice_http_wake_uses_confirmed_start_and_streams_ready :: proc(t: ^testing.T) {
	start_http_run(t, proc(t: ^testing.T, f: ^Coordinator_Wake_Fixture) { voice_wake_scenario(t, f, false) })
}

@(test)
voice_http_wake_streams_failure_without_storing_chat :: proc(t: ^testing.T) {
	start_http_run(t, proc(t: ^testing.T, f: ^Coordinator_Wake_Fixture) { voice_wake_scenario(t, f, true) })
}

Voice_Relay_Test_Sockets :: struct {client, server: net.TCP_Socket}

voice_relay_test_pair :: proc(t: ^testing.T) -> (Voice_Relay_Test_Sockets, bool) {
	listener, le := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil) do return {}, false
	defer net.close(listener)
	addr, be := net.bound_endpoint(listener)
	if !testing.expect(t, be == nil) do return {}, false
	client, de := net.dial_tcp(addr)
	if !testing.expect(t, de == nil) do return {}, false
	server, _, ae := net.accept_tcp(listener)
	if !testing.expect(t, ae == nil) { net.close(client); return {}, false }
	return {client, server}, true
}

Voice_Relay_Test_Work :: struct {
	h: ^Voice_Handlers,
	call: voice.Call,
	socket: net.TCP_Socket,
}

voice_relay_test_work :: proc(raw: rawptr) {
	w := (^Voice_Relay_Test_Work)(raw)
	defer voice.call_socket_closed(&w.h.live.calls, w.call, time.now())
	voice_call_relay(w.h, {}, w.call, w.socket, {{type = c.VOICE_OPEN}, {}}, {"bridge", "bridge"})
}

@(test)
voice_http_relay_revokes_old_device_and_closes_both_directions :: proc(t: ^testing.T) {
	browser, b_ok := voice_relay_test_pair(t)
	if !b_ok do return
	defer net.close(browser.client)
	defer net.close(browser.server)
	speech, s_ok := voice_relay_test_pair(t)
	if !s_ok do return
	defer net.close(speech.client)
	defer net.close(speech.server)

	bridges: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&bridges)
	if !testing.expect(t, project.bridge_runtime_registry_mark_live(&bridges, "bridge", false, "")) do return
	project.bridge_runtime_registry_set_command_socket(&bridges, "bridge", speech.server)
	generation := project.bridge_runtime_registry_generation(&bridges, "bridge")

	h := Voice_Handlers{bridges = &bridges}
	voice.call_registry_init(&h.live.calls)
	h.live.sockets = make(map[string]^Voice_Live_Socket)
	defer voice_handlers_destroy(&h)

	now := time.now()
	desired := voice.Call{id = "call", owner = "user", agent_instance_id = "agent", device_id = "desktop"}
	row, _ := voice.call_select(&h.live.calls, desired, {}, now)
	attached, attached_ok := voice.call_attach(&h.live.calls, row.owner, row.id, row.device_id, row.epoch, now)
	if !testing.expect(t, attached_ok) do return

	work := Voice_Relay_Test_Work{&h, attached, browser.server}
	worker := thread.create_and_start_with_data(&work, voice_relay_test_work)
	if !testing.expect(t, worker != nil) do return
	defer {
		_ = net.shutdown(net.Any_Socket(browser.client), .Both)
		thread.join(worker)
		thread.destroy(worker)
	}
	stt := bridge_ws_reader_make(speech.client)
	defer bridge_ws_reader_destroy(&stt)
	first, received, _ := bridge_ws_read_frame(&stt, time.Second)
	defer delete(first)
	if !testing.expect(t, received && strings.contains(first, `"type":"voice_open"`), first) do return
	wire := jsonx.extract_string(first, "session_id", top_level_only = true, allocator = context.temp_allocator)
	response := strings.concatenate({`{"type":"voice_data","session_id":"`, wire, `","control":{"type":"voice_codec","codec":"pcm16"}}`}, context.temp_allocator)
	voice_live_from_bridge(&h, "bridge", generation-1, response)
	voice_live_from_bridge(&h, "bridge", generation, response)

	client := bridge_ws_reader_make(browser.client)
	defer bridge_ws_reader_destroy(&client)
	codec, got_codec, _ := bridge_ws_read_frame(&client, time.Second)
	defer delete(codec)
	testing.expect(t, got_codec && strings.contains(codec, `"codec":"pcm16"`), codec)
	desired.device_id = "phone"
	moved, result := voice.call_select(&h.live.calls, desired, {.Move, row.id, row.epoch}, time.now())
	testing.expect_value(t, result, voice.Call_Result.OK)

	revoked, got_revoked, _ := bridge_ws_read_frame(&client, time.Second)
	defer delete(revoked)
	testing.expect(t, got_revoked && strings.contains(revoked, `"type":"voice_device_revoked"`), revoked)
	closing, got_close, _ := bridge_ws_read_frame(&stt, time.Second)
	defer delete(closing)
	testing.expect(t, got_close && strings.contains(closing, `"type":"voice_close"`), closing)
	thread.join(worker)
	_, accepts_phone := voice.call_attach(&h.live.calls, row.owner, row.id, moved.device_id, moved.epoch, time.now())
	testing.expect(t, accepts_phone)
}
