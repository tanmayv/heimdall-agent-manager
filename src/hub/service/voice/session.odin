package voice

import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"

CALL_HEARTBEAT :: 20 * time.Second
CALL_DEVICE_GRACE :: 2 * time.Minute
CALL_MAX_DURATION :: 2 * time.Hour
CALL_IDLE_LIMIT :: 30 * time.Minute
CALL_UTTERANCE_LIMIT :: 60 * time.Second

Call_State :: enum { Active, Paused, Ended }
Call_Counters :: struct {
	stt_requests, tts_requests, messages: int,
}

Call :: struct {
	id, owner, agent_instance_id, conversation_id, device_id: string,
	agent_name, previous_agent_id: string,
	device_epoch: u64, // floor for follow/hangup across agent-initiated moves only
	stt_provider_id, tts_provider_id, stt_bridge_id, tts_bridge_id: string,
	epoch, socket, retiring: u64,
	state: Call_State,
	handoff_pending: bool, // a checked move is reserved while its summary is saved
	created, heartbeat, activity, paused, utterance: time.Time,
	idle_limit: time.Duration,
	counters: Call_Counters,
	reason: string,
}

Call_Registry :: struct {
	mutex: sync.Mutex,
	calls: map[string]Call,
	allocator: mem.Allocator,
	next_socket: u64,
}

Call_Change :: enum { Start, Move, Replace }
Call_Result :: enum { OK, Busy, Stale, Not_Found, Not_Holder }
Call_Request :: struct {
	change: Call_Change,
	expected_id: string,
	expected_epoch: u64,
	expected_holder: string, // nonempty only for an authenticated agent move
}

// The registry owns only focus and numeric metrics, never speech payloads.
// Returned snapshots are copied into the caller's allocator under the lock.
call_registry_init :: proc(r: ^Call_Registry, allocator := context.allocator) {
	r.allocator = allocator
	r.calls = make(map[string]Call, allocator)
}

call_registry_destroy :: proc(r: ^Call_Registry) {
	for _, c in r.calls {
		copy := c
		call_free(&copy, r.allocator)
	}
	delete(r.calls)
	r^ = {}
}

@(private)
call_clone :: proc(c: Call, allocator: mem.Allocator) -> (out: Call) {
	out = c
	out.id = strings.clone(c.id, allocator)
	out.owner = strings.clone(c.owner, allocator)
	out.agent_instance_id = strings.clone(c.agent_instance_id, allocator)
	out.conversation_id = strings.clone(c.conversation_id, allocator)
	out.device_id = strings.clone(c.device_id, allocator)
	out.agent_name = strings.clone(c.agent_name, allocator)
	out.previous_agent_id = strings.clone(c.previous_agent_id, allocator)
	out.stt_provider_id = strings.clone(c.stt_provider_id, allocator)
	out.tts_provider_id = strings.clone(c.tts_provider_id, allocator)
	out.stt_bridge_id = strings.clone(c.stt_bridge_id, allocator)
	out.tts_bridge_id = strings.clone(c.tts_bridge_id, allocator)
	return
}

@(private)
call_free :: proc(c: ^Call, allocator: mem.Allocator) {
	delete(c.id, allocator)
	delete(c.owner, allocator)
	delete(c.agent_instance_id, allocator)
	delete(c.conversation_id, allocator)
	delete(c.device_id, allocator)
	delete(c.agent_name, allocator)
	delete(c.previous_agent_id, allocator)
	delete(c.stt_provider_id, allocator)
	delete(c.tts_provider_id, allocator)
	delete(c.stt_bridge_id, allocator)
	delete(c.tts_bridge_id, allocator)
	c^ = {}
}

@(private)
call_elapsed :: proc(now, then: time.Time, limit: time.Duration) -> bool {
	return time.diff(then, now) >= limit
}

@(private)
call_expire :: proc(c: ^Call, now: time.Time) {
	if c.state == .Ended || c.handoff_pending do return
	if c.state == .Active && call_elapsed(now, c.heartbeat, 3 * CALL_HEARTBEAT) {
		c.state = .Paused
		c.paused = time.time_add(c.heartbeat, 3 * CALL_HEARTBEAT)
		c.retiring, c.socket = c.socket, 0
		c.utterance = {}
	}
	switch {
	case c.state == .Paused && call_elapsed(now, c.paused, CALL_DEVICE_GRACE):
		c.state, c.reason = .Ended, "device_lost"
	case call_elapsed(now, c.created, CALL_MAX_DURATION):
		c.state, c.reason = .Ended, "call_limit"
	case call_elapsed(now, c.activity, c.idle_limit):
		c.state, c.reason = .Ended, "silence"
	}
	if c.state == .Ended && c.socket != 0 do c.retiring, c.socket = c.socket, 0
}

@(private)
call_remove :: proc(r: ^Call_Registry, c: Call) {
	delete_key(&r.calls, c.owner)
	copy := c
	call_free(&copy, r.allocator)
}

