package http

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import r "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import auth_svc "odin_test:hub/service/auth"
import bridge "odin_test:hub/service/bridge"
import runtime "odin_test:hub/service/bridge_runtime"
import project "odin_test:hub/service/project"
import voice "odin_test:hub/service/voice"
import ws "odin_test:lib/ws"
import jsonx "odin_test:lib/jsonx"

VOICE_RELAY_CAP :: 128 * 1024
VOICE_RELAY_POLL :: 50 * time.Millisecond

Voice_Live_Hub :: struct {
	calls: voice.Call_Registry,
	mutex: sync.Mutex,
	sockets: map[string]^Voice_Live_Socket,
}

Voice_Live_Socket :: struct {
	stt_bridge, tts_bridge: string,
	stt_generation, tts_generation: int,
	inbox: [dynamic]string,
	bytes: int,
	failed: bool,
	allocator: mem.Allocator,
}

Voice_Live_IO :: struct {
	targets: [2]string,
	generations: [2]int,
	turn_id: string,
	turn_seq: u64,
	down_seq: u32,
	turn_cancelled: bool,
	active_utterance, pending_utterance, rejected_utterance: string,
	muted: bool,
	allocator: mem.Allocator,
}

Voice_Live_Post :: struct {
	agent_instance_id, device_id: string,
	action, expected_session_id: string,
	expected_epoch: u64,
}

Voice_Live_Pick :: struct {
	session_id, state, agent_instance_id, device_id: string,
	epoch: u64,
	counters: voice.Call_Counters,
}

voice_call_view :: proc(call: voice.Call) -> Voice_Live_Pick {
	return {call.id, strings.to_lower(fmt.tprint(call.state), context.temp_allocator), call.agent_instance_id,
		call.device_id, call.epoch, call.counters}
}

voice_call_profile :: proc(h: ^Voice_Handlers, auth: c.Auth_Context, previous: voice.Call = {}) -> (
	profile: c.Voice_Profile, opens: [2]c.Voice_Live_Open, targets: [2]string, err: d.Domain_Error) {
	uow, began, begin_err := r.unit_of_work_begin(h.factory)
	if !began { err = begin_err; return }
	defer r.unit_of_work_rollback(&uow)
	repo := &uow.repos.voice
	profile, err = repo.profile(repo.ctx, auth.user_id)
	if err.code != .None do return
	if !profile.enabled || profile.stt_provider_id == "" || profile.tts_provider_id == "" {
		err = d.domain_error(.Forbidden, "a voice profile with STT and TTS enabled is required")
		return
	}
	ids := [2]string{profile.stt_provider_id, profile.tts_provider_id}
	if previous.id != "" && (previous.stt_provider_id != ids[0] || previous.tts_provider_id != ids[1]) {
		err = d.domain_error(.Conflict, "voice providers changed; start a new call")
		return
	}
	for id, i in ids {
		p, lookup_err := repo.get(repo.ctx, auth.user_id, id)
		if lookup_err.code != .None { err = lookup_err; return }
		protocol := p.config.protocol
		if (i == 0 && (p.kind != "stt" || (protocol != "openai-transcriptions" && protocol != "openai-realtime-transcription"))) ||
			(i == 1 && (p.kind != "tts" || protocol != "openai-speech")) {
			err = voice.invalid("provider protocol does not support live calls")
			return
		}
		t, resolve_err := voice.resolve(uow.repos, auth, p.location)
		if resolve_err.code != .None { err = resolve_err; return }
		if voice.needs_reseal(p, t) {
			err = d.domain_error(.Conflict, "execution bridge changed; re-enter voice credentials")
			return
		}
		if previous.id != "" && t.bridge_id != (previous.stt_bridge_id if i == 0 else previous.tts_bridge_id) {
			err = d.domain_error(.Conflict, "execution bridge changed; start a new call")
			return
		}
		targets[i] = t.bridge_id
		cmd := c.Voice_Test_Command{provider_id = id, secret_version = p.secret_version, config = p.config}
		if p.location.kind == "app" do cmd.app = c.Voice_Test_App{t.run_id, p.location.service, t.generation}
		opens[i] = {type = c.VOICE_OPEN, language = profile.language, voice_by_language = profile.voice_by_language}
		if i == 0 { opens[i].stt = cmd } else { opens[i].tts = cmd }
	}
	if targets[0] == targets[1] do opens[0].tts = opens[1].tts
	return
}

