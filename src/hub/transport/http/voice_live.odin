package http

import "base:runtime"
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
import "core:thread"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import r "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import auth_svc "odin_test:hub/service/auth"
import bridge "odin_test:hub/service/bridge"
import bridge_runtime "odin_test:hub/service/bridge_runtime"
import project "odin_test:hub/service/project"
import voice "odin_test:hub/service/voice"
import ws "odin_test:lib/ws"
import jsonx "odin_test:lib/jsonx"
import budget "odin_test:lib/budget"

VOICE_RELAY_CAP :: 128 * 1024
VOICE_RELAY_POLL :: 50 * time.Millisecond
VOICE_RELAY_BUSY_POLL :: 2 * time.Millisecond
VOICE_RELAY_BATCH :: 8

Voice_Live_Importance :: enum { Required, Audio, Optional }
Voice_Live_Queued :: struct {
	raw: string,
	importance: Voice_Live_Importance,
}

Voice_Live_Hub :: struct {
	calls: voice.Call_Registry,
	mutex: sync.Mutex,
	sockets: map[string]^Voice_Live_Socket,
	focus_locks: [32]sync.Mutex,
}

Voice_Live_Socket :: struct {
	stt_bridge, tts_bridge: string,
	stt_generation, tts_generation: int,
	inbox: [dynamic]Voice_Live_Queued,
	bytes: int,
	failed, debug_report, overload_logged: bool,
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
	muted, debug_report: bool,
	allocator: mem.Allocator,
}

Voice_Live_Post :: struct {
	agent_instance_id, device_id: string,
	action, expected_session_id: string,
	expected_epoch: u64,
}

Voice_Live_Pick :: struct {
	session_id, state, agent_instance_id, device_id, conversation_id, agent_name: string,
	epoch: u64,
	counters: voice.Call_Counters,
}

voice_call_view :: proc(call: voice.Call) -> Voice_Live_Pick {
	return {
		session_id = call.id, state = strings.to_lower(fmt.tprint(call.state), context.temp_allocator),
		agent_instance_id = call.agent_instance_id, device_id = call.device_id,
		conversation_id = call.conversation_id, agent_name = call.agent_name, epoch = call.epoch, counters = call.counters,
	}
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
		if (i == 0 && (p.kind != "stt" || (!c.voice_batch_stt_protocol(protocol) && !c.voice_realtime_stt_protocol(protocol)))) ||
			(i == 1 && (p.kind != "tts" || (protocol != "openai-speech" && protocol != "elevenlabs-stream-input"))) {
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
	if !c.runtime_transport_capabilities(transport).supports_live_voice do return voice_error(req, d.domain_error(.Conflict, "live calls require an ACP agent"))
	profile, _, targets, profile_err := voice_call_profile(h, auth)
	if profile_err.code != .None do return voice_error(req, profile_err)
	id := platform.generate_id(h.ids, "vc_")
	defer delete(id)
	sync.mutex_guard(voice_focus_lock(h, auth.user_id))
	now := time.now()
	voice.call_reap(&h.live.calls, now)
	call, result := voice.call_select(&h.live.calls, {
		id = id, owner = auth.user_id, agent_instance_id = input.agent_instance_id, conversation_id = inst.conversation_id, device_id = input.device_id, agent_name = inst.display_name,
		stt_provider_id = profile.stt_provider_id, tts_provider_id = profile.tts_provider_id,
		stt_bridge_id = targets[0], tts_bridge_id = targets[1], idle_limit = time.Duration(profile.auto_hangup_min)*time.Minute,
	}, {change, input.expected_session_id, input.expected_epoch, ""}, now)
	if result == .Not_Found do return voice_error(req, d.domain_error(.Not_Found, "voice call no longer exists"))
	return voice_reply(req, voice_call_view(call), 200 if result == .OK else 409)
}

voice_call_release :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Voice_Handlers)(ctx)
	auth, ok, refused := require_auth_any(h.auth, req)
	if !ok do return refused
	if auth.user_id == "" || (auth.kind != .Session && auth.kind != .OIDC) do return voice_error(req, d.domain_error(.Forbidden, "voice calls require a user session"))
	input: c.Voice_Call_Claim
	if _, valid := voice_body_with_limit(req, &input, 1024, "session_id", "device_id", "epoch"); !valid ||
		!voice_call_claim_valid(input) {
		return voice_error(req, voice.invalid("release requires a session ID, device ID and epoch"))
	}
	// Treat already-ended, unknown and superseded claims as idempotent no-ops.
	sync.mutex_guard(voice_focus_lock(h, auth.user_id))
	_ = voice.call_release(&h.live.calls, auth.user_id, input.session_id, input.device_id, input.epoch, time.now())
	return Response{status = 204}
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
	importance := Voice_Live_Importance.Required
	if frame.stream == "down" {
		importance = .Audio
	} else if control, ok := frame.control.?; ok {
		switch control.type {
		case "debug.stt", "debug.tts":
			// Diagnostics have their own, lower admission ceiling.
			if !conn.debug_report || len(text) + conn.bytes > VOICE_RELAY_CAP / 4 do return
			importance = .Optional
		case "transcript.partial":
			importance = .Optional
		}
	}
	if len(text) > VOICE_RELAY_CAP-conn.bytes {
		// Keep draining the shared bridge socket; blocking it on one slow
		// browser would also stall commands and other calls. Keep required
		// controls in FIFO order, reclaiming diagnostics before PCM.
		if importance == .Optional do return
		if !conn.overload_logged {
			conn.overload_logged = true
			fmt.eprintfln("hub voice: session=%q stage=browser_relay queued_bytes=%d incoming_bytes=%d",
				frame.session_id, conn.bytes, len(text))
		}
		voice_live_reclaim(conn, len(text), .Optional)
		if importance == .Required do voice_live_reclaim(conn, len(text), .Audio)
		if len(text) > VOICE_RELAY_CAP-conn.bytes {
			// PCM frames are independent. The browser gets consecutive
			// sequence numbers for what was actually sent. Never silently
			// discard a required control if those alone exhaust the cap.
			if importance == .Required {
				fmt.eprintfln("hub voice: session=%q stage=browser_relay reason=required_control_overflow", frame.session_id)
				conn.failed = true
			}
			return
		}
	}
	append(&conn.inbox, Voice_Live_Queued{strings.clone(text, conn.allocator), importance})
	conn.bytes += len(text)
}

