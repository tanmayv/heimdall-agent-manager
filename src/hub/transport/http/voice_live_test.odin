package http

import "core:fmt"
import "core:mem/virtual"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"
import "core:thread"
import voice "odin_test:hub/service/voice"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import r "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import bridge "odin_test:hub/service/bridge"
import project "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"
import ws "odin_test:lib/ws"

@(test)
voice_http_call_refuses_running_pty_agent :: proc(t: ^testing.T) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	f := wire_setup(t, "voice_live_pty")
	defer wire_teardown(f)
	// Freeze the transport on the running instance. Admission must refuse it
	// before looking up a voice profile or contacting a bridge.
	ok := sqlite.exec(&f.conn, fmt.tprintf("UPDATE agent_instances SET runtime_transport = 'pty' WHERE agent_instance_id = '%s';", f.instance_id))
	if !testing.expect(t, ok) do return

	h := Voice_Handlers{auth = &f.auth_svc, agents = &f.ag_svc}
	body := strings.concatenate({`{"agent_instance_id":"`, f.instance_id, `","device_id":"desktop","action":"start"}`})
	req := wire_cookie_request(f, "POST", "/api/v1/voice/sessions", body)
	resp := voice_call_post(&h, req)
	testing.expectf(t, resp.status == 409, "expected HTTP Conflict for %s, got %d: %s", req.body, resp.status, resp.body)
	testing.expect(t, strings.contains(resp.body, `"code":"conflict"`), resp.body)
	testing.expect(t, strings.contains(resp.body, `"message":"live calls require an ACP agent"`), resp.body)
}

Voice_Wake_Fake :: struct {
	fixture: ^Coordinator_Wake_Fixture,
	launches: int,
	fail: bool,
	drop_ready: Maybe(net.TCP_Socket),
	allow_finish: Maybe(net.TCP_Socket),
	dropped: bool,
}

voice_wake_fake_result :: proc(ctx: rawptr, cmd: project.Runtime_Command, timeout_ms: int) -> (string, bool, d.Domain_Error) {
	fake := (^Voice_Wake_Fake)(ctx)
	f := fake.fixture.f
	if jsonx.extract_string(cmd.body_json, "type", top_level_only = true, allocator = context.temp_allocator) != "launch_agent" ||
		!jsonx.extract_bool(cmd.body_json, "confirm_start", false, true) {
		return "", false, d.domain_error(.Validation_Failed, "expected ordinary confirmed start")
	}
	fake.launches += 1
	if gate, waits := fake.allow_finish.?; waits {
		gate_byte: [1]byte
		_, _ = net.recv_tcp(gate, gate_byte[:])
	}
	if fake.fail do return "", false, d.domain_error(.Bridge_Timeout, "fake bridge failed to start")
	row, found, err := r.agent_get_instance(&f.ag_repo, "inst_wake")
	if !found do return "", false, err
	defer d.agent_instance_destroy(&row)
	_, ready, mark_err := agent.mark_instance_start_success(&f.ag_svc, {
		kind = .Instance_Token, user_id = string(f.owner), agent_instance_id = row.agent_instance_id,
	}, row.run_count)
	if !ready do return "", false, mark_err
	if socket, drop := fake.drop_ready.?; drop {
		// The upgrade and waking status have already been sent. Make the
		// ready write fail deterministically before returning a successful start.
		fake.dropped = net.shutdown(net.Any_Socket(socket), .Send) == nil
	}
	return strings.concatenate({`{"ok":true,"command_id":"`, cmd.command_id,
		`","payload":{"status":"succeeded","result":{"agent_instance_id":"inst_wake","expected_run_count":`,
		fmt.tprintf("%d", row.run_count), `,"process_pid":41,"runtime_status":"running"}}}`}), true, {}
}

Voice_Live_Wake_Result :: enum { Ready, Start_Failed, Attachment_Lost }