voice_call_post :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Voice_Handlers)(ctx)
	auth, ok, refused := require_auth_any(h.auth, req)
	if !ok do return refused
	if auth.user_id == "" || (auth.kind != .Session && auth.kind != .OIDC) do return voice_error(req, d.domain_error(.Forbidden, "voice calls require a user session"))
	input: Voice_Live_Post
	if _, valid := voice_body(req, &input, "agent_instance_id", "device_id", "action", "expected_session_id", "expected_epoch"); !valid ||
		!c.voice_token_valid(input.agent_instance_id, 128) || !c.voice_token_valid(input.device_id, 128) {
		return voice_error(req, voice.invalid("invalid voice call request"))
	}
	change: voice.Call_Change
	switch input.action {
	case "", "start": change = .Start
	case "move": change = .Move
	case "replace": change = .Replace
	case: return voice_error(req, voice.invalid("unknown voice call action"))
	}
	if change != .Start && (!c.voice_token_valid(input.expected_session_id, 128) || input.expected_epoch == 0) {
		return voice_error(req, voice.invalid("move or replace requires a session ID and epoch"))
	}
	inst, found, inst_err := agent.get_instance(h.agents, auth, input.agent_instance_id)
	if !found do return voice_error(req, inst_err)
	defer d.agent_instance_destroy(&inst)
	transport := inst.runtime_transport
	if inst.runtime_status != "running" {
		transport, inst_err = agent.resolve_launch_transport(h.agents, inst.bridge_id, inst.provider, inst.provider_profile, d.runtime_transport_override_normalize(inst.runtime_transport_override))
		if inst_err.code != .None do return voice_error(req, inst_err)
	}
	if transport != "acp" do return voice_error(req, d.domain_error(.Conflict, "live calls require an ACP agent"))
	profile, _, targets, profile_err := voice_call_profile(h, auth)
	if profile_err.code != .None do return voice_error(req, profile_err)
	id := platform.generate_id(h.ids, "vc_")
	defer delete(id)
	now := time.now()
	voice.call_reap(&h.live.calls, now)
	call, result := voice.call_select(&h.live.calls, {
		id = id, owner = auth.user_id, agent_instance_id = input.agent_instance_id, conversation_id = inst.conversation_id, device_id = input.device_id,
		stt_provider_id = profile.stt_provider_id, tts_provider_id = profile.tts_provider_id,
		stt_bridge_id = targets[0], tts_bridge_id = targets[1], idle_limit = time.Duration(profile.auto_hangup_min)*time.Minute,
	}, {change, input.expected_session_id, input.expected_epoch}, now)
	if result == .Not_Found do return voice_error(req, d.domain_error(.Not_Found, "voice call no longer exists"))
	return voice_reply(req, voice_call_view(call), 200 if result == .OK else 409)
}

voice_live_from_bridge :: proc(h: ^Voice_Handlers, bridge_id: string, generation: int, text: string) {
	if h == nil || len(text) > 8192 do return
	frame: c.Voice_Live_Frame
	if json.unmarshal_string(text, &frame, allocator = context.temp_allocator) != nil do return
	sync.mutex_guard(&h.live.mutex)
	conn := h.live.sockets[frame.session_id]
	if conn == nil do return
	stt := bridge_id == conn.stt_bridge && generation == conn.stt_generation
	tts := bridge_id == conn.tts_bridge && generation == conn.tts_generation
	if !voice_live_bridge_role(frame, stt, tts) do return
	if conn.failed do return
	if len(text) > VOICE_RELAY_CAP-conn.bytes {
		conn.failed = true
		return
	}
	append(&conn.inbox, strings.clone(text, conn.allocator))
	conn.bytes += len(text)
}

