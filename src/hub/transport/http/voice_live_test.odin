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
import ws "odin_test:lib/ws"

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

voice_wake_scenario :: proc(t: ^testing.T, fixture: ^Coordinator_Wake_Fixture, fail: bool, raced := false) {
	f := fixture.f
	fake := Voice_Wake_Fake{fixture = fixture, fail = fail}
	f.ag_svc.bridge_command_sink = {ctx = &fake, send_runtime_command_wait = voice_wake_fake_result}
	bs := bridge.new_bridge_service(&f.br_repo, &f.clock, &f.ids)
	h := Voice_Handlers{agents = &f.ag_svc, bridge_info = &bs, event_bus = f.ah.event_bus}
	auth := c.Auth_Context{kind = .Session, user_id = string(f.owner)}
	row, found, err := agent.get_instance(&f.ag_svc, auth, "inst_wake")
	if !testing.expect(t, found, err.message) do return
	defer d.agent_instance_destroy(&row)
	if raced {
		// Preserve the stale stopped snapshot while the separate Start action
		// completes against the same fake bridge.
		started, ok, start_err := agent.start_instance_confirmed(&f.ag_svc, auth, row.agent_instance_id, .User_Start)
		if !testing.expect(t, ok, start_err.message) do return
		defer d.agent_instance_destroy(&started)
	}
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
	split: bool,
}

