package http

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "core:time"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import r "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import project "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"
import voice "odin_test:hub/service/voice"

voice_transfer_request :: proc(f: ^wire_fixture, sender: string, input: c.Voice_Transfer_Input) -> Response {
	wire, _ := json.marshal(struct {agent_instance_id: string, params: c.Voice_Transfer_Input}{sender, input}, allocator = context.temp_allocator)
	req := wire_agent_request(f, "voice/transfer", string(wire))
	req.path = "/api/v1/agent-actions/voice/transfer"
	headers := f.agent_headers
	headers[1].value = strings.concatenate({"hit_", sender}, context.temp_allocator)
	req.headers = headers[:]
	return agent_action_voice_transfer(&f.ah, req)
}

Voice_Transfer_Notice_Observer :: struct {
	fixture: ^Coordinator_Wake_Fixture,
	h: ^Voice_Handlers,
	owner: string,
	notice_epoch: u64,
}

voice_transfer_observe_notice :: proc(ctx: rawptr, cmd: project.Runtime_Command) -> (bool, d.Domain_Error) {
	observer := (^Voice_Transfer_Notice_Observer)(ctx)
	if jsonx.extract_string(cmd.body_json, "type", top_level_only = true, allocator = context.temp_allocator) == "notify_agent_message" {
		target := jsonx.extract_string(cmd.body_json, "agent_instance_id", top_level_only = true, allocator = context.temp_allocator)
		call, found := voice.call_current(&observer.h.live.calls, observer.owner, time.now())
		if found && target == call.agent_instance_id && !call.handoff_pending do observer.notice_epoch = call.epoch
	}
	return coordinator_wake_test_command(observer.fixture, cmd)
}