// Socket generation identifies the sender. Validate that sender's role before
// putting data in the browser queue. Lifecycle and heartbeats belong to the Hub.
voice_live_bridge_role :: proc(frame: c.Voice_Live_Frame, stt, tts: bool) -> bool {
	if !(stt || tts) do return false
	if frame.type == c.VOICE_CLOSE do return frame.stream == ""
	if frame.type != c.VOICE_DATA do return false
	if frame.stream == "down" do return tts
	if frame.stream != "" do return false
	control, ok := frame.control.?
	if !ok do return false
	switch control.type {
	case "voice_codec", "transcript.partial", "transcript.final", "speech.ready", "meter.stt":
		return stt
	case "tts.segment", "tts.segment.end", "meter.tts":
		return tts
	case "error":
		return true
	}
	return false
}

voice_live_dequeue :: proc(h: ^Voice_Handlers, conn: ^Voice_Live_Socket, allocator: mem.Allocator) -> (out: string, ok: bool) {
	sync.mutex_guard(&h.live.mutex)
	if conn.failed do return "", false
	if len(conn.inbox) == 0 do return "", true
	first := conn.inbox[0]
	out = strings.clone(first, allocator)
	conn.bytes -= len(first)
	ordered_remove(&conn.inbox, 0)
	delete(first, conn.allocator)
	return out, true
}

voice_live_send :: proc(h: ^Voice_Handlers, target: string, generation: int, body: $T) -> bool {
	bytes, err := json.marshal(body, allocator = context.temp_allocator)
	if err != nil do return false
	if generation <= 0 do return false
	ok, _ := runtime.send_runtime_command_generation(h.bridges, project.Runtime_Command{bridge_id = target, body_json = string(bytes)}, generation)
	return ok
}

voice_live_json :: proc(socket: net.TCP_Socket, body: $T) -> bool {
	data, err := json.marshal(body, allocator = context.temp_allocator)
	return err == nil && write_ws_text_frame(socket, string(data))
}

voice_live_error :: proc(socket: net.TCP_Socket, err: string) {
	_ = voice_live_json(socket, c.Voice_Live_Control{type = "error", error = err})
}

Voice_Live_Wake_Result :: enum { Ready, Start_Failed, Attachment_Lost }

voice_live_wake :: proc(h: ^Voice_Handlers, auth: c.Auth_Context, inst: ^d.Agent_Instance, socket: net.TCP_Socket, call: voice.Call = {}) -> Voice_Live_Wake_Result {
	Status :: struct {type, phase, agent, machine, provider, model, error: string}
	status := Status{type = "voice_status", agent = inst.display_name, provider = inst.provider, model = inst.model}
	if machine, found, _ := bridge.get_bridge(h.bridge_info, auth, inst.bridge_id); found {
		status.machine = strings.clone(machine.label if machine.label != "" else machine.machine_hostname, context.temp_allocator)
		d.bridge_destroy(&machine)
	}
	if inst.runtime_status != "running" || inst.startup_status != "ready" {
		status.phase = "waking"
		if !voice_live_json(socket, status) do return .Attachment_Lost
		// Voice is a wake, never a request to relaunch a generation that
		// another concurrent Start action already brought up.
		fresh, ok, err := agent.start_instance_confirmed(h.agents, auth, inst.agent_instance_id, .User_Start, relaunch = false)
		started_here := ok
		if !ok && (err.code == .Bridge_Busy ||
			jsonx.extract_string(err.details_json, "code", top_level_only = true, allocator = context.temp_allocator) == "already_running") {
			fresh, ok = voice_live_join_start(h, auth, inst^, call)
		}
		if !ok {
			status.phase, status.error = "failed", fmt.tprint(err.code)
			_ = voice_live_json(socket, status)
			return .Start_Failed
		}
		defer d.agent_instance_destroy(&fresh)
		if started_here do publish_instance_changed(h.event_bus, fresh, "status_changed")
		status.provider = strings.clone(fresh.provider, context.temp_allocator)
		status.model = strings.clone(fresh.model, context.temp_allocator)
	}
	if call.socket != 0 && !voice.call_event(&h.live.calls, call, .Heartbeat, time.now()) {
		_ = voice_live_json(socket, c.Voice_Live_Control{type = "voice_device_revoked"})
		return .Attachment_Lost
	}
	status.phase = "ready"
	return .Ready if voice_live_json(socket, status) else .Attachment_Lost
}

