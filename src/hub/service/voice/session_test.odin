package voice

import "core:testing"
import "core:time"

@(test)
voice_call_move_revokes_before_new_device_can_attach :: proc(t: ^testing.T) {
	r: Call_Registry
	call_registry_init(&r)
	defer call_registry_destroy(&r)
	now := time.time_add(time.Time{}, 1000*time.Second)
	desired := Call{id = "call", owner = "user", agent_instance_id = "agent", device_id = "desktop"}
	first, result := call_select(&r, desired, {}, now)
	testing.expect_value(t, result, Call_Result.OK)
	old, attached := call_attach(&r, "user", first.id, desired.device_id, first.epoch, now)
	testing.expect(t, attached)
	testing.expect(t, call_event(&r, old, .Speech_Start, now))
	desired.device_id = "mobile"
	busy, result2 := call_select(&r, desired, {}, now)
	testing.expect_value(t, result2, Call_Result.Busy)
	testing.expect_value(t, busy.device_id, "desktop")
	moved, result3 := call_select(&r, desired, {.Move, first.id, first.epoch, ""}, now)
	testing.expect_value(t, result3, Call_Result.OK)
	testing.expect_value(t, moved.id, first.id)
	testing.expect_value(t, moved.epoch, first.epoch+1)
	testing.expect(t, !call_event(&r, old, .Audio, now))
	_, early := call_attach(&r, "user", moved.id, desired.device_id, moved.epoch, now)
	testing.expect(t, !early, "don't start playback before the revocation socket drained")
	call_socket_closed(&r, old, now)
	_, old_can_attach := call_attach(&r, "user", moved.id, "desktop", first.epoch, now)
	testing.expect(t, !old_can_attach)
	phone, can_attach := call_attach(&r, "user", moved.id, desired.device_id, moved.epoch, now)
	testing.expect(t, can_attach)
	_, stale := call_select(&r, desired, {.Move, first.id, first.epoch, ""}, now)
	testing.expect_value(t, stale, Call_Result.Stale)
	call_socket_closed(&r, old, now)
	testing.expect(t, call_event(&r, phone, .Heartbeat, now), "stale teardown must not pause the new socket")
	_, cross_owner := call_attach(&r, "other", moved.id, desired.device_id, moved.epoch, now)
	testing.expect(t, !cross_owner)
}

@(test)
voice_call_move_retargets_same_device_and_fences_old_attachment :: proc(t: ^testing.T) {
	r: Call_Registry
	call_registry_init(&r)
	defer call_registry_destroy(&r)
	now := time.time_add(time.Time{}, 1000*time.Second)
	desired := Call{id = "call", owner = "user", agent_instance_id = "atlas", conversation_id = "chat_atlas", device_id = "desktop"}
	first, _ := call_select(&r, desired, {}, now)
	old, ok := call_attach(&r, first.owner, first.id, first.device_id, first.epoch, now)
	if !testing.expect(t, ok) do return
	testing.expect(t, call_event(&r, old, .Speech_Start, now))

	desired.agent_instance_id, desired.conversation_id = "scout", "chat_scout"
	moved, result := call_select(&r, desired, {.Move, first.id, first.epoch, ""}, now)
	if !testing.expect_value(t, result, Call_Result.OK) do return
	testing.expect_value(t, moved.id, first.id)
	testing.expect_value(t, moved.epoch, first.epoch+1)
	testing.expect(t, !call_event(&r, old, .Audio, now))
	testing.expect(t, !call_event(&r, old, .TTS, now))
	_, premature := call_attach(&r, moved.owner, moved.id, moved.device_id, moved.epoch, now)
	testing.expect(t, !premature, "old transport must finish before the new agent can receive audio")
	call_socket_closed(&r, old, now)

	next, attached := call_attach(&r, moved.owner, moved.id, moved.device_id, moved.epoch, now)
	if !testing.expect(t, attached) do return
	testing.expect_value(t, next.agent_instance_id, "scout")
	testing.expect_value(t, next.conversation_id, "chat_scout")
	testing.expect(t, !call_event(&r, next, .Audio, now), "do not carry an old utterance to the new agent")
	testing.expect(t, call_event(&r, next, .Speech_Start, now))
	testing.expect(t, call_event(&r, next, .Audio, now))
	testing.expect(t, call_event(&r, next, .TTS, now))
}