// Caller holds h.live.mutex. Trim the newest expendable records first so
// already queued playback can continue from its oldest retained samples.
voice_live_reclaim :: proc(conn: ^Voice_Live_Socket, incoming: int, target: Voice_Live_Importance) {
	for i := len(conn.inbox)-1; i >= 0 && incoming > VOICE_RELAY_CAP-conn.bytes; i -= 1 {
		if conn.inbox[i].importance != target do continue
		raw := conn.inbox[i].raw
		conn.bytes -= len(raw)
		ordered_remove(&conn.inbox, i)
		delete(raw, conn.allocator)
	}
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
	case "voice_codec", "transcript.partial", "transcript.final", "speech.ready", "meter.stt", "debug.stt":
		return stt
	case "tts.segment", "tts.segment.end", "tts.turn.end", "meter.tts", "debug.tts":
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
	first := conn.inbox[0].raw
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
	ok, _ := bridge_runtime.send_runtime_command_generation(h.bridges, project.Runtime_Command{bridge_id = target, body_json = string(bytes)}, generation)
	return ok
}

voice_live_json :: proc(socket: net.TCP_Socket, body: $T) -> bool {
	data, err := json.marshal(body, allocator = context.temp_allocator)
	return err == nil && write_ws_text_frame(socket, string(data))
}

voice_live_error :: proc(socket: net.TCP_Socket, err: string) {
	_ = voice_live_json(socket, c.Voice_Live_Control{type = "error", error = err})
}

Voice_Wake_Status :: struct {type, phase, agent, machine, provider, model, error: string}

voice_live_wake_status :: proc(h: ^Voice_Handlers, auth: c.Auth_Context, inst: ^d.Agent_Instance) -> Voice_Wake_Status {
	status := Voice_Wake_Status{type = "voice_status", phase = "ready", agent = inst.display_name, provider = inst.provider, model = inst.model}
	if machine, found, _ := bridge.get_bridge(h.bridge_info, auth, inst.bridge_id); found {
		status.machine = strings.clone(machine.label if machine.label != "" else machine.machine_hostname, context.temp_allocator)
		d.bridge_destroy(&machine)
	}
	if inst.runtime_status != "running" || inst.startup_status != "ready" do status.phase = "waking"
	return status
}

