package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import httpc "odin_test:lib/httpc"

// REQ-TTU-8: before a claim-changing verb is relayed, the bridge pushes the
// pending token snapshot unthrottled and waits (bounded) for the hub's ack.
// The hub loop is faked by a thread that drains this instance's queued status
// push, builds the frame like bridge_instance_status_json does and, unless the
// hub is failing, acks it.

@(private = "file")
Flush_Fake_Hub :: struct {
	instance_id: string,
	ack:         bool, // false: the hub never acks (it failed to apply the frame)
	stop:        bool, // atomic
	mutex:       sync.Mutex,
	log:         [dynamic]string, // "snapshot" | "verb", in hub arrival order
}

// One fake hub per test; the relay hook reaches it here. Guarded by
// bridge_test_config_mutex, which both relay tests hold.
@(private = "file")
flush_hub: ^Flush_Fake_Hub

@(private = "file")
flush_hub_note :: proc(h: ^Flush_Fake_Hub, entry: string) {
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	append(&h.log, entry)
}

@(private = "file")
flush_hub_loop :: proc(h: ^Flush_Fake_Hub) {
	for !sync.atomic_load(&h.stop) {
		queued := false
		sync.mutex_lock(&bridge_runtime_mutex)
		for id, i in bridge_runtime_status_outgoing {
			if id != h.instance_id do continue
			ordered_remove(&bridge_runtime_status_outgoing, i)
			delete(id, runtime.default_allocator())
			queued = true
			break
		}
		sync.mutex_unlock(&bridge_runtime_mutex)
		if queued {
			b := strings.builder_make()
			bridge_ext_token_usage_field(&b, h.instance_id, 1, bridge_runtime_now_ms())
			if strings.contains(strings.to_string(b), `"token_usage":`) do flush_hub_note(h, "snapshot")
			strings.builder_destroy(&b)
			if h.ack {
				ack := fmt.aprintf(`{{"type":"agent_instance_status_ack","protocol_version":1,"payload":{{"agent_instance_id":"%s","applied":true,"state_seq":1,"runtime_status":"running"}}}}`, h.instance_id)
				bridge_hub_cmd_agent_instance_status_ack(nil, ack)
				delete(ack)
			}
		}
		free_all(context.temp_allocator)
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
flush_verb_fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	if flush_hub != nil do flush_hub_note(flush_hub, "verb")
	return {status = 200, body = transmute([]byte)strings.clone(`{"accepted":true}`)}, .None
}

// flush_seed gives instance_id a token snapshot with a change still held back
// by the push throttle, and nothing queued for it yet.
@(private = "file")
flush_seed :: proc(t: ^testing.T, id: string) {
	raw := strings.concatenate({
		`{"schema":"ham.ext.v1","provider":"claude","ext_version":"0.1.0","event":"tool.end","ts":"2026-12-23T10:00:00Z","session_id":"sess-flush",`,
		`"tool":{"name":"Read","use_id":"tu_1"},"metrics":{"input_bytes":40,"response_bytes":400,"est_tokens":120},`,
		`"usage":{"context_tokens":1000,"output_tokens_total":10,"source":"claude_transcript"}}`,
	}, context.temp_allocator)
	res := bridge_ext_ingest(Bridge_Local_Agent_Token_Record{agent_instance_id = id, instance_token = "tok_test", role = .Agent}, raw, bridge_runtime_now_ms())
	bridge_ext_ingest_result_destroy(&res)
	sync.mutex_lock(&bridge_ext_mutex)
	found := false
	for &s in bridge_ext_states {
		if s.agent_instance_id != id do continue
		s.token_usage.dirty = true // a change since the last push, inside the interval
		found = true
	}
	sync.mutex_unlock(&bridge_ext_mutex)
	testing.expect(t, found, "the ingest created a token snapshot")
	sync.mutex_lock(&bridge_runtime_mutex)
	for i := len(bridge_runtime_status_outgoing) - 1; i >= 0; i -= 1 {
		if bridge_runtime_status_outgoing[i] != id do continue
		delete(bridge_runtime_status_outgoing[i], runtime.default_allocator())
		ordered_remove(&bridge_runtime_status_outgoing, i)
	}
	sync.mutex_unlock(&bridge_runtime_mutex)
}

@(private = "file")
flush_dirty :: proc(id: string) -> bool {
	sync.mutex_lock(&bridge_ext_mutex)
	defer sync.mutex_unlock(&bridge_ext_mutex)
	for s in bridge_ext_states do if s.agent_instance_id == id do return s.token_usage.dirty
	return false
}

@(private = "file")
flush_counts :: proc(id: string) -> (sent, acked: u64) {
	sync.mutex_lock(&bridge_ext_mutex)
	defer sync.mutex_unlock(&bridge_ext_mutex)
	for s in bridge_ext_states do if s.agent_instance_id == id do return s.status_frames_sent, s.status_frames_acked
	return
}

@(private = "file")
flush_run :: proc(id, method, params: string, ack: bool) -> (log: []string, response: string, elapsed_ms: i64) {
	hub := new(Flush_Fake_Hub)
	hub.instance_id, hub.ack = id, ack
	hub.log = make([dynamic]string, 0, 8, runtime.heap_allocator())
	flush_hub = hub
	worker := thread.create_and_start_with_poly_data(hub, flush_hub_loop)
	start := bridge_runtime_now_ms()
	rec := Bridge_Local_Agent_Token_Record{agent_instance_id = id, instance_token = "synthetic"}
	response = bridge_local_handle_agent_method("rq_flush", method, params, rec, flush_verb_fetch)
	elapsed_ms = bridge_runtime_now_ms() - start
	sync.atomic_store(&hub.stop, true)
	thread.join(worker)
	thread.destroy(worker)
	flush_hub = nil
	out := make([]string, len(hub.log), context.temp_allocator)
	copy(out, hub.log[:])
	delete(hub.log)
	free(hub)
	return out, response, elapsed_ms
}

@(test)
test_token_flush_snapshot_precedes_claim_changing_verb :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	old := sync.atomic_load(&bridge_hub_runtime_up)
	sync.atomic_store(&bridge_hub_runtime_up, true)
	defer sync.atomic_store(&bridge_hub_runtime_up, old)

	id := "inst_test_token_flush_order"
	flush_seed(t, id)
	testing.expect(t, flush_dirty(id), "a held-back change is pending")
	log, response, _ := flush_run(id, "agent.review.post", `{"verdict":"approve"}`, ack = true)
	defer delete(response)
	testing.expect(t, strings.contains(response, `"ok":true`), response)
	testing.expectf(t, len(log) == 2 && log[0] == "snapshot" && log[1] == "verb", "the snapshot reaches the hub before the verb: %v", log)
	testing.expect(t, !flush_dirty(id), "the flushed change counts as pushed")

	// Nothing pending: no extra frame, the verb goes straight out.
	log2, response2, _ := flush_run(id, "agent.review.post", `{"verdict":"approve"}`, ack = true)
	defer delete(response2)
	testing.expectf(t, len(log2) == 1 && log2[0] == "verb", "a clean snapshot is not flushed again: %v", log2)
}