// Join only a generation already admitted by the ordinary Start action.
// Never emit a second launch or use row liveness alone to claim an older run
// overtook the failed Start.
voice_live_join_start :: proc(h: ^Voice_Handlers, auth: c.Auth_Context, original: d.Agent_Instance, call: voice.Call) -> (d.Agent_Instance, bool) {
	start := time.tick_now()
	run := -1
	epoch := ""
	for {
		if call.socket != 0 {
			state, present := voice.call_snapshot(&h.live.calls, call.owner, call.id, time.now())
			if !present || state.socket != call.socket do return {}, false
		}
		fresh, found, _ := agent.get_instance(h.agents, auth, original.agent_instance_id)
		if !found do return {}, false
		current := fresh.runtime_status == "launching" || fresh.runtime_status == "running"
		match := fresh.run_count >= original.run_count && fresh.bridge_id == original.bridge_id &&
			(run < 0 || (fresh.run_count == run && fresh.launch_epoch == epoch))
		if !current || !match {
			d.agent_instance_destroy(&fresh)
			return {}, false
		}
		if fresh.runtime_status == "running" && fresh.startup_status == "ready" {
			return fresh, true
		}
		if run < 0 {
			run = fresh.run_count
			epoch = strings.clone(fresh.launch_epoch, context.temp_allocator)
		}
		d.agent_instance_destroy(&fresh)
		if time.tick_since(start) >= 32*time.Second do return {}, false
		time.sleep(50*time.Millisecond)
	}
}

voice_call_ws :: proc(ctx: rawptr, req: Request, socket: net.TCP_Socket) {
	h := (^Voice_Handlers)(ctx)
	auth, authed, refusal := user_ws_authenticate(h.user, req)
	if !authed { write_stream_error(socket, refusal); return }
	if auth.user_id == "" || (auth.kind != .Session && auth.kind != .OIDC) {
		write_stream_error(socket, voice_error(req, d.domain_error(.Forbidden, "voice calls require a user session")))
		return
	}
	key, id := header_value(req.headers, "Sec-WebSocket-Key"), path_part(req.path, 5)
	device := query_value(req.query, "device_id")
	epoch, valid_epoch := strconv.parse_u64(query_value(req.query, "epoch"))
	if key == "" || !valid_epoch || !c.voice_token_valid(device, 128) || !c.voice_token_valid(id, 128) {
		write_stream_error(socket, voice_error(req, voice.invalid("invalid voice attachment")))
		return
	}
	call: voice.Call
	attached := false
	deadline := time.tick_now()
	for {
		now := time.now()
		call, attached = voice.call_attach(&h.live.calls, auth.user_id, id, device, epoch, now)
		if attached do break
		current, found := voice.call_snapshot(&h.live.calls, auth.user_id, id, now)
		if !found || current.epoch != epoch || current.device_id != device || current.retiring == 0 ||
			time.tick_since(deadline) >= time.Second {
			break
		}
		time.sleep(10*time.Millisecond)
	}
	if !attached {
		write_stream_error(socket, voice_error(req, d.domain_error(.Conflict, "call device or epoch is no longer available")))
		return
	}
	defer voice.call_socket_closed(&h.live.calls, call, time.now())
	inst, found, inst_err := agent.get_instance(h.agents, auth, call.agent_instance_id)
	if !found { write_stream_error(socket, voice_error(req, inst_err)); return }
	defer d.agent_instance_destroy(&inst)
	_, opens, targets, target_err := voice_call_profile(h, auth, call)
	if target_err.code != .None { write_stream_error(socket, voice_error(req, target_err)); return }
	if !write_user_ws_upgrade_response(socket, user_ws_accept_key(key)) do return
	switch voice_live_wake(h, auth, &inst, socket, call) {
	case .Ready:
		voice_call_relay(h, auth, call, socket, opens, targets)
	case .Start_Failed:
		_ = voice.call_event(&h.live.calls, call, .Hangup, time.now())
	case .Attachment_Lost:
		// The deferred socket cleanup pauses this attachment if it still
		// owns audio focus. An already moved or ended call is left alone.
	}
}