@(test)
voice_call_resume_grace_and_missed_heartbeats :: proc(t: ^testing.T) {
	r: Call_Registry
	call_registry_init(&r)
	defer call_registry_destroy(&r)
	now := time.time_add(time.Time{}, 1000*time.Second)
	desired := Call{id = "call", owner = "user", agent_instance_id = "agent", device_id = "desktop"}
	first, _ := call_select(&r, desired, {}, now)
	old, _ := call_attach(&r, "user", first.id, desired.device_id, first.epoch, now)
	lost := time.time_add(now, 3*CALL_HEARTBEAT)
	paused, ok := call_snapshot(&r, "user", first.id, lost)
	testing.expect(t, ok)
	testing.expect_value(t, paused.state, Call_State.Paused)
	testing.expect(t, !call_event(&r, old, .Heartbeat, lost))
	call_socket_closed(&r, old, lost)
	resumed_at := time.time_add(lost, CALL_DEVICE_GRACE-time.Second)
	new, resumed := call_attach(&r, "user", first.id, desired.device_id, first.epoch, resumed_at)
	testing.expect(t, resumed)
	testing.expect(t, new.socket != old.socket)
	call_socket_closed(&r, new, resumed_at)
	ended_at := time.time_add(resumed_at, CALL_DEVICE_GRACE)
	ended, present := call_snapshot(&r, "user", first.id, ended_at)
	testing.expect(t, present)
	testing.expect_value(t, ended.state, Call_State.Ended)
	testing.expect_value(t, ended.reason, "device_lost")
	_, expired := call_attach(&r, "user", first.id, desired.device_id, first.epoch, ended_at)
	testing.expect(t, !expired)
}

@(test)
voice_call_silent_for_ten_minutes_keeps_zero_cost :: proc(t: ^testing.T) {
	r: Call_Registry
	call_registry_init(&r)
	defer call_registry_destroy(&r)
	now := time.time_add(time.Time{}, 1000*time.Second)
	desired := Call{id = "call", owner = "user", conversation_id = "chat", agent_instance_id = "agent", device_id = "desktop"}
	first, _ := call_select(&r, desired, {}, now)
	socket, attached := call_attach(&r, "user", first.id, desired.device_id, first.epoch, now)
	testing.expect(t, attached)
	for _ in 0..<int(10*time.Minute/CALL_HEARTBEAT) {
		now = time.time_add(now, CALL_HEARTBEAT)
		testing.expect(t, call_event(&r, socket, .Heartbeat, now))
		testing.expect(t, !call_event(&r, socket, .Audio, now), "idle audio cannot reach the bridge")
	}
	call_count_message(&r, "user", "unrelated", now)
	call, alive := call_snapshot(&r, "user", first.id, now)
	testing.expect(t, alive)
	testing.expect_value(t, call.state, Call_State.Active)
	testing.expect_value(t, call.counters, Call_Counters{})
}