@(test)
test_token_flush_never_blocks_or_fails_the_verb_when_the_hub_does_not_ack :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	old := sync.atomic_load(&bridge_hub_runtime_up)
	sync.atomic_store(&bridge_hub_runtime_up, true)
	defer sync.atomic_store(&bridge_hub_runtime_up, old)
	old_wait := bridge_token_flush_wait_ms
	bridge_token_flush_wait_ms = 60
	defer bridge_token_flush_wait_ms = old_wait

	id := "inst_test_token_flush_no_ack"
	flush_seed(t, id)
	token := test_vault_seal("handoff summary", TEST_VAULT_KEY_HEX, allocator = context.temp_allocator)
	log, response, elapsed := flush_run(id, "agent.lease.handoff", fmt.tprintf(`{{"summary":"%s"}}`, token), ack = false)
	defer delete(response)
	testing.expect(t, strings.contains(response, `"ok":true`), response)
	testing.expectf(t, len(log) == 2 && log[0] == "snapshot" && log[1] == "verb", "the verb is still sent, once, after the snapshot: %v", log)
	testing.expectf(t, elapsed >= 60 && elapsed < 2_000, "the wait is bounded by bridge_token_flush_wait_ms: %d ms", elapsed)
	// The unacked frame is written off, so later flushes do not each wait the bound.
	sent, acked := flush_counts(id)
	testing.expectf(t, sent > 0 && acked == sent, "a timed-out flush resyncs the counters: sent=%d acked=%d", sent, acked)
}