voice_call_relay :: proc(h: ^Voice_Handlers, auth: c.Auth_Context, call: voice.Call, socket: net.TCP_Socket, frames: [2]c.Voice_Live_Open, targets: [2]string) {
	if !voice.call_event(&h.live.calls, call, .Heartbeat, time.now()) {
		_ = voice_live_json(socket, c.Voice_Live_Control{type = "voice_device_revoked"})
		return
	}
	wire := fmt.tprintf("%s_%d", call.id, call.socket)
	conn := Voice_Live_Socket{stt_bridge = targets[0], tts_bridge = targets[1], allocator = context.allocator,
		stt_generation = project.bridge_runtime_registry_generation(h.bridges, targets[0]),
		tts_generation = project.bridge_runtime_registry_generation(h.bridges, targets[1])}
	io := Voice_Live_IO{targets = targets, generations = {conn.stt_generation, conn.tts_generation}, allocator = context.allocator}
	defer {
		delete(io.turn_id, io.allocator)
		delete(io.active_utterance, io.allocator)
		delete(io.pending_utterance, io.allocator)
		delete(io.rejected_utterance, io.allocator)
	}
	conn.inbox = make([dynamic]string, conn.allocator)
	sync.mutex_lock(&h.live.mutex)
	h.live.sockets[wire] = &conn
	sync.mutex_unlock(&h.live.mutex)
	defer {
		sync.mutex_lock(&h.live.mutex)
		delete_key(&h.live.sockets, wire)
		for frame in conn.inbox do delete(frame, conn.allocator)
		delete(conn.inbox)
		sync.mutex_unlock(&h.live.mutex)
	}
	opened := [2]bool{}
	defer for yes, i in opened {
		if yes do _ = voice_live_send(h, targets[i], io.generations[i], c.Voice_Live_Frame{type = c.VOICE_CLOSE, session_id = wire})
	}
	for incoming, i in frames {
		if i == 1 && targets[0] == targets[1] do break
		frame := incoming
		frame.session_id = wire
		opened[i] = voice_live_send(h, targets[i], io.generations[i], frame)
		if !opened[i] { voice_live_error(socket, "voice_bridge_unavailable"); return }
	}
	reader := bridge_ws_reader_make(socket)
	defer bridge_ws_reader_destroy(&reader)
	reader.max_buffer_bytes = 8192
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return
	defer virtual.arena_destroy(&arena)
	context.temp_allocator = virtual.arena_allocator(&arena)
	next_ping := time.time_add(time.now(), voice.CALL_HEARTBEAT)
	next_up: u32
	for {
		free_all(context.temp_allocator)
		now := time.now()
		current, present := voice.call_snapshot(&h.live.calls, call.owner, call.id, now)
		if !present || current.epoch != call.epoch {
			_ = voice_live_json(socket, c.Voice_Live_Control{type = "voice_device_revoked"})
			return
		}
		if current.state != .Active || current.socket != call.socket {
			_ = voice_live_json(socket, struct{type, state, reason: string, counters: voice.Call_Counters}{
				"voice_call_state", voice_call_view(current).state, current.reason, current.counters})
			return
		}
		if project.bridge_runtime_registry_generation(h.bridges, targets[0]) != conn.stt_generation ||
			project.bridge_runtime_registry_generation(h.bridges, targets[1]) != conn.tts_generation {
			voice_live_error(socket, "voice_bridge_disconnected")
			return
		}
		if time.diff(next_ping, now) >= 0 {
			if !auth_svc.live_user_authorized(h.auth, auth) do return
			if !voice_live_json(socket, c.Voice_Live_Control{type = "ping"}) do return
			next_ping = time.time_add(now, voice.CALL_HEARTBEAT)
		}
		for _ in 0..<8 {
			raw, ok := voice_live_dequeue(h, &conn, context.temp_allocator)
			if !ok { voice_live_error(socket, "voice_backpressure"); return }
			if raw == "" do break
			if !voice_live_down(h, call, socket, &io, raw, now) do return
		}
		body, received, reason := bridge_ws_read_frame(&reader, VOICE_RELAY_POLL)
		if !received {
			if reason == .Read_Deadline do continue
			return
		}
		defer delete(body)
		owner, still_current := voice.call_snapshot(&h.live.calls, call.owner, call.id, time.now())
		if !still_current || owner.epoch != call.epoch {
			_ = voice_live_json(socket, c.Voice_Live_Control{type = "voice_device_revoked"})
			return
		}
		if reader.last_opcode == 2 {
			b := transmute([]byte)body
			if len(b) <= c.VOICE_BROWSER_HEADER_BYTES || len(b) > c.VOICE_BROWSER_HEADER_BYTES + c.VOICE_AUDIO_BYTES || b[0] != c.VOICE_UP_TAG do return
			seq := u32(b[1])<<24 | u32(b[2])<<16 | u32(b[3])<<8 | u32(b[4])
			if seq != next_up do return
			next_up += 1
			if io.rejected_utterance != "" do continue
			if io.muted || !voice.call_event(&h.live.calls, call, .Audio, time.now()) {
				voice_live_error(socket, "voice_audio_outside_utterance")
				return
			}
			data := base64.encode(b[c.VOICE_BROWSER_HEADER_BYTES:], allocator = context.temp_allocator)
			if !voice_live_send(h, targets[0], io.generations[0], c.Voice_Live_Frame{type = c.VOICE_DATA, session_id = wire, stream = "up", seq = seq, data_b64 = string(data)}) do return
			continue
		}
		if !voice_live_up(h, call, socket, wire, &io, body, time.now()) {
			current, present := voice.call_snapshot(&h.live.calls, call.owner, call.id, time.now())
			if present && current.reason == "hangup" {
				_ = voice_live_json(socket, struct{type, state, reason: string, counters: voice.Call_Counters}{
					"voice_call_state", "ended", current.reason, current.counters})
			}
			return
		}
	}
}

