package http

import "core:encoding/json"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import agent "odin_test:hub/service/agent"
import content "odin_test:hub/service/content"
import project "odin_test:hub/service/project"
import voice "odin_test:hub/service/voice"
import vault "odin_test:lib/vault"

// Serialize focus mutations with durable handoff and call transcript delivery
// for this owner. Relay frame processing still uses the short registry lock.
voice_focus_lock :: proc(h: ^Voice_Handlers, owner: string) -> ^sync.Mutex {
	hash: u32
	for b in transmute([]byte)owner do hash = hash * 31 + u32(b)
	return &h.live.focus_locks[hash % u32(len(h.live.focus_locks))]
}

voice_call_focus_view :: proc(call: voice.Call) -> c.Voice_Call_Focus {
	return {session_id = call.id, device_id = call.device_id, agent_instance_id = call.agent_instance_id,
		conversation_id = call.conversation_id, agent_name = call.agent_name, epoch = call.epoch}
}

voice_call_claim_valid :: proc(input: c.Voice_Call_Claim) -> bool {
	return input.epoch > 0 && c.voice_token_valid(input.session_id, 128) && c.voice_token_valid(input.device_id, 128)
}

// The old relay gives the active browser a fast path, but this authenticated
// lookup also recovers a handoff missed during a socket drop or tab suspension.
voice_call_focus :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Voice_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if auth.user_id == "" || (auth.kind != .Session && auth.kind != .OIDC) {
		return voice_error(req, d.domain_error(.Forbidden, "voice calls require a user session"))
	}
	input: c.Voice_Call_Claim
	if _, valid := voice_body_with_limit(req, &input, 1024, "session_id", "device_id", "epoch"); !valid || !voice_call_claim_valid(input) {
		return voice_error(req, voice.invalid("focus requires a session ID, device ID and epoch"))
	}
	call, found := voice.call_current(&h.live.calls, auth.user_id, time.now())
	if !found || !voice.call_matches_device(call, input.session_id, input.device_id, input.epoch) do return Response{status = 204}
	return voice_reply(req, voice_call_focus_view(call))
}

voice_live_focus_changed :: proc(socket: net.TCP_Socket, old, current: voice.Call, found: bool) {
	if found && current.state != .Ended && current.epoch > old.epoch &&
		voice.call_matches_device(current, old.id, old.device_id, old.epoch) {
		_ = voice_live_json(socket, struct {type: string, focus: c.Voice_Call_Focus}{c.VOICE_CALL_MOVED, voice_call_focus_view(current)})
	} else {
		_ = voice_live_json(socket, c.Voice_Live_Control{type = "voice_device_revoked"})
	}
}

voice_transfer_target :: proc(h: ^Voice_Handlers, auth: c.Auth_Context, target: string) -> (d.Agent_Instance, bool, d.Domain_Error) {
	if strings.has_prefix(target, "inst_") do return agent.get_instance(h.agents, auth, target)
	rows, err := agent.list_instances_filtered(h.agents, auth, {name = target, runtime_status = "running"}, 2)
	if err.code != .None do return {}, false, err
	defer delete(rows)
	if len(rows) == 1 do return rows[0], true, {}
	for &row in rows do d.agent_instance_destroy(&row)
	if len(rows) > 1 do return {}, false, d.domain_error(.Conflict, "multiple running instances match that name; use an instance ID")
	return {}, false, d.domain_error(.Not_Found, "no running instance matches that name")
}

voice_transfer_ready :: proc(h: ^Voice_Handlers, inst: d.Agent_Instance) -> bool {
	return inst.conversation_id != "" && inst.runtime_status == "running" && inst.startup_status == "ready" &&
		inst.stopped_by == "" && c.runtime_transport_capabilities(inst.runtime_transport).supports_live_voice &&
		project.bridge_runtime_registry_has_live(h.bridges, inst.bridge_id)
}