Voice_Wake_Job :: struct {
	h: ^Voice_Handlers,
	auth: c.Auth_Context,
	inst: ^d.Agent_Instance,
	call: voice.Call,
	provider, model, error: string,
	done: bool,
}

voice_live_start :: proc(raw: rawptr) {
	job := (^Voice_Wake_Job)(raw)
	defer sync.atomic_store(&job.done, true)
	h, auth, inst := job.h, job.auth, job.inst
	// Voice is a wake, never a request to relaunch a generation that
	// another concurrent Start action already brought up.
	fresh, ok, err := agent.start_instance_confirmed(h.agents, auth, inst.agent_instance_id, .User_Start, relaunch = false)
	started_here := ok
	if !ok && (err.code == .Bridge_Busy ||
		jsonx.extract_string(err.details_json, "code", top_level_only = true, allocator = context.temp_allocator) == "already_running") {
		fresh, ok = voice_live_join_start(h, auth, inst^, job.call)
	}
	if !ok {
		job.error = strings.clone(fmt.tprint(err.code), runtime.heap_allocator())
		return
	}
	defer d.agent_instance_destroy(&fresh)
	if started_here do publish_instance_changed(h.event_bus, fresh, "status_changed")
	job.provider = strings.clone(fresh.provider, runtime.heap_allocator())
	job.model = strings.clone(fresh.model, runtime.heap_allocator())
}

voice_live_wake_result :: proc(status: ^Voice_Wake_Status, job: ^Voice_Wake_Job) {
	if job.error != "" {
		status.phase, status.error = "failed", job.error
	} else {
		status.phase, status.provider, status.model = "ready", job.provider, job.model
	}
}