// Synchronous driver for the isolated launch/status contract tests.
voice_live_wake :: proc(h: ^Voice_Handlers, auth: c.Auth_Context, inst: ^d.Agent_Instance, socket: net.TCP_Socket, call: voice.Call = {}) -> Voice_Live_Wake_Result {
	status := voice_live_wake_status(h, auth, inst)
	if status.phase == "waking" {
		if !voice_live_json(socket, status) do return .Attachment_Lost
		job := Voice_Wake_Job{h = h, auth = auth, inst = inst, call = call}
		defer voice_live_wake_job_destroy(&job)
		voice_live_start(&job)
		voice_live_wake_result(&status, &job)
		if status.phase == "failed" {
			_ = voice_live_json(socket, status)
			return .Start_Failed
		}
		return .Ready if voice_live_json(socket, status) else .Attachment_Lost
	}
	return .Ready if voice_live_json(socket, status) else .Attachment_Lost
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
	expected := Voice_Live_Wake_Result.Start_Failed if fail else Voice_Live_Wake_Result.Ready
	testing.expect_value(t, voice_live_wake(&h, auth, &row, socket), expected)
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

voice_wake_ready_loss_scenario :: proc(t: ^testing.T, fixture: ^Coordinator_Wake_Fixture) {
	f := fixture.f
	browser, pair_ok := voice_relay_test_pair(t)
	if !pair_ok do return
	defer net.close(browser.client)
	defer net.close(browser.server)
	fake := Voice_Wake_Fake{fixture = fixture, drop_ready = browser.server}
	f.ag_svc.bridge_command_sink = {ctx = &fake, send_runtime_command_wait = voice_wake_fake_result}

	repos := r.Repositories{bridges = f.br_repo, voice = sqlite.new_voice_repository(&f.conn)}
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory
	factory := sqlite.new_unit_of_work_factory(&factory_impl, &f.conn, &repos)
	{
		uow, began, begin_err := r.unit_of_work_begin(&factory)
		if !testing.expect(t, began, begin_err.message) do return
		defer r.unit_of_work_rollback(&uow)
		repo := uow.repos.voice
		for id, i in ([2]string{"stt", "tts"}) {
			protocol := c.VOICE_STT_ELEVENLABS if i == 0 else "elevenlabs-stream-input"
			put_err := repo.put(repo.ctx, {id = id, owner_user_id = string(f.owner),
				config = {name = id, kind = id, protocol = protocol, location = {
					kind = "bridge", bridge_id = f.bridge_pin, scheme = "http", host = "127.0.0.1", port = 8770}}}, true)
			if !testing.expect(t, put_err.code == .None, put_err.message) do return
		}
		profile := voice.profile_defaults()
		profile.enabled, profile.stt_provider_id, profile.tts_provider_id = true, "stt", "tts"
		profile_err := repo.profile_put(repo.ctx, string(f.owner), profile)
		if !testing.expect(t, profile_err.code == .None, profile_err.message) do return
		committed, commit_err := r.unit_of_work_commit(&uow)
		if !testing.expect(t, committed, commit_err.message) do return
	}
	bs := bridge.new_bridge_service(&f.br_repo, &f.clock, &f.ids)
	user := User_Handlers{auth = &f.auth_svc}
	h := Voice_Handlers{agents = &f.ag_svc, bridge_info = &bs, event_bus = f.ah.event_bus,
		factory = &factory, user = &user, bridges = &fixture.registry}
	voice.call_registry_init(&h.live.calls)
	h.live.sockets = make(map[string]^Voice_Live_Socket)
	defer voice_handlers_destroy(&h)
	pending, result := voice.call_select(&h.live.calls, {id = "call", owner = string(f.owner), agent_instance_id = "inst_wake",
		device_id = "desktop", stt_provider_id = "stt", tts_provider_id = "tts", stt_bridge_id = f.bridge_pin,
		tts_bridge_id = f.bridge_pin}, {}, time.now())
	if !testing.expect_value(t, result, voice.Call_Result.OK) do return

	req := wire_cookie_request(f, "GET", "/api/v1/voice/sessions/call", "")
	req.query = fmt.tprintf("device_id=desktop&epoch=%d", pending.epoch)
	headers := make([dynamic]c.HTTP_Header, context.temp_allocator)
	append(&headers, ..req.headers)
	append(&headers, c.HTTP_Header{"Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="})
	req.headers = headers[:]
	voice_call_ws(&h, req, browser.server)

	_ = net.shutdown(net.Any_Socket(browser.server), .Send)
	wire := make([dynamic]byte, context.temp_allocator)
	for {
		chunk: [512]byte
		n, err := net.recv_tcp(browser.client, chunk[:])
		if err != nil || n == 0 do break
		append(&wire, ..chunk[:n])
	}
	response := string(wire[:])
	if !testing.expect(t, strings.has_prefix(response, "HTTP/1.1 101") &&
		strings.contains(response, `"phase":"waking"`), response) {
		return
	}
	testing.expect(t, !strings.contains(response, `"phase":"ready"`))

	testing.expect_value(t, fake.launches, 1)
	testing.expect(t, fake.dropped, "fake bridge must cut the socket after marking the agent ready")
	paused, found := voice.call_snapshot(&h.live.calls, pending.owner, pending.id, time.now())
	if !testing.expect(t, found) do return
	if !testing.expect_value(t, paused.state, voice.Call_State.Paused) do return
	testing.expect_value(t, paused.socket, u64(0))
	resumed, ok := voice.call_attach(&h.live.calls, paused.owner, paused.id, paused.device_id, pending.epoch, time.time_add(paused.paused, time.Minute))
	testing.expect(t, ok, "the same device and epoch can resume inside the grace window")
	testing.expect_value(t, resumed.state, voice.Call_State.Active)
}

@(test)
voice_http_wake_ready_write_loss_pauses_and_resumes :: proc(t: ^testing.T) {
	start_http_run(t, voice_wake_ready_loss_scenario)
}

Voice_Relay_Test_Work :: struct {
	h: ^Voice_Handlers,
	call: voice.Call,
	socket: net.TCP_Socket,
	split: bool,
	inst: ^d.Agent_Instance,
}

voice_relay_test_work :: proc(raw: rawptr) {
	w := (^Voice_Relay_Test_Work)(raw)
	defer voice.call_socket_closed(&w.h.live.calls, w.call, time.now())
	targets := [2]string{"stt","tts"} if w.split else [2]string{"bridge","bridge"}
	auth := c.Auth_Context{kind = .Session, user_id = w.call.owner}
	voice_call_relay(w.h, auth, w.call, w.socket, {{type = c.VOICE_OPEN}, {type = c.VOICE_OPEN}}, targets, w.inst)
}

@(test)
voice_http_relay_revokes_previous_epoch_when_moved_to_another_agent :: proc(t: ^testing.T) {
	voice_http_relay_move_scenario(t, false)
}

@(test)
voice_http_relay_announces_agent_move_on_the_same_device :: proc(t: ^testing.T) {
	voice_http_relay_move_scenario(t, true)
}

voice_http_relay_move_scenario :: proc(t: ^testing.T, by_agent: bool) {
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
	desired := voice.Call{id = "call", owner = "user", agent_instance_id = "atlas", conversation_id = "chat_atlas", device_id = "desktop"}
	row, _ := voice.call_select(&h.live.calls, desired, {}, now)
	attached, attached_ok := voice.call_attach(&h.live.calls, row.owner, row.id, row.device_id, row.epoch, now)
	if !testing.expect(t, attached_ok) do return

	work := Voice_Relay_Test_Work{h = &h, call = attached, socket = browser.server}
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
	desired.agent_instance_id, desired.conversation_id, desired.agent_name = "scout", "chat_scout", "Scout"
	if !by_agent do desired.device_id = "phone"
	moved, result := voice.call_select(&h.live.calls, desired, {.Move, row.id, row.epoch, "atlas" if by_agent else ""}, time.now())
	testing.expect_value(t, result, voice.Call_Result.OK)

	revoked, got_revoked, _ := bridge_ws_read_frame(&client, time.Second)
	defer delete(revoked)
	if by_agent {
		testing.expect(t, got_revoked && strings.contains(revoked, `"type":"voice_call_moved"`) &&
			strings.contains(revoked, `"agent_name":"Scout"`) && strings.contains(revoked, `"conversation_id":"chat_scout"`), revoked)
	} else {
		testing.expect(t, got_revoked && strings.contains(revoked, `"type":"voice_device_revoked"`), revoked)
	}
	closing, got_close, _ := bridge_ws_read_frame(&stt, time.Second)
	defer delete(closing)
	testing.expect(t, got_close && strings.contains(closing, `"type":"voice_close"`), closing)
	thread.join(worker)
	next, accepts_phone := voice.call_attach(&h.live.calls, row.owner, row.id, moved.device_id, moved.epoch, time.now())
	if !testing.expect(t, accepts_phone) do return
	testing.expect_value(t, next.agent_instance_id, "scout")
	testing.expect_value(t, next.conversation_id, "chat_scout")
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
voice_http_speech_commit_errors_normalize_legacy_bridge_envelopes :: proc(t: ^testing.T) {
	browser, ok := voice_relay_test_pair(t)
	if !ok do return
	defer net.close(browser.client)
	defer net.close(browser.server)
	h := Voice_Handlers{}
	voice.call_registry_init(&h.live.calls)
	defer voice_handlers_destroy(&h)
	io := Voice_Live_IO{allocator = context.allocator, pending_utterance = strings.clone("first")}
	defer delete(io.pending_utterance)
	now := time.now()
	row, _ := voice.call_select(&h.live.calls, {id="call", owner="user", device_id="tab"}, {}, now)
	call, attached := voice.call_attach(&h.live.calls, row.owner, row.id, row.device_id, row.epoch, now)
	if !testing.expect(t, attached) do return
	reader := bridge_ws_reader_make(browser.client)
	defer bridge_ws_reader_destroy(&reader)
	cases := [?]struct{wire, code: string}{
		{`"response too large"`, "voice_speech_response_limit"},
		{`"voice_realtime_commit_failed"`, "voice_realtime_commit_failed"},
		{`"voice_elevenlabs_provider_error: private-provider-text"`, "voice_elevenlabs_provider_error"},
		{`"voice_private_provider_text"`, "voice_speech_failed"},
		{`""`, "voice_speech_failed"},
	}
	for row in cases {
		payload := fmt.tprintf(`{{"type":"voice_data","control":{{"type":"error","error":%s}}}}`, row.wire)
		if !testing.expect(t, voice_live_down(&h, call, browser.server, &io, payload, now)) do return
		frame, received, _ := bridge_ws_read_frame(&reader, time.Second)
		defer delete(frame)
		want := fmt.tprintf(`"error":"%s"`, row.code)
		testing.expect(t, received && strings.contains(frame, `"type":"error"`) &&
			strings.contains(frame, want) && !strings.contains(frame, "private-provider-text"), frame)
	}
	testing.expect(t, voice_live_down(&h, call, browser.server, &io,
		`{"type":"voice_data","control":{"type":"speech.ready","utterance_id":"first","error":"private-provider-text"}}`, now))
	ready, received, _ := bridge_ws_read_frame(&reader, time.Second)
	defer delete(ready)
	testing.expect(t, received && strings.contains(ready, `"error":"voice_stt_failed"`) &&
		!strings.contains(ready, "private-provider-text"), ready)
	testing.expect_value(t, io.pending_utterance, "")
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
voice_wake_tts_before_launch_scenario :: proc(t: ^testing.T, fixture: ^Coordinator_Wake_Fixture) {
	f := fixture.f
	browser, browser_ok := voice_relay_test_pair(t)
	if !browser_ok do return
	defer net.close(browser.client)
	defer net.close(browser.server)
	speech, speech_ok := voice_relay_test_pair(t)
	if !speech_ok do return
	defer net.close(speech.client)
	defer net.close(speech.server)
	gate, gate_ok := voice_relay_test_pair(t)
	if !gate_ok do return
	defer net.close(gate.client)
	defer net.close(gate.server)
	fake := Voice_Wake_Fake{fixture = fixture, fail = true, allow_finish = gate.server}
	f.ag_svc.bridge_command_sink = {ctx = &fake, send_runtime_command_wait = voice_wake_fake_result}
	bs := bridge.new_bridge_service(&f.br_repo, &f.clock, &f.ids)
	auth := c.Auth_Context{kind = .Session, user_id = string(f.owner)}
	inst, found, _ := agent.get_instance(&f.ag_svc, auth, "inst_wake")
	if !testing.expect(t, found) do return
	defer d.agent_instance_destroy(&inst)
	bridges: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&bridges)
	if !testing.expect(t, project.bridge_runtime_registry_mark_live(&bridges, "bridge", false, "")) do return
	project.bridge_runtime_registry_set_command_socket(&bridges, "bridge", speech.server)
	gen := project.bridge_runtime_registry_generation(&bridges, "bridge")
	h := Voice_Handlers{agents = &f.ag_svc, bridge_info = &bs, event_bus = f.ah.event_bus, bridges = &bridges}
	voice.call_registry_init(&h.live.calls)
	h.live.sockets = make(map[string]^Voice_Live_Socket)
	defer voice_handlers_destroy(&h)
	now := time.now()
	row, _ := voice.call_select(&h.live.calls, {id = "call", owner = auth.user_id, agent_instance_id = inst.agent_instance_id, device_id = "tab"}, {}, now)
	call, attached := voice.call_attach(&h.live.calls, row.owner, row.id, row.device_id, row.epoch, now)
	if !testing.expect(t, attached) do return
	work := Voice_Relay_Test_Work{h = &h, call = call, socket = browser.server, inst = &inst}
	worker := thread.create_and_start_with_data(&work, voice_relay_test_work)
	if !testing.expect(t, worker != nil) do return
	defer {
		_ = net.shutdown(net.Any_Socket(gate.client), .Both)
		_ = net.shutdown(net.Any_Socket(browser.client), .Both)
		thread.join(worker)
		thread.destroy(worker)
	}
	tts, client := bridge_ws_reader_make(speech.client), bridge_ws_reader_make(browser.client)
	defer bridge_ws_reader_destroy(&tts)
	defer bridge_ws_reader_destroy(&client)
	opened, received, _ := bridge_ws_read_frame(&tts, time.Second)
	defer delete(opened)
	if !testing.expect(t, received && strings.contains(opened, "voice_open"), opened) do return
	wire := jsonx.extract_string(opened, "session_id", top_level_only=true, allocator=context.temp_allocator)
	waking, waking_ok, _ := bridge_ws_read_frame(&client, time.Second)
	defer delete(waking)
	if !testing.expect(t, waking_ok && strings.contains(waking, `"phase":"waking"`), waking) do return
	testing.expect(t, write_ws_text_frame(browser.client, `{"type":"tts.text","turn_id":"status","turn_seq":1,"text":"Waking up.","final":true}`))
	status, got_status, _ := bridge_ws_read_frame(&tts, time.Second)
	defer delete(status)
	if !testing.expect(t, got_status && strings.contains(status, "Waking up."), status) do return
	audio := fmt.tprintf(`{{"type":"voice_data","session_id":"%s","stream":"down","turn_id":"status","turn_seq":1,"data_b64":"AAABAA=="}}`, wire)
	voice_live_from_bridge(&h, "bridge", gen, audio)
	heard, got_audio, _ := bridge_ws_read_frame(&client, time.Second)
	defer delete(heard)
	testing.expect(t, got_audio && client.last_opcode == 2 && len(heard) == 9, "status audio reached the browser before launch completed")

	_ = net.shutdown(net.Any_Socket(gate.client), .Send)
	failed, failed_ok, _ := bridge_ws_read_frame(&client, 2*time.Second)
	defer delete(failed)
	if !testing.expect(t, failed_ok && strings.contains(failed, `"phase":"failed"`), failed) do return
	testing.expect(t, write_ws_text_frame(browser.client, `{"type":"tts.text","turn_id":"failure","turn_seq":2,"text":"Could not start.","final":true}`))
	failure_tts, failure_tts_ok, _ := bridge_ws_read_frame(&tts, time.Second)
	defer delete(failure_tts)
	testing.expect(t, failure_tts_ok && strings.contains(failure_tts, "Could not start."), failure_tts)
	testing.expect(t, write_ws_text_frame(browser.client, `{"type":"hangup"}`))
	closing, closing_ok, _ := bridge_ws_read_frame(&tts, time.Second)
	defer delete(closing)
	testing.expect(t, closing_ok && strings.contains(closing, "voice_close"), closing)
	rows, _ := r.content_list_messages(&fixture.content_repo, "chat_wake", f.owner, 10, "")
	testing.expect_value(t, len(rows), 0)
}

@(test)
voice_http_status_audio_runs_before_wake_and_failure_can_finish :: proc(t: ^testing.T) {
	start_http_run(t, voice_wake_tts_before_launch_scenario)
}

@(test)
voice_http_debug_relay_requires_opt_in_and_matching_bridge_role :: proc(t: ^testing.T) {
	h: Voice_Handlers
	h.live.sockets = make(map[string]^Voice_Live_Socket)
	defer delete(h.live.sockets)
	conn := Voice_Live_Socket{stt_bridge = "stt", tts_bridge = "tts", stt_generation = 1, tts_generation = 2,
		allocator = context.allocator}
	h.live.sockets["wire"] = &conn
	defer {
		for frame in conn.inbox do delete(frame.raw)
		delete(conn.inbox)
	}
	trace := `{"type":"voice_data","session_id":"wire","control":{"type":"debug.tts","stage":"filter_before","text":"private reply"}}`
	voice_live_from_bridge(&h, "tts", 2, trace)
	testing.expect_value(t, len(conn.inbox), 0)
	conn.debug_report = true
	voice_live_from_bridge(&h, "stt", 1, trace)
	voice_live_from_bridge(&h, "tts", 1, trace)
	testing.expect_value(t, len(conn.inbox), 0)
	voice_live_from_bridge(&h, "tts", 2, trace)
	if !testing.expect_value(t, len(conn.inbox), 1) do return
	testing.expect_value(t, conn.inbox[0].raw, trace)
	conn.bytes = VOICE_RELAY_CAP / 4
	voice_live_from_bridge(&h, "tts", 2, trace)
	testing.expect_value(t, len(conn.inbox), 1)
	testing.expect(t, !conn.failed, "diagnostic overflow must not end the call")
}

voice_http_test_audio_frame :: proc(turn := "turn", turn_seq := u64(5)) -> string {
	// One full 4 KiB PCM frame, encoded the same way as the bridge wire frame.
	pcm := strings.repeat("AAAA", 1365, context.temp_allocator)
	return fmt.tprintf(`{{"type":"voice_data","session_id":"wire","stream":"down","turn_id":"%s","turn_seq":%d,"data_b64":"%sAA=="}}`, turn, turn_seq, pcm)
}

@(test)
voice_http_tts_congestion_preserves_controls_and_call :: proc(t: ^testing.T) {
	h: Voice_Handlers
	h.live.sockets = make(map[string]^Voice_Live_Socket)
	defer delete(h.live.sockets)
	conn := Voice_Live_Socket{stt_bridge = "stt", tts_bridge = "tts", stt_generation = 1, tts_generation = 2,
		allocator = context.allocator}
	h.live.sockets["wire"] = &conn
	defer {
		for frame in conn.inbox do delete(frame.raw)
		delete(conn.inbox)
	}
	segment := `{"type":"voice_data","session_id":"wire","control":{"type":"tts.segment","turn_id":"turn","turn_seq":5}}`
	transcript := strings.repeat("x", 4096, context.temp_allocator)
	final := fmt.tprintf(`{{"type":"voice_data","session_id":"wire","control":{{"type":"transcript.final","text":"%s","utterance_id":"utt"}}}}`, transcript)
	ready := `{"type":"voice_data","session_id":"wire","control":{"type":"speech.ready","utterance_id":"utt"}}`
	end := `{"type":"voice_data","session_id":"wire","control":{"type":"tts.turn.end","turn_id":"turn","turn_seq":5}}`
	audio := voice_http_test_audio_frame()
	voice_live_from_bridge(&h, "tts", 2, segment)
	for _ in 0..<64 do voice_live_from_bridge(&h, "tts", 2, audio)
	voice_live_from_bridge(&h, "stt", 1, final)
	voice_live_from_bridge(&h, "stt", 1, ready)
	voice_live_from_bridge(&h, "tts", 2, end)
	testing.expect(t, conn.bytes <= VOICE_RELAY_CAP, "stalled browser must not grow the queue")
	if !testing.expect(t, !conn.failed, "PCM congestion must not fail the call") do return

	expected := [?]string{segment, final, ready, end}
	control_index, audio_count := 0, 0
	for {
		raw, ok := voice_live_dequeue(&h, &conn, context.temp_allocator)
		if !testing.expect(t, ok) || raw == "" do break
		if raw == audio {
			testing.expect_value(t, control_index, 1)
			audio_count += 1
		} else {
			if !testing.expect(t, control_index < len(expected)) do return
			testing.expect_value(t, raw, expected[control_index])
			control_index += 1
		}
	}
	testing.expect_value(t, control_index, len(expected))
	testing.expect_value(t, audio_count, (VOICE_RELAY_CAP-len(segment))/len(audio)-1)
	testing.expect_value(t, conn.bytes, 0)

	next_turn := voice_http_test_audio_frame("next", 6)
	voice_live_from_bridge(&h, "tts", 2, next_turn)
	raw, ok := voice_live_dequeue(&h, &conn, context.temp_allocator)
	testing.expect(t, ok && raw == next_turn, "same call relays the next turn after the stall clears")
}

@(test)
voice_http_tts_multimegabyte_bursts_stay_lossless_when_drained :: proc(t: ^testing.T) {
	h: Voice_Handlers
	h.live.sockets = make(map[string]^Voice_Live_Socket)
	defer delete(h.live.sockets)
	conn := Voice_Live_Socket{tts_bridge = "tts", tts_generation = 2, allocator = context.allocator}
	h.live.sockets["wire"] = &conn
	defer {
		for frame in conn.inbox do delete(frame.raw)
		delete(conn.inbox)
	}
	audio := voice_http_test_audio_frame()
	// A 64 KiB bridge write budget fits eleven of these wire records.
	// Two coalesced bursts fit the 128 KiB Hub cap. Repeat for >4 MiB
	// of PCM and prove admission/dequeue does not accumulate byte debt.
	for _ in 0..<50 {
		for _ in 0..<22 do voice_live_from_bridge(&h, "tts", 2, audio)
		if !testing.expect_value(t, conn.bytes, 22*len(audio)) do return
		for _ in 0..<22 {
			raw, ok := voice_live_dequeue(&h, &conn, context.temp_allocator)
			if !testing.expect(t, ok && raw == audio, "full browser drain must receive every audio frame") do return
		}
		if !testing.expect_value(t, conn.bytes, 0) do return
	}
	testing.expect(t, !conn.failed && !conn.overload_logged)
}