call_select :: proc(r: ^Call_Registry, desired: Call, req: Call_Request, now: time.Time, allocator := context.temp_allocator) -> (Call, Call_Result) {
	sync.mutex_guard(&r.mutex)
	retiring: u64
	if c, exists := &r.calls[desired.owner]; exists {
		call_expire(c, now)
		if c.state != .Ended {
			if c.handoff_pending && req.expected_holder == "" do return call_clone(c^, allocator), .Busy
			if req.change == .Start {
				if c.device_id == desired.device_id && c.agent_instance_id == desired.agent_instance_id {
					return call_clone(c^, allocator), .OK
				}
				return call_clone(c^, allocator), .Busy
			}
			if req.expected_holder != "" {
				if req.expected_holder != c.agent_instance_id do return {}, .Not_Holder
				if req.change != .Move || desired.device_id != c.device_id do return {}, .Stale
			}
			if req.expected_id != c.id || req.expected_epoch != c.epoch do return call_clone(c^, allocator), .Stale
			if req.change == .Move {
				// Device and routing changes share the same epoch fence. A
				// move on the same device must retire the old relay too.
				if c.device_id != desired.device_id || c.agent_instance_id != desired.agent_instance_id ||
				   c.conversation_id != desired.conversation_id {
					next_device := strings.clone(desired.device_id, r.allocator)
					next_agent := strings.clone(desired.agent_instance_id, r.allocator)
					next_conversation := strings.clone(desired.conversation_id, r.allocator)
					next_name := strings.clone(desired.agent_name, r.allocator)
					next_previous := "" if req.expected_holder == "" else strings.clone(c.agent_instance_id, r.allocator)
					delete(c.agent_name, r.allocator)
					delete(c.previous_agent_id, r.allocator)
					c.agent_name, c.previous_agent_id = next_name, next_previous
					delete(c.device_id, r.allocator)
					delete(c.agent_instance_id, r.allocator)
					delete(c.conversation_id, r.allocator)
					c.device_id, c.agent_instance_id, c.conversation_id = next_device, next_agent, next_conversation
					c.epoch += 1
					if req.expected_holder == "" do c.device_epoch = c.epoch
					if c.socket != 0 do c.retiring = c.socket
					c.socket = 0
					c.state, c.paused, c.heartbeat = .Paused, now, now
					c.utterance = {}
				}
				c.handoff_pending = false
				return call_clone(c^, allocator), .OK
			}
		} else if req.change != .Start {
			return call_clone(c^, allocator), .Stale
		}
		retiring = c.socket if c.socket != 0 else c.retiring
		call_remove(r, c^)
	} else if req.change != .Start {
		return {}, .Not_Found
	}
	new_call := call_clone(desired, r.allocator)
	new_call.epoch, new_call.device_epoch = 1, 1
	new_call.retiring = retiring
	new_call.state = .Active
	new_call.created, new_call.heartbeat, new_call.activity = now, now, now
	if new_call.idle_limit <= 0 do new_call.idle_limit = CALL_IDLE_LIMIT
	r.calls[new_call.owner] = new_call
	return call_clone(new_call, allocator), .OK
}

call_attach :: proc(r: ^Call_Registry, owner, id, device: string, epoch: u64, now: time.Time, allocator := context.temp_allocator) -> (Call, bool) {
	sync.mutex_guard(&r.mutex)
	c, exists := &r.calls[owner]
	if !exists || c.id != id do return {}, false
	call_expire(c, now)
	if c.state == .Ended || c.device_id != device || c.epoch != epoch || c.socket != 0 || c.retiring != 0 do return {}, false
	r.next_socket += 1
	c.socket = r.next_socket
	c.state, c.heartbeat, c.paused = .Active, now, {}
	return call_clone(c^, allocator), true
}

call_snapshot :: proc(r: ^Call_Registry, owner, id: string, now: time.Time, allocator := context.temp_allocator) -> (Call, bool) {
	sync.mutex_guard(&r.mutex)
	c, exists := &r.calls[owner]
	if !exists || c.id != id do return {}, false
	call_expire(c, now)
	result := call_clone(c^, allocator)
	if c.state == .Ended && c.retiring == 0 do call_remove(r, c^)
	return result, true
}

// Explicit hang-up is fenced by the focus claim, not a socket. The same
// owner can release before attachment, while paused or across a same-device
// agent transfer, but cannot end a user-moved call. Keep any retiring socket
// fenced until transport drains it.
call_release :: proc(r: ^Call_Registry, owner, id, device: string, epoch: u64, now: time.Time) -> bool {
	sync.mutex_guard(&r.mutex)
	c, exists := &r.calls[owner]
	if !exists || c.handoff_pending || !call_matches_device(c^, id, device, epoch) do return false
	call_expire(c, now)
	if c.state == .Ended do return false
	call_end_hangup(c)
	return true
}

@(private)
call_end_hangup :: proc(c: ^Call) {
	if c.socket != 0 do c.retiring = c.socket
	c.state, c.reason, c.socket, c.utterance = .Ended, "hangup", 0, {}
}