@(test)
test_token_flush_skips_and_counts_acks :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	old := sync.atomic_load(&bridge_hub_runtime_up)
	defer sync.atomic_store(&bridge_hub_runtime_up, old)

	for m in ([]string{"agent.lease.next", "agent.lease.claim", "agent.lease.switch", "agent.lease.submit", "agent.lease.handoff", "agent.review.post"}) {
		testing.expectf(t, bridge_token_flush_method(m), "%s is a claim-changing verb", m)
	}
	for m in ([]string{"agent.lease.heartbeat", "agent.lease.block", "agent.lease.withdraw", "agent.chat.send", "agent.task.comment"}) {
		testing.expectf(t, !bridge_token_flush_method(m), "%s keeps the claim's task", m)
	}

	id := "inst_test_token_flush_skip"
	flush_seed(t, id)
	// No hub session: nothing is queued and nothing waits.
	sync.atomic_store(&bridge_hub_runtime_up, false)
	testing.expect_value(t, bridge_token_flush_before_verb(id), Bridge_Token_Flush_Outcome.Hub_Down)
	sync.mutex_lock(&bridge_runtime_mutex)
	queued := false
	for q in bridge_runtime_status_outgoing do if q == id do queued = true
	sync.mutex_unlock(&bridge_runtime_mutex)
	testing.expect(t, !queued, "no push is queued without a hub session")
	sync.atomic_store(&bridge_hub_runtime_up, true)
	testing.expect_value(t, bridge_token_flush_before_verb(""), Bridge_Token_Flush_Outcome.Skipped)
	testing.expect_value(t, bridge_token_flush_before_verb("inst_test_token_flush_unknown"), Bridge_Token_Flush_Outcome.Skipped)

	// Acks never run ahead of the frames sent; a reconnect syncs them.
	sent, acked := flush_counts(id)
	bridge_token_flush_note_ack(id)
	_, after := flush_counts(id)
	testing.expect_value(t, after, min(acked + 1, sent))
	for _ in 0 ..< 3 do bridge_token_flush_note_ack(id)
	_, after = flush_counts(id)
	testing.expect_value(t, after, sent)
	b := strings.builder_make(context.temp_allocator)
	bridge_ext_token_usage_field(&b, id, 1, bridge_runtime_now_ms())
	bridge_ext_token_usage_field(&b, id, 1) // not being sent: not counted
	sent2, acked2 := flush_counts(id)
	testing.expect_value(t, sent2, sent + 1)
	testing.expect_value(t, acked2, sent)
	bridge_token_flush_sync_counters()
	_, acked2 = flush_counts(id)
	testing.expect_value(t, acked2, sent2)

	// The ack handler runs on the hub reader loop, whose temp arena is never
	// reset: it must not allocate there.
	b2 := strings.builder_make(context.temp_allocator)
	bridge_ext_token_usage_field(&b2, id, 1, bridge_runtime_now_ms())
	ack := fmt.tprintf(`{{"type":"agent_instance_status_ack","protocol_version":1,"payload":{{"agent_instance_id":"%s","applied":true}}}}`, id)
	{
		context.temp_allocator = runtime.panic_allocator()
		bridge_hub_cmd_agent_instance_status_ack(nil, ack)
	}
	sent3, acked3 := flush_counts(id)
	testing.expect_value(t, acked3, sent3)
}