@(test)
voice_http_transfer_delivers_handoff_and_back_only_for_the_holder :: proc(t: ^testing.T) {
	start_http_run(t, proc(t: ^testing.T, fixture: ^Coordinator_Wake_Fixture) {
		f := fixture.f
		if !testing.expect(t, sqlite.exec(&f.conn, fmt.tprintf("UPDATE agent_instances SET runtime_transport='acp', runtime_status='running', startup_status='ready', conversation_id=CASE WHEN agent_instance_id='inst_wake' THEN 'chat_wake' ELSE 'chat_orig' END, display_name=CASE WHEN agent_instance_id='inst_wake' THEN 'Scout' ELSE 'Atlas' END WHERE owner_user_id='%s'", f.owner))) do return
		_, saved, _ := r.content_save_conversation(&fixture.content_repo, {conversation_id = "chat_orig", owner_user_id = f.owner,
			agent_id = "agt_wire_tb2", agent_instance_id = f.instance_id, title = "Atlas", created_at = "now", updated_at = "now"})
		if !testing.expect(t, saved) do return
		h := Voice_Handlers{auth = &f.auth_svc, agents = &f.ag_svc, bridges = &fixture.registry}
		f.ah.voice_calls = &h
		defer f.ah.voice_calls = nil
		voice.call_registry_init(&h.live.calls)
		defer voice.call_registry_destroy(&h.live.calls)
		now := time.now()
		orig, _ := voice.call_select(&h.live.calls, {id="call", owner=string(f.owner), device_id="tab", agent_instance_id=f.instance_id,
			conversation_id="chat_orig", agent_name="Atlas"}, {}, now)
		old, attached := voice.call_attach(&h.live.calls, orig.owner, orig.id, orig.device_id, orig.epoch, now)
		if !testing.expect(t, attached) do return
		sealed := acp_chat_seal("We finished the comparison and still need to review its cost.")
		denied := voice_transfer_request(f, "inst_wake", {target=f.instance_id, summary=sealed})
		testing.expect_value(t, denied.status, 403)
		no_previous := voice_transfer_request(f, f.instance_id, {back=true, summary=sealed})
		testing.expect_value(t, no_previous.status, 409)
		// A failed insert must not expose a move or emit the native handoff.
		prior_save := fixture.content_repo.save_message
		fixture.content_repo.save_message = proc(_: rawptr, _: d.Chat_Message) -> (d.Chat_Message, bool, d.Domain_Error) {
			return {}, false, d.domain_error(.Internal_Error, "fixture write refused")
		}
		before_write := len(fixture.commands)
		failed := voice_transfer_request(f, f.instance_id, {target="sCoUt", summary=sealed})
		fixture.content_repo.save_message = prior_save
		testing.expect_value(t, failed.status, 500)
		held, still_live := voice.call_current(&h.live.calls, orig.owner, time.now())
		testing.expect(t, still_live && held.epoch == orig.epoch && held.socket == old.socket && !held.handoff_pending)
		testing.expect_value(t, len(fixture.commands), before_write)
		observer := Voice_Transfer_Notice_Observer{fixture = fixture, h = &h, owner = orig.owner}
		fixture.content.bridge_command_sink = {ctx = &observer, send_runtime_command = voice_transfer_observe_notice}
		// The CLI accepts the instance display name as well as an ID.
		moved := voice_transfer_request(f, f.instance_id, {target="sCoUt", summary=sealed})
		if !testing.expectf(t, moved.status == 200, "%d %s", moved.status, moved.body) do return
		reply: struct {data: c.Voice_Call_Focus}
		testing.expect(t, json.unmarshal_string(moved.body, &reply) == nil)
		testing.expect_value(t, reply.data.conversation_id, "chat_wake")
		testing.expect_value(t, reply.data.agent_name, "Scout")
		testing.expect_value(t, reply.data.epoch, orig.epoch+1)
		testing.expect_value(t, observer.notice_epoch, reply.data.epoch)
		testing.expect(t, !voice.call_event(&h.live.calls, old, .Heartbeat, time.now()))
		follow := voice_call_focus(&h, wire_cookie_request(f, "POST", "/api/v1/voice/sessions/focus", `{"session_id":"call","device_id":"tab","epoch":1}`))
		testing.expect_value(t, follow.status, 200)
		other_tab := voice_call_focus(&h, wire_cookie_request(f, "POST", "/api/v1/voice/sessions/focus", `{"session_id":"call","device_id":"mobile","epoch":1}`))
		testing.expect_value(t, other_tab.status, 204)
		chat := &Content_Handlers{auth=&f.auth_svc, agents=&f.ag_svc, content=&fixture.content, voice_calls=&h}
		late_text := send_chat_message_handler(chat, wire_cookie_request(f, "POST", "/api/v1/chats/chat_orig/messages",
			`{"body":"late transcript","call_focus":{"session_id":"call","device_id":"tab","epoch":1},"metadata":{"voice":{"source":"call"}}}`))
		testing.expect_value(t, late_text.status, 409)
		before_claimless := len(fixture.commands)
		stale_legacy := send_chat_message_handler(chat, wire_cookie_request(f, "POST", "/api/v1/chats/chat_orig/messages",
			`{"body":"late old browser transcript","metadata":{"voice":{"source":"call"}}}`))
		testing.expect(t, stale_legacy.status == 409 && strings.contains(stale_legacy.body, "require a current voice call focus"))
		testing.expect_value(t, len(fixture.commands), before_claimless)
		to_peer, _ := r.content_list_messages(&fixture.content_repo, "chat_wake", f.owner, 10, "")
		if testing.expect_value(t, len(to_peer), 1) {
			testing.expect_value(t, to_peer[0].body, sealed)
			testing.expect_value(t, to_peer[0].direction, "agent_to_agent")
			testing.expect_value(t, to_peer[0].sender_agent_instance_id, f.instance_id)
		}
		voice.call_socket_closed(&h.live.calls, old, time.now())
		_, recipient_attached := voice.call_attach(&h.live.calls, orig.owner, orig.id, orig.device_id, reply.data.epoch, time.now())
		if !testing.expect(t, recipient_attached) do return
		if !testing.expect(t, sqlite.exec(&f.conn, "UPDATE agent_instances SET runtime_status='stopped' WHERE agent_instance_id='inst_wake'")) do return
		commands_before := len(fixture.commands)
		stopped := send_chat_message_handler(chat, wire_cookie_request(f, "POST", "/api/v1/chats/chat_wake/messages",
			`{"body":"don't wake again","call_focus":{"session_id":"call","device_id":"tab","epoch":2},"metadata":{"voice":{"source":"call"}}}`))
		testing.expect(t, stopped.status == 409 && strings.contains(stopped.body, "recipient is no longer ready"))
		testing.expect_value(t, len(fixture.commands), commands_before)
		if !testing.expect(t, sqlite.exec(&f.conn, "UPDATE agent_instances SET runtime_status='running' WHERE agent_instance_id='inst_wake'")) do return
		back := voice_transfer_request(f, "inst_wake", {back=true, summary=sealed})
		if !testing.expectf(t, back.status == 200, "%d %s", back.status, back.body) do return
		restored, live := voice.call_current(&h.live.calls, orig.owner, time.now())
		testing.expect(t, live && restored.agent_instance_id == f.instance_id && restored.epoch == orig.epoch+2)
		to_orig, _ := r.content_list_messages(&fixture.content_repo, "chat_orig", f.owner, 10, "")
		if testing.expect_value(t, len(to_orig), 1) do testing.expect_value(t, to_orig[0].sender_agent_instance_id, "inst_wake")
		typed := send_chat_message_handler(chat, wire_cookie_request(f, "POST", "/api/v1/chats/chat_wake/messages",
			`{"body":"Typed into the other conversation","metadata":{"voice":{"source":"typed"}}}`))
		testing.expect_value(t, typed.status, 201)
	})
}

@(test)
voice_http_transfer_rejects_another_owners_target_without_moving :: proc(t: ^testing.T) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	fixture := coordinator_wake_fixture(t, other_owner = true)
	defer coordinator_wake_fixture_destroy(fixture)
	f := fixture.f
	h := Voice_Handlers{auth = &f.auth_svc, agents = &f.ag_svc, bridges = &fixture.registry}
	f.ah.voice_calls = &h
	voice.call_registry_init(&h.live.calls)
	defer voice.call_registry_destroy(&h.live.calls)
	original, _ := voice.call_select(&h.live.calls, {id = "call", owner = string(f.owner), device_id = "tab", agent_instance_id = f.instance_id}, {}, time.now())
	result := voice_transfer_request(f, f.instance_id, {target = "inst_wake", summary = acp_chat_seal("A private handoff.")})
	testing.expect(t, result.status == 403 || result.status == 404, result.body)
	current, live := voice.call_current(&h.live.calls, original.owner, time.now())
	testing.expect(t, live && current.epoch == original.epoch && current.agent_instance_id == original.agent_instance_id)
	testing.expect_value(t, len(fixture.commands), 0)
}