@(test)
voice_agent_handoff_reuses_move_and_allows_only_the_device_to_follow :: proc(t: ^testing.T) {
	r: Call_Registry
	call_registry_init(&r)
	defer call_registry_destroy(&r)
	now := time.time_add(time.Time{}, 1000*time.Second)
	atlas := Call{id = "call", owner = "user", agent_instance_id = "atlas", conversation_id = "chat_atlas", device_id = "desktop"}
	first, _ := call_select(&r, atlas, {}, now)
	old, attached := call_attach(&r, atlas.owner, atlas.id, atlas.device_id, first.epoch, now)
	if !testing.expect(t, attached) do return
	testing.expect(t, call_event(&r, old, .Speech_Start, now))
	scout := atlas
	scout.agent_instance_id, scout.conversation_id = "scout", "chat_scout"
	_, forbidden := call_select(&r, scout, {.Move, first.id, first.epoch, "bystander"}, now)
	testing.expect_value(t, forbidden, Call_Result.Not_Holder)
	next, moved := call_select(&r, scout, {.Move, first.id, first.epoch, "atlas"}, now)
	if !testing.expect_value(t, moved, Call_Result.OK) do return
	testing.expect_value(t, next.previous_agent_id, "atlas")
	testing.expect_value(t, next.epoch, first.epoch + 1)
	testing.expect(t, !call_event(&r, old, .Audio, now))
	testing.expect(t, !call_matches_device(next, next.id, "other tab", first.epoch))
	testing.expect(t, call_matches_device(next, next.id, first.device_id, first.epoch))
	_, pending := call_attach(&r, next.owner, next.id, next.device_id, next.epoch, now)
	testing.expect(t, !pending, "the recipient must not attach until the previous relay retires")
	call_socket_closed(&r, old, now)
	_, stale := call_select(&r, atlas, {.Move, next.id, first.epoch, "scout"}, now)
	testing.expect_value(t, stale, Call_Result.Stale)
	back, returned := call_select(&r, atlas, {.Move, next.id, next.epoch, "scout"}, now)
	testing.expect_value(t, returned, Call_Result.OK)
	testing.expect_value(t, back.previous_agent_id, "scout")
	testing.expect(t, call_release(&r, first.owner, first.id, first.device_id, first.epoch, now), "hangup must win even if the browser missed both handoffs")
	_, still_active := call_current(&r, first.owner, now)
	testing.expect(t, !still_active)
}

@(test)
voice_handoff_expiry_is_decided_at_admission_not_after_summary_is_saved :: proc(t: ^testing.T) {
	for save_succeeds in ([]bool{true, false}) {
		r: Call_Registry
		call_registry_init(&r)
		defer call_registry_destroy(&r)
		now := time.time_add(time.Time{}, 1000*time.Second)
		wanted := Call{id = "call", owner = "user", agent_instance_id = "atlas", device_id = "desktop"}
		orig, _ := call_select(&r, wanted, {}, now)
		attached, ok := call_attach(&r, orig.owner, orig.id, orig.device_id, orig.epoch, now)
		if !testing.expect(t, ok) do return
		call_socket_closed(&r, attached, now)
		admitted_at := time.time_add(now, CALL_DEVICE_GRACE-time.Millisecond)
		saved_at := time.time_add(now, CALL_DEVICE_GRACE+time.Millisecond)
		if !testing.expect(t, call_begin_handoff(&r, orig, admitted_at)) do return

		// The production reaper and reader may run while the canonical write
		// spans the old attachment grace deadline.
		call_reap(&r, saved_at)
		during, found := call_snapshot(&r, orig.owner, orig.id, saved_at)
		testing.expect(t, found && during.epoch == orig.epoch && during.agent_instance_id == orig.agent_instance_id)
		if !save_succeeds {
			call_cancel_handoff(&r, orig, saved_at)
			_, live := call_current(&r, orig.owner, saved_at)
			testing.expect(t, !live, "a failed write must release the pin and allow normal expiry")
			testing.expect(t, !call_begin_handoff(&r, orig, saved_at), "expiry before admission must be refused")
			continue
		}
		wanted.agent_instance_id = "scout"
		moved, result := call_select(&r, wanted, {.Move, orig.id, orig.epoch, "atlas"}, saved_at)
		if !testing.expect_value(t, result, Call_Result.OK) do return
		testing.expect_value(t, moved.agent_instance_id, "scout")
		testing.expect_value(t, moved.epoch, orig.epoch+1)
		_, resumed := call_attach(&r, moved.owner, moved.id, moved.device_id, moved.epoch, saved_at)
		testing.expect(t, resumed, "an admitted move gets a new attachment grace window")
	}
}