voice_live_up :: proc(h: ^Voice_Handlers, call: voice.Call, socket: net.TCP_Socket, wire: string, io: ^Voice_Live_IO, body: string, now: time.Time) -> bool {
	control: c.Voice_Live_Control
	if json.unmarshal_string(body, &control, allocator = context.temp_allocator) != nil do return false
	selected := 0
	switch control.type {
	case "ping", "pong":
		return voice.call_event(&h.live.calls, call, .Heartbeat, now) &&
			(control.type == "pong" || voice_live_json(socket, c.Voice_Live_Control{type = "pong"}))
	case "hangup":
		_ = voice.call_event(&h.live.calls, call, .Hangup, now)
		return false
	case "speech.start":
		if io.muted || io.active_utterance != "" || !c.voice_token_valid(control.utterance_id, 128) do return false
		delete(io.rejected_utterance, io.allocator)
		io.rejected_utterance = ""
		if io.pending_utterance != "" {
			io.rejected_utterance = strings.clone(control.utterance_id, io.allocator)
			return voice_live_json(socket, c.Voice_Live_Control{type = "speech.busy", utterance_id = control.utterance_id, error = "voice_stt_busy"})
		}
		if !voice.call_event(&h.live.calls, call, .Speech_Start, now) do return false
		io.active_utterance = strings.clone(control.utterance_id, io.allocator)
	case "speech.end", "speech.discard":
		if io.rejected_utterance != "" && io.rejected_utterance == control.utterance_id {
			delete(io.rejected_utterance, io.allocator)
			io.rejected_utterance = ""
			return true
		}
		if io.active_utterance == "" || control.utterance_id != io.active_utterance do return false
		event := voice.Call_Event.Speech_End if control.type == "speech.end" else .Speech_Discard
		if !voice.call_event(&h.live.calls, call, event, now) do return false
		io.pending_utterance, io.active_utterance = io.active_utterance, ""
	case "tts.text", "tts.cancel", "barge_in":
		if !c.voice_token_valid(control.turn_id, 128) || len(control.text) > 4096 do return false
		if control.type == "barge_in" {
			if control.stage == "duck" do return true
			if control.stage != "confirm" do return false
			control.type = "tts.cancel"
		}
		if control.turn_seq == 0 do return false
		if control.turn_seq < io.turn_seq || (control.turn_seq == io.turn_seq &&
			(control.turn_id != io.turn_id || io.turn_cancelled)) {
			return true
		}
		if control.turn_seq > io.turn_seq {
			delete(io.turn_id, io.allocator)
			io.turn_id, io.turn_seq = strings.clone(control.turn_id, io.allocator), control.turn_seq
		}
		io.turn_cancelled = control.type == "tts.cancel"
		selected = 1
	case "mute":
		io.muted = true
		if io.active_utterance == "" do return true
		if !voice.call_event(&h.live.calls, call, .Speech_Discard, now) do return false
		control = {type = "speech.discard", utterance_id = strings.clone(io.active_utterance, context.temp_allocator)}
		io.pending_utterance, io.active_utterance = io.active_utterance, ""
	case "unmute":
		io.muted = false
		return true
	case "playback.progress": return true
	case: return false
	}
	active, exists := voice.call_snapshot(&h.live.calls, call.owner, call.id, now)
	if !exists || active.socket != call.socket do return false
	return voice_live_send(h, io.targets[selected], io.generations[selected], c.Voice_Live_Frame{type = c.VOICE_DATA, session_id = wire, control = control})
}