voice_live_wake_job_destroy :: proc(job: ^Voice_Wake_Job) {
	delete(job.provider, runtime.heap_allocator())
	delete(job.model, runtime.heap_allocator())
	delete(job.error, runtime.heap_allocator())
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
	if !authed {
		project.ws_track_rejected(project.WS_KIND_VOICE, "auth_failed")
		write_stream_error(socket, refusal)
		return
	}
	if auth.user_id == "" || (auth.kind != .Session && auth.kind != .OIDC) {
		project.ws_track_rejected(project.WS_KIND_VOICE, "auth_failed")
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
	if query_value(req.query, "debug_report") == "1" {
		opens[0].debug_report = true
		opens[1].debug_report = true
	}
	opens[0].browser_ogg_opus = query_value(req.query, "ogg_opus") == "1"
	if !write_user_ws_upgrade_response(socket, user_ws_accept_key(key)) do return
	// Budget admission (Q0 4): ws.connect and ws.voice (off until a value is chosen; the
	// voice service already allows one live call per audio focus).
	voice_lease, admitted := ws_admit(.Voice, auth.user_id, socket)
	if !admitted do return
	defer budget.release(&voice_lease)
	voice_call_relay(h, auth, call, socket, opens, targets, &inst)
}

voice_call_relay :: proc(h: ^Voice_Handlers, auth: c.Auth_Context, call: voice.Call, socket: net.TCP_Socket, frames: [2]c.Voice_Live_Open, targets: [2]string, inst: ^d.Agent_Instance = nil) {
	if !voice.call_event(&h.live.calls, call, .Heartbeat, time.now()) {
		current, found := voice.call_snapshot(&h.live.calls, call.owner, call.id, time.now())
		voice_live_focus_changed(socket, call, current, found)
		return
	}
	wire := fmt.tprintf("%s_%d", call.id, call.socket)
	conn := Voice_Live_Socket{stt_bridge = targets[0], tts_bridge = targets[1], allocator = context.allocator,
		debug_report = frames[0].debug_report,
		stt_generation = project.bridge_runtime_registry_generation(h.bridges, targets[0]),
		tts_generation = project.bridge_runtime_registry_generation(h.bridges, targets[1])}
	io := Voice_Live_IO{targets = targets, generations = {conn.stt_generation, conn.tts_generation}, allocator = context.allocator,
		debug_report = conn.debug_report}
	defer {
		delete(io.turn_id, io.allocator)
		delete(io.active_utterance, io.allocator)
		delete(io.pending_utterance, io.allocator)
		delete(io.rejected_utterance, io.allocator)
	}
	conn.inbox = make([dynamic]Voice_Live_Queued, conn.allocator)
	sync.mutex_lock(&h.live.mutex)
	h.live.sockets[wire] = &conn
	sync.mutex_unlock(&h.live.mutex)
	defer {
		sync.mutex_lock(&h.live.mutex)
		delete_key(&h.live.sockets, wire)
		for frame in conn.inbox do delete(frame.raw, conn.allocator)
		delete(conn.inbox)
		sync.mutex_unlock(&h.live.mutex)
	}
	opened := [2]bool{}
	combined := targets[0] == targets[1]
	tts_index := 0 if combined else 1
	// Combined attachments open both logical roles but the bridge does not
	// contact STT until speech.start. Separate STT attachments wait for ready.
	tts_frame := frames[tts_index]
	tts_frame.session_id = wire
	opened[tts_index] = voice_live_send(h, targets[tts_index], io.generations[tts_index], tts_frame)
	tts_available := opened[tts_index]
	if !tts_available && !voice_live_json(socket, c.Voice_Live_Control{type = "voice_tts_unavailable"}) do return

	job := Voice_Wake_Job{h = h, auth = auth, inst = inst, call = call}
	wake_thread: ^thread.Thread
	defer {
		if wake_thread != nil {
			// Revoke audio ownership before waiting for a bounded ordinary launch.
			voice.call_socket_closed(&h.live.calls, call, time.now())
			thread.join(wake_thread)
			thread.destroy(wake_thread)
		}
		voice_live_wake_job_destroy(&job)
	}
	// Fence speech before releasing retiring audio focus, even during wake.
	defer for yes, i in opened {
		if yes do _ = voice_live_send(h, targets[i], io.generations[i], c.Voice_Live_Frame{type = c.VOICE_CLOSE, session_id = wire})
	}
	status: Voice_Wake_Status
	ready := inst == nil
	failed_at: time.Time
	if inst != nil {
		status = voice_live_wake_status(h, auth, inst)
		if call.previous_agent_id != "" && !voice_transfer_ready(h, inst^) {
			// A stop between transfer and attachment must not launch it again.
			status.phase, status.error = "failed", "transfer_target_unavailable"
			failed_at = time.now()
		}
		if !voice_live_json(socket, status) do return
		if status.phase == "waking" {
			{
				context.allocator = runtime.heap_allocator() // the Thread record; joined before this request ends
				wake_thread = thread.create_and_start_with_data(&job, voice_live_start)
			}
			if wake_thread == nil {
				status.phase, status.error = "failed", "launch_unavailable"
				if !voice_live_json(socket, status) do return
				failed_at = time.now()
			}
		} else { ready = status.phase == "ready" }
	}
	open_stt := proc(h: ^Voice_Handlers, opened: ^[2]bool, frame: c.Voice_Live_Open, wire, target: string, generation: int, combined: bool) -> bool {
		if combined do return opened[0]
		request := frame
		request.session_id = wire
		opened[0] = voice_live_send(h, target, generation, request)
		return opened[0]
	}
	if ready && !open_stt(h, &opened, frames[0], wire, targets[0], io.generations[0], combined) {
		voice_live_error(socket, "voice_bridge_unavailable")
		return
	}

	reader := bridge_ws_reader_make(socket)
	defer bridge_ws_reader_destroy(&reader)
	reader.max_buffer_bytes = 8192
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return
	outer_temp := context.temp_allocator
	defer {
		context.temp_allocator = outer_temp
		virtual.arena_destroy(&arena)
	}
	context.temp_allocator = virtual.arena_allocator(&arena)
	next_ping := time.time_add(time.now(), voice.CALL_HEARTBEAT)
	next_up: u32
	for {
		free_all(context.temp_allocator)
		now := time.now()
		current, present := voice.call_snapshot(&h.live.calls, call.owner, call.id, now)
		if !present || current.epoch != call.epoch {
			voice_live_focus_changed(socket, call, current, present)
			return
		}
		if current.state != .Active || current.socket != call.socket {
			_ = voice_live_json(socket, struct{type, state, reason: string, counters: voice.Call_Counters}{
				"voice_call_state", voice_call_view(current).state, current.reason, current.counters})
			return
		}
		if wake_thread != nil && sync.atomic_load(&job.done) {
			thread.join(wake_thread)
			thread.destroy(wake_thread)
			wake_thread = nil
			voice_live_wake_result(&status, &job)
			if !voice_live_json(socket, status) {
				if status.phase == "failed" do _ = voice.call_event(&h.live.calls, call, .Hangup, now)
				return
			}
			if status.phase == "failed" {
				failed_at = now
			} else {
				ready = true
				if !open_stt(h, &opened, frames[0], wire, targets[0], io.generations[0], combined) {
					voice_live_error(socket, "voice_bridge_unavailable")
					return
				}
			}
		}
		if failed_at != {} && (!tts_available || time.diff(failed_at, now) >= 20*time.Second) {
			_ = voice.call_event(&h.live.calls, call, .Hangup, now)
			return
		}
		if (opened[0] && project.bridge_runtime_registry_generation(h.bridges, targets[0]) != conn.stt_generation) ||
			(opened[1] && project.bridge_runtime_registry_generation(h.bridges, targets[1]) != conn.tts_generation) {
			voice_live_error(socket, "voice_bridge_disconnected")
			return
		}
		if time.diff(next_ping, now) >= 0 {
			if !auth_svc.live_user_authorized(h.auth, auth) do return
			if !voice_live_json(socket, c.Voice_Live_Control{type = "ping"}) do return
			next_ping = time.time_add(now, voice.CALL_HEARTBEAT)
		}
		drained := 0
		for ; drained < VOICE_RELAY_BATCH; drained += 1 {
			raw, ok := voice_live_dequeue(h, &conn, context.temp_allocator)
			if !ok { voice_live_error(socket, "voice_backpressure"); return }
			if raw == "" do break
			if !ready && tts_available && jsonx.extract_string(raw, "type", top_level_only = true, allocator = context.temp_allocator) == c.VOICE_CLOSE {
				tts_available = false
				if !voice_live_json(socket, c.Voice_Live_Control{type = "voice_tts_unavailable"}) do return
				continue
			}
			if !voice_live_down(h, call, socket, &io, raw, now) do return
		}
		// A full batch can leave another bridge burst queued. Give browser
		// input a chance between batches (notably barge-in), without the
		// idle 50 ms read stalling a busy downlink.
		poll := VOICE_RELAY_BUSY_POLL if drained == VOICE_RELAY_BATCH else VOICE_RELAY_POLL
		body, received, reason := bridge_ws_read_frame(&reader, poll)
		if !received {
			if reason == .Read_Deadline do continue
			return
		}
		defer delete(body)
		owner, still_current := voice.call_snapshot(&h.live.calls, call.owner, call.id, time.now())
		if !still_current || owner.epoch != call.epoch {
			voice_live_focus_changed(socket, call, owner, still_current)
			return
		}
		if reader.last_opcode == 2 {
			if !ready do continue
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
		if !ready {
			kind := jsonx.extract_string(body, "type", top_level_only = true, allocator = context.temp_allocator)
			if kind != "hangup" && kind != "pong" && kind != "ping" &&
				(!tts_available || (kind != "tts.text" && kind != "tts.cancel")) { continue }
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
		sync.mutex_guard(voice_focus_lock(h, call.owner))
		_ = voice.call_release(&h.live.calls, call.owner, call.id, call.device_id, call.epoch, now)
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
	case "debug.stt", "debug.tts": return !io.debug_report || voice_live_json(socket, control)
	case "meter.stt": return voice.call_event(&h.live.calls, call, .STT, now)
	case "meter.tts": return voice.call_event(&h.live.calls, call, .TTS, now)
	case "speech.ready":
		if control.error != "" do control.error = c.voice_live_error_code(control.error, .STT)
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
	case "tts.segment", "tts.segment.end", "tts.turn.end":
		return control.turn_seq != io.turn_seq || control.turn_id != io.turn_id || io.turn_cancelled || voice_live_json(socket, control)
	case "error":
		// Older bridges can still send their raw adapter error. Never relay it to the browser.
		return voice_live_json(socket, c.Voice_Live_Control{type = "error", error = c.voice_live_error_code(control.error)})
	case "voice_codec", "transcript.partial", "transcript.final":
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