voice_relay_test_work :: proc(raw: rawptr) {
	w := (^Voice_Relay_Test_Work)(raw)
	defer voice.call_socket_closed(&w.h.live.calls, w.call, time.now())
	targets := [2]string{"stt","tts"} if w.split else [2]string{"bridge","bridge"}
	voice_call_relay(w.h, {}, w.call, w.socket, {{type = c.VOICE_OPEN}, {type = c.VOICE_OPEN}}, targets)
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

	work := Voice_Relay_Test_Work{&h, attached, browser.server, false}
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

@(test)
voice_http_wake_joins_a_concurrent_confirmed_start :: proc(t: ^testing.T) {
	start_http_run(t, proc(t: ^testing.T, f: ^Coordinator_Wake_Fixture) { voice_wake_scenario(t, f, false, true) })
}

@(test)
voice_http_stt_backpressure_rejects_early_capture_and_allows_retry :: proc(t: ^testing.T) {
	browser, ok := voice_relay_test_pair(t)
	if !ok do return
	defer net.close(browser.client)
	defer net.close(browser.server)
	h := Voice_Handlers{}
	voice.call_registry_init(&h.live.calls)
	defer voice_handlers_destroy(&h)
	io := Voice_Live_IO{allocator = context.allocator, pending_utterance = strings.clone("first")}
	defer {
		delete(io.pending_utterance)
		delete(io.rejected_utterance)
		delete(io.active_utterance)
	}
	now := time.now()
	row, _ := voice.call_select(&h.live.calls, {id="call", owner="user", device_id="tab"}, {}, now)
	call, attached := voice.call_attach(&h.live.calls, row.owner, row.id, row.device_id, row.epoch, now)
	if !testing.expect(t, attached) do return
	reader := bridge_ws_reader_make(browser.client)
	defer bridge_ws_reader_destroy(&reader)

	testing.expect(t, voice_live_up(&h, call, browser.server, "wire", &io, `{"type":"speech.start","utterance_id":"second"}`, now))
	refusal, received, _ := bridge_ws_read_frame(&reader, time.Second)
	defer delete(refusal)
	testing.expect(t, received && strings.contains(refusal, "speech.busy"))
	testing.expect(t, io.rejected_utterance == "second" && io.pending_utterance == "first")
	testing.expect(t, voice_live_up(&h, call, browser.server, "wire", &io, `{"type":"speech.discard","utterance_id":"second"}`, now))
	testing.expect(t, voice_live_down(&h, call, browser.server, &io, `{"type":"voice_data","control":{"type":"speech.ready","utterance_id":"first"}}`, now))
	ready, ready_ok, _ := bridge_ws_read_frame(&reader, time.Second)
	defer delete(ready)
	testing.expect(t, ready_ok && strings.contains(ready, "speech.ready"))
	testing.expect_value(t, io.pending_utterance, "")
	// No bridge is bound in this fixture, so the transport write fails.
	_ = voice_live_up(&h, call, browser.server, "wire", &io, `{"type":"speech.start","utterance_id":"second"}`, now)
	testing.expect_value(t, io.active_utterance, "second")
}

@(test)
voice_http_split_bridge_roles_refuse_wrong_sender_and_close_both :: proc(t: ^testing.T) {
	browser, b_ok := voice_relay_test_pair(t)
	if !b_ok do return
	defer net.close(browser.client)
	defer net.close(browser.server)
	stt, s_ok := voice_relay_test_pair(t)
	if !s_ok do return
	defer net.close(stt.client)
	defer net.close(stt.server)
	tts, t_ok := voice_relay_test_pair(t)
	if !t_ok do return
	defer net.close(tts.client)
	defer net.close(tts.server)
	bridges: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&bridges)
	for end, i in ([2]Voice_Relay_Test_Sockets{stt,tts}) {
		id := "stt" if i == 0 else "tts"
		if !testing.expect(t, project.bridge_runtime_registry_mark_live(&bridges, id, false, "")) do return
		project.bridge_runtime_registry_set_command_socket(&bridges, id, end.server)
	}
	h := Voice_Handlers{bridges = &bridges}
	voice.call_registry_init(&h.live.calls)
	h.live.sockets = make(map[string]^Voice_Live_Socket)
	defer voice_handlers_destroy(&h)
	now := time.now()
	row, _ := voice.call_select(&h.live.calls, {id="call", owner="user", device_id="tab"}, {}, now)
	call, attached := voice.call_attach(&h.live.calls, row.owner, row.id, row.device_id, row.epoch, now)
	if !testing.expect(t, attached) do return
	work := Voice_Relay_Test_Work{h = &h, call = call, socket = browser.server, split = true}
	worker := thread.create_and_start_with_data(&work, voice_relay_test_work)
	if !testing.expect(t, worker != nil) do return
	defer {
		_ = net.shutdown(net.Any_Socket(browser.client), .Both)
		thread.join(worker)
		thread.destroy(worker)
	}
	readers := [3]Bridge_WS_Reader{bridge_ws_reader_make(stt.client), bridge_ws_reader_make(tts.client), bridge_ws_reader_make(browser.client)}
	defer for &rdr in readers do bridge_ws_reader_destroy(&rdr)
	wire := ""
	for i in 0..<2 {
		open, received, _ := bridge_ws_read_frame(&readers[i], time.Second)
		defer delete(open)
		if !testing.expect(t, received && strings.contains(open, `"type":"voice_open"`), open) do return
		wire = jsonx.extract_string(open, "session_id", top_level_only=true, allocator=context.temp_allocator)
	}
	stt_gen := project.bridge_runtime_registry_generation(&bridges, "stt")
	tts_gen := project.bridge_runtime_registry_generation(&bridges, "tts")
	// Hold the first response until the browser has attempted a second
	// capture. Neither its start nor its speculative audio may reach STT.
	testing.expect(t, write_ws_text_frame(browser.client, `{"type":"speech.start","utterance_id":"first"}`))
	testing.expect(t, write_ws_text_frame(browser.client, `{"type":"speech.end","utterance_id":"first"}`))
	for kind in ([2]string{"speech.start","speech.end"}) {
		raw, got, _ := bridge_ws_read_frame(&readers[0], time.Second)
		defer delete(raw)
		testing.expect(t, got && strings.contains(raw, kind) && strings.contains(raw, "first"), raw)
	}
	testing.expect(t, write_ws_text_frame(browser.client, `{"type":"speech.start","utterance_id":"second"}`))
	busy, busy_ok, _ := bridge_ws_read_frame(&readers[2], time.Second)
	defer delete(busy)
	testing.expect(t, busy_ok && strings.contains(busy, "speech.busy") && strings.contains(busy, "second"), busy)
	// Socket write uses the reader's binary frame shape. The packet sequence
	// still advances even though the rejected capture is deliberately ignored.
	early := [6]byte{c.VOICE_UP_TAG,0,0,0,0,42}
	testing.expect_value(t, ws.write_server_opcode(browser.client, 2, string(early[:]), false), ws.Text_Write_Result.Ok)
	testing.expect(t, write_ws_text_frame(browser.client, `{"type":"speech.discard","utterance_id":"second"}`))

	transcript := fmt.tprintf(`{{"type":"voice_data","session_id":"%s","control":{{"type":"transcript.final","utterance_id":"first","text":"stt only"}}}}`, wire)
	forged := fmt.tprintf(`{{"type":"voice_data","session_id":"%s","control":{{"type":"voice_device_revoked"}}}}`, wire)
	wrong_bridge, _ := strings.replace_all(transcript, "stt only", "wrong bridge", context.temp_allocator)
	voice_live_from_bridge(&h, "tts", tts_gen, wrong_bridge)
	voice_live_from_bridge(&h, "stt", stt_gen, forged)
	voice_live_from_bridge(&h, "stt", stt_gen, transcript)
	final, final_ok, _ := bridge_ws_read_frame(&readers[2], time.Second)
	defer delete(final)
	testing.expect(t, final_ok && strings.contains(final, "stt only"), final)
	ready := fmt.tprintf(`{{"type":"voice_data","session_id":"%s","control":{{"type":"speech.ready","utterance_id":"first"}}}}`, wire)
	voice_live_from_bridge(&h, "stt", stt_gen, ready)
	ready_reply, ready_ok, _ := bridge_ws_read_frame(&readers[2], time.Second)
	defer delete(ready_reply)
	testing.expect(t, ready_ok && strings.contains(ready_reply, "speech.ready"), ready_reply)
	testing.expect(t, write_ws_text_frame(browser.client, `{"type":"speech.start","utterance_id":"second"}`))
	accepted, accepted_ok, _ := bridge_ws_read_frame(&readers[0], time.Second)
	defer delete(accepted)
	testing.expect(t, accepted_ok && strings.contains(accepted, "speech.start") && strings.contains(accepted, "second"), accepted)

	refusal := fmt.tprintf(`{{"type":"voice_close","session_id":"%s","control":{{"type":"error","error":"voice_bridge_capacity"}}}}`, wire)
	voice_live_from_bridge(&h, "tts", tts_gen, refusal)
	failure, failure_ok, _ := bridge_ws_read_frame(&readers[2], time.Second)
	defer delete(failure)
	testing.expect(t, failure_ok && strings.contains(failure, "voice_bridge_capacity"), failure)
	for i in 0..<2 {
		close, closed, _ := bridge_ws_read_frame(&readers[i], time.Second)
		defer delete(close)
		testing.expect(t, closed && strings.contains(close, `"type":"voice_close"`), close)
	}
}