voice_live_down :: proc(h: ^Voice_Handlers, call: voice.Call, socket: net.TCP_Socket, io: ^Voice_Live_IO, body: string, now: time.Time) -> bool {
	frame: c.Voice_Live_Frame
	if json.unmarshal_string(body, &frame, allocator = context.temp_allocator) != nil do return false
	active, present := voice.call_snapshot(&h.live.calls, call.owner, call.id, now)
	if !present || active.socket != call.socket do return true // loop sends revoke
	if frame.type == c.VOICE_CLOSE {
		reason := "voice_bridge_closed"
		if detail, ok := frame.control.?; ok && (detail.error == "voice_bridge_capacity" || detail.error == "voice_bad_open" || detail.error == "voice_backpressure") do reason = detail.error
		voice_live_error(socket, reason)
		return false
	}
	if frame.stream == "down" {
		if frame.turn_seq != io.turn_seq || frame.turn_id != io.turn_id || io.turn_cancelled do return true
		data, decode_err := base64.decode(frame.data_b64, allocator = context.temp_allocator)
		if decode_err != nil || len(data) == 0 || len(data) > c.VOICE_AUDIO_BYTES do return false
		out := make([]byte, c.VOICE_BROWSER_HEADER_BYTES + len(data), context.temp_allocator)
		seq := io.down_seq
		io.down_seq += 1
		out[0], out[1], out[2], out[3], out[4] = c.VOICE_DOWN_TAG, byte(seq>>24), byte(seq>>16), byte(seq>>8), byte(seq)
		copy(out[c.VOICE_BROWSER_HEADER_BYTES:], data)
		return ws.write_server_opcode(socket, 2, string(out), false) == .Ok
	}
	control, ok := frame.control.?
	if !ok do return false
	switch control.type {
	case "meter.stt": return voice.call_event(&h.live.calls, call, .STT, now)
	case "meter.tts": return voice.call_event(&h.live.calls, call, .TTS, now)
	case "speech.ready":
		if io.pending_utterance == control.utterance_id {
			delete(io.pending_utterance, io.allocator)
			io.pending_utterance = ""
		}
		if io.active_utterance == control.utterance_id && io.active_utterance != "" {
			_ = voice.call_event(&h.live.calls, call, .Speech_Discard, now)
			delete(io.rejected_utterance, io.allocator)
			io.rejected_utterance, io.active_utterance = io.active_utterance, ""
		}
		return voice_live_json(socket, control)
	case "tts.segment", "tts.segment.end":
		return control.turn_seq != io.turn_seq || control.turn_id != io.turn_id || io.turn_cancelled || voice_live_json(socket, control)
	case "voice_codec", "transcript.partial", "transcript.final", "error":
		return voice_live_json(socket, control)
	case:
		return true
	}
}

voice_calls_reap :: proc(h: ^Voice_Handlers) {
	voice.call_reap(&h.live.calls, time.now())
}

voice_handlers_destroy :: proc(h: ^Voice_Handlers) {
	voice.call_registry_destroy(&h.live.calls)
	delete(h.live.sockets)
}