Call_Event :: enum { Heartbeat, Speech_Start, Audio, Speech_End, Speech_Discard, STT, TTS, Message, Disconnect, Hangup }

call_event :: proc(r: ^Call_Registry, call: Call, event: Call_Event, now: time.Time) -> bool {
	sync.mutex_guard(&r.mutex)
	c, exists := &r.calls[call.owner]
	if !exists || c.id != call.id do return false
	call_expire(c, now)
	if c.state != .Active || c.socket == 0 || c.socket != call.socket do return false
	switch event {
	case .Heartbeat: c.heartbeat = now
	case .Speech_Start:
		if c.utterance != {} do return false
		c.utterance, c.activity = now, now
	case .Audio:
		if c.utterance == {} || call_elapsed(now, c.utterance, CALL_UTTERANCE_LIMIT) do return false
	case .Speech_End, .Speech_Discard:
		if c.utterance == {} do return false
		elapsed := call_elapsed(now, c.utterance, CALL_UTTERANCE_LIMIT)
		c.utterance = {}
		if elapsed && event == .Speech_End do return false
	case .STT: c.counters.stt_requests += 1
	case .TTS: c.counters.tts_requests += 1
	case .Message: c.counters.messages += 1
	case .Disconnect:
		c.state, c.paused, c.socket, c.utterance = .Paused, now, 0, {}
	case .Hangup:
		if c.handoff_pending do return false
		call_end_hangup(c)
	}
	return true
}

// The transport's timer reaps rows with no attached socket. Attached sockets
// observe their own expiry first so they can report the terminal reason.
call_reap :: proc(r: ^Call_Registry, now: time.Time) {
	sync.mutex_guard(&r.mutex)
	expired: [dynamic]Call
	expired.allocator = context.temp_allocator
	for _, &c in r.calls {
		if c.socket != 0 || c.retiring != 0 do continue
		call_expire(&c, now)
		if c.state == .Ended do append(&expired, c)
	}
	for c in expired do call_remove(r, c)
}

// Called only after transport stops forwarding and has sent voice_close on its
// bridge streams. An older generation can never release a newer attachment.
call_socket_closed :: proc(r: ^Call_Registry, call: Call, now: time.Time) {
	if call.socket == 0 do return
	sync.mutex_guard(&r.mutex)
	c, exists := &r.calls[call.owner]
	if !exists do return
	if c.retiring == call.socket do c.retiring = 0
	if c.id != call.id || c.socket != call.socket do return
	call_expire(c, now)
	if c.retiring == call.socket do c.retiring = 0
	if c.state == .Active {
		c.state, c.socket, c.paused, c.utterance = .Paused, 0, now, {}
	}
}

// Observes a committed message on the canonical chat ingress path. Counting a
// call message must never create, reject or deliver a chat message.
call_count_message :: proc(r: ^Call_Registry, owner, conversation: string, now: time.Time) {
	sync.mutex_guard(&r.mutex)
	c, exists := &r.calls[owner]
	if !exists || c.conversation_id != conversation do return
	call_expire(c, now)
	if c.state == .Active && c.socket != 0 {
		c.counters.messages += 1
		c.activity = now
	}
}

// A device can follow only its own uninterrupted chain of focus epochs.
call_matches_device :: proc(c: Call, id, device: string, epoch: u64) -> bool {
	return c.id == id && c.device_id == device && epoch >= c.device_epoch && epoch <= c.epoch && epoch != 0
}

call_current :: proc(r: ^Call_Registry, owner: string, now: time.Time, allocator := context.temp_allocator) -> (Call, bool) {
	sync.mutex_guard(&r.mutex)
	c, exists := &r.calls[owner]
	if !exists do return {}, false
	call_expire(c, now)
	if c.state == .Ended do return {}, false
	return call_clone(c^, allocator), true
}

// Reserve the already selected holder/epoch before the caller saves the summary.
// This is the expiry admission point. Reaping or socket teardown can run while
// the canonical message write is in flight, but cannot invalidate that admission.
// The transport serializes user focus mutations with this short reservation.
call_begin_handoff :: proc(r: ^Call_Registry, expected: Call, now: time.Time) -> bool {
	sync.mutex_guard(&r.mutex)
	c, exists := &r.calls[expected.owner]
	if !exists || c.handoff_pending || c.id != expected.id || c.epoch != expected.epoch ||
		c.agent_instance_id != expected.agent_instance_id {
		return false
	}
	call_expire(c, now)
	if c.state == .Ended do return false
	c.handoff_pending = true
	return true
}

call_cancel_handoff :: proc(r: ^Call_Registry, expected: Call, now: time.Time) {
	sync.mutex_guard(&r.mutex)
	c, exists := &r.calls[expected.owner]
	if !exists || !c.handoff_pending || c.id != expected.id || c.epoch != expected.epoch do return
	c.handoff_pending = false
	call_expire(c, now)
}