agent_action_voice_transfer :: proc(ctx: rawptr, req: Request) -> Response {
	actions := (^Agent_Action_Handlers)(ctx)
	auth, sender, authed, refusal := require_instance_action_auth(actions, req)
	if !authed do return refusal
	defer d.agent_instance_destroy(&sender)
	h := actions.voice_calls
	if h == nil do return voice_error(req, d.domain_error(.Internal_Error, "voice calls are unavailable"))

	params := json_object_raw(req.body, "params")
	input: c.Voice_Transfer_Input
	if _, ok := voice_body_with_limit(Request{body = params}, &input, 4096, "target", "summary", "back"); !ok {
		return voice_error(req, voice.invalid("invalid voice transfer request"))
	}
	target := strings.trim_space(input.target)
	if (target != "") == input.back || len(target) > 256 || !vault.is_armored(input.summary) {
		return voice_error(req, voice.invalid("provide a target or --back and a sealed summary"))
	}
	_, _, sealed, parsed := vault.envelope_parse(input.summary, context.temp_allocator)
	if parsed != .Ok || len(sealed) <= vault.HEADER_BYTES || len(sealed) - vault.HEADER_BYTES > c.VOICE_HANDOFF_MAX_BYTES {
		return voice_error(req, voice.invalid("invalid sealed voice handoff summary"))
	}
	sync.mutex_guard(voice_focus_lock(h, auth.user_id))
	call, active := voice.call_current(&h.live.calls, auth.user_id, time.now())
	if !active || call.agent_instance_id != auth.agent_instance_id {
		return voice_error(req, d.domain_error(.Forbidden, "only the current voice call holder can transfer it"))
	}
	if input.back {
		target = call.previous_agent_id
		if target == "" do return voice_error(req, d.domain_error(.Conflict, "this call does not have a previous holder"))
	}
	dest, found, err := voice_transfer_target(h, auth, target)
	if !found do return voice_error(req, err)
	defer d.agent_instance_destroy(&dest)
	if dest.agent_instance_id == sender.agent_instance_id do return voice_error(req, voice.invalid("the target already holds this call"))
	if !voice_transfer_ready(h, dest) {
		return voice_error(req, d.domain_error(.Conflict, "the target must be a running, ready live-voice agent"))
	}

	// Admit expiry before saving anything. The registry pins this epoch until
	// Move or cancellation. Do not notify the recipient before Move commits.
	if !voice.call_begin_handoff(&h.live.calls, call, time.now()) {
		return voice_error(req, d.domain_error(.Conflict, "the voice call ended before it could move"))
	}
	defer voice.call_cancel_handoff(&h.live.calls, call, time.now())
	conv: d.Chat_Conversation
	msg, saved, send_err := content.send_agent_to_agent(actions.content, auth, dest.agent_instance_id, {
		body = input.summary, metadata_json = `{"voice":{"source":"handoff"}}`,
	}, deferred_notice = &conv)
	if !saved do return voice_error(req, send_err)

	desired := call
	desired.agent_instance_id, desired.conversation_id = dest.agent_instance_id, dest.conversation_id
	desired.agent_name = dest.display_name if dest.display_name != "" else dest.agent_instance_id
	// Mutations are serialized above. The registry still checks holder, session
	// and epoch under its own lock, and fences the old relay before returning.
	moved, result := voice.call_select(&h.live.calls, desired, {.Move, call.id, call.epoch, auth.agent_instance_id}, time.now())
	if result != .OK do return voice_error(req, d.domain_error(.Conflict, "the voice call ended before it could move"))
	// The browser's transcript ingress shares our focus lock, so this
	// canonical notice is sent before the next transcript can be admitted.
	content.notify_agent_message(actions.content, conv, "agent_to_agent", sender.agent_instance_id, msg.message_id, sender.display_name)
	if h.event_bus != nil do publish_chat_message_created(h.event_bus, conv, msg)
	return voice_reply(req, voice_call_focus_view(moved))
}
