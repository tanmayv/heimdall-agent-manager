package main

// Boundary usage flush (REQ-TTU-8, task-level token usage plan 4.3 "Boundary
// lag at a grant"). The hub attributes each status frame's usage delta to the
// claim the instance holds when the frame arrives. Token snapshots are
// throttled (BRIDGE_EXT_TOKEN_PUSH_MIN_INTERVAL_MS), so without a flush the
// first frame after a grant can carry up to one interval of usage spent under
// the previous claim (or none). Before a claim-changing verb is relayed, the
// bridge therefore pushes the instance's pending snapshot unthrottled and
// waits, briefly, for the hub to ack it: the hub applies a status frame
// (bridge_apply_token_usage_members) before it acks it, so an acked flush has
// been attributed before the verb's request is sent.
//
// The flush is best effort and can never fail, block or reorder the verb: it
// runs on the verb's own thread before the relay, its outcome is ignored, it is
// skipped when there is nothing to send or no hub session, and the wait is
// bounded by bridge_token_flush_wait_ms. A hub that never acks (or fails to
// apply the snapshot) costs at most that wait.

import "core:sync"
import "core:time"

BRIDGE_TOKEN_FLUSH_WAIT_MS :: 1_000
BRIDGE_TOKEN_FLUSH_POLL_MS :: 5

// Upper bound of one flush wait; tests shorten it.
bridge_token_flush_wait_ms: i64 = BRIDGE_TOKEN_FLUSH_WAIT_MS

Bridge_Token_Flush_Outcome :: enum {
	Skipped,   // not a flush verb, no instance or no pending token change
	Hub_Down,  // no hub session: nothing is queued, the verb fails on its own
	Acked,     // the hub acked a frame built after the flush was requested
	Timed_Out, // no ack within bridge_token_flush_wait_ms; the verb goes ahead
}

// bridge_token_flush_method reports whether method can change the caller's
// claim, so the usage spent before it must reach the hub first: the verbs that
// may grant (lease next, claim, switch) and those that end or park a claim
// (lease submit, handoff, review post).
bridge_token_flush_method :: proc(method: string) -> bool {
	switch method {
	case "agent.lease.next", "agent.lease.claim", "agent.lease.switch",
	     "agent.lease.submit", "agent.lease.handoff", "agent.review.post":
		return true
	}
	return false
}

// bridge_token_flush_before_verb pushes instance_id's pending token snapshot
// and waits (bounded) for the hub's ack. Takes no lock across the wait; never
// holds bridge_ext_mutex and bridge_runtime_mutex together.
bridge_token_flush_before_verb :: proc(instance_id: string) -> Bridge_Token_Flush_Outcome {
	if instance_id == "" do return .Skipped
	if !sync.atomic_load(&bridge_hub_runtime_up) do return .Hub_Down
	target: u64
	{
		sync.mutex_lock(&bridge_ext_mutex)
		defer sync.mutex_unlock(&bridge_ext_mutex)
		s := bridge_token_flush_state_locked(instance_id)
		// A clean snapshot was already handed to the hub loop with every
		// frame since its last change; nothing to flush.
		if s == nil || s.token_usage.updated_at_ms == 0 || !s.token_usage.dirty do return .Skipped
		// Any frame built from now on carries the pending change (it is
		// serialized from current state), so the next one is enough.
		target = s.status_frames_sent + 1
	}
	sync.mutex_lock(&bridge_runtime_mutex)
	bridge_runtime_enqueue_status_push_locked(instance_id)
	sync.mutex_unlock(&bridge_runtime_mutex)

	deadline := bridge_runtime_now_ms() + max(bridge_token_flush_wait_ms, 0)
	for {
		if bridge_token_flush_acked(instance_id, target) do return .Acked
		if !sync.atomic_load(&bridge_hub_runtime_up) do return .Hub_Down
		if bridge_runtime_now_ms() >= deadline {
			// A frame the hub never acked (a lost ack, or a send that failed
			// without dropping the connection) would otherwise make every later
			// flush of this instance wait the full bound until a reconnect.
			bridge_token_flush_sync_instance(instance_id)
			return .Timed_Out
		}
		time.sleep(BRIDGE_TOKEN_FLUSH_POLL_MS * time.Millisecond)
	}
}

// bridge_token_flush_note_ack counts one agent_instance_status_ack. Acks are
// never counted ahead of the frames sent, so an ack of a frame the bridge did
// not count cannot release a later flush early.
bridge_token_flush_note_ack :: proc(instance_id: string) {
	if instance_id == "" do return
	sync.mutex_lock(&bridge_ext_mutex)
	defer sync.mutex_unlock(&bridge_ext_mutex)
	s := bridge_token_flush_state_locked(instance_id)
	if s != nil && s.status_frames_acked < s.status_frames_sent do s.status_frames_acked += 1
}

// bridge_token_flush_sync_counters marks every sent frame as acked. Called when
// the hub session starts or ends: frames in flight on a closed connection are
// never acked, and a waiting flush must not wait for them.
bridge_token_flush_sync_counters :: proc() {
	sync.mutex_lock(&bridge_ext_mutex)
	defer sync.mutex_unlock(&bridge_ext_mutex)
	for &s in bridge_ext_states do s.status_frames_acked = s.status_frames_sent
}

// bridge_token_flush_sync_instance marks instance_id's sent frames as acked
// (after a timed-out flush), so a drift costs one wait, not one per verb.
bridge_token_flush_sync_instance :: proc(instance_id: string) {
	sync.mutex_lock(&bridge_ext_mutex)
	defer sync.mutex_unlock(&bridge_ext_mutex)
	if s := bridge_token_flush_state_locked(instance_id); s != nil do s.status_frames_acked = s.status_frames_sent
}

@(private = "file")
bridge_token_flush_acked :: proc(instance_id: string, target: u64) -> bool {
	sync.mutex_lock(&bridge_ext_mutex)
	defer sync.mutex_unlock(&bridge_ext_mutex)
	s := bridge_token_flush_state_locked(instance_id)
	// The state is gone (instance removed): nothing left to wait for.
	return s == nil || s.status_frames_acked >= target
}

@(private = "file")
bridge_token_flush_state_locked :: proc(instance_id: string) -> ^Bridge_Ext_Instance_State {
	for &s in bridge_ext_states do if s.agent_instance_id == instance_id do return &s
	return nil
}
