package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Make-before-break drain (run_drain.odin) against fake daemon/filesystem
// effects. They share the token store and the effects globals, so they hold
// bridge_test_config_mutex like the token-store tests.

@(private = "file")
Drain_Test_Log :: struct {
	drains, closes, renames, delivered, persisted, notes: [dynamic]string,
	drain_result: Pty_Host_Deadline_Result,
	rename_ok:    bool,
	alive:        bool,
}

@(private = "file")
drain_log: Drain_Test_Log

@(private = "file")
drain_test_begin :: proc(t: ^testing.T) -> (data_dir: string) {
	sync.mutex_lock(&bridge_test_config_mutex)
	data_dir = fmt.aprintf("/tmp/ham-drain-test-%d", os.get_pid())
	bridge_config.data_dir = data_dir
	bridge_config.local_endpoint_run_dir = "/tmp/bridgeDrainTest"
	bridge_agent_token_store_init()
	drain_log = {drain_result = .Set, rename_ok = true, alive = true}
	bridge_run_drain_sync_effects = true
	bridge_run_drain_effects = {
		drain = proc(socket, instance: string, pid: i32, alias: string, seconds: u64) -> (u64, Pty_Host_Deadline_Result) {
			append(&drain_log.drains, fmt.aprintf("%s %d %s %d", instance, pid, alias, seconds))
			if drain_log.drain_result != .Set do return 0, drain_log.drain_result
			return u64(bridge_local_now_unix_ms() + i64(seconds) * 1000), .Set
		},
		close = proc(socket, id: string) -> bool { append(&drain_log.closes, strings.clone(id)); return true },
		rename_dir = proc(from, to: string) -> bool {
			append(&drain_log.renames, strings.concatenate({from, " -> ", to}))
			return drain_log.rename_ok
		},
		remove_dir = proc(path: string) {},
		deliver_line = proc(socket, alias, text: string) -> bool {
			append(&drain_log.delivered, strings.concatenate({alias, " | ", text}))
			return true
		},
		alive = proc(socket, alias: string) -> (bool, bool) { return drain_log.alive, true },
		persist = proc(rec: Bridge_Local_Agent_Token_Record, request_id, body, metadata: string) -> Bridge_Local_Relay_Result {
			append(&drain_log.persisted, fmt.aprintf("%s %s %s %d %s", request_id, rec.instance_token, body, rec.run_count, metadata))
			return {ok = true, status = 200, body = strings.clone(`{"accepted":true,"message_id":"msg_pctx_drain"}`)}
		},
		deliver_note = proc(instance_id, message_id: string) -> bool {
			append(&drain_log.notes, strings.concatenate({instance_id, " ", message_id}))
			return true
		},
	}
	return
}

@(private = "file")
drain_test_end :: proc(data_dir, instance_id: string) {
	bridge_run_drain_effects = {}
	bridge_run_drain_reset()
	bridge_launch_resume_note(instance_id, "{}")
	caller_registry_drop(instance_id)
	caller_registry_drop_draining(instance_id)
	lists := [?]^[dynamic]string{&drain_log.drains, &drain_log.closes, &drain_log.renames, &drain_log.delivered, &drain_log.persisted, &drain_log.notes}
	for l in lists {
		for s in l^ do delete(s)
		delete(l^)
	}
	drain_log = {}
	os.remove_all(data_dir)
	delete(data_dir)
	sync.mutex_unlock(&bridge_test_config_mutex)
}

// The launch_agent command of a continuing run (built without fmt: '{' is a
// format escape there).
@(private = "file")
drain_test_resume :: proc(id: string) -> string {
	return strings.concatenate({`{"type":"launch_agent","payload":{"agent_instance_id":"`, id, `","run_count":4,"resume":{"reason":"reconfiguration","previous_run_count":3,"previous_provider":"codex","previous_model":"gpt-6.1-sol"}}}`}, context.temp_allocator)
}

@(test)
bridge_run_drain_moves_old_run_aside_and_hands_off :: proc(t: ^testing.T) {
	id := "inst_drain_a"
	data_dir := drain_test_begin(t)
	defer drain_test_end(data_dir, id)
	agent := bridge_agent_token_issue(id, "hit_inst_drain_a~e3", .Agent, 3)
	wrapper := bridge_agent_token_issue(id, "hit_inst_drain_a~e3", .Wrapper, 3)
	bridge_launch_resume_note(id, drain_test_resume(id))

	testing.expect(t, bridge_run_retire_old("sock", id, 4242), "the name is free")
	testing.expect_value(t, len(drain_log.drains), 1)
	if len(drain_log.drains) == 1 do testing.expect_value(t, drain_log.drains[0], "inst_drain_a 4242 inst_drain_a.draining.3 120")
	testing.expect_value(t, len(drain_log.closes), 0)
	testing.expect_value(t, len(drain_log.renames), 1)
	if len(drain_log.renames) == 1 do testing.expect_value(t, drain_log.renames[0], "/tmp/bridgeDrainTest/instances/inst_drain_a -> /tmp/bridgeDrainTest/instances/inst_drain_a.draining.3")
	testing.expect_value(t, len(drain_log.delivered), 1)
	if len(drain_log.delivered) == 1 {
		testing.expect(t, strings.has_prefix(drain_log.delivered[0], "inst_drain_a.draining.3 | Handoff:"), "request typed into the old run")
		testing.expect(t, strings.contains(drain_log.delivered[0], "chat send --to inst_drain_a "), "it sends the note to itself")
	}
	testing.expect_value(t, bridge_run_drain_count(), 1)

	// Credentials: only the old run's agent record survives, for the drain only.
	_, current := bridge_agent_token_verify(agent.plaintext_token)
	testing.expect(t, !current, "the old token is no longer a current token")
	_, wrapper_ok := bridge_agent_token_verify_or_draining(wrapper.plaintext_token)
	testing.expect(t, !wrapper_ok, "the old wrapper token is retired")
	rec, draining := bridge_agent_token_verify_or_draining(agent.plaintext_token)
	testing.expect(t, draining, "the old run can still authenticate while draining")
	testing.expect(t, rec.draining_until_unix_ms > bridge_local_now_unix_ms(), "until its deadline")
	testing.expect_value(t, rec.run_count, 3)
	_, reissued := bridge_agent_token_rotate(agent.plaintext_token)
	testing.expect(t, !reissued, "a draining token is never rotated into a current one")

	// Only the handoff: anything else belongs to the new run.
	resp, handled := bridge_run_drain_handle("r1", "agent.lease.next", "{}", rec)
	testing.expect(t, handled && strings.contains(resp, "run_replaced"), "other calls are refused")
	delete(resp)
	resp, handled = bridge_run_drain_handle("r2", "agent.chat.read", "{}", rec)
	testing.expect(t, handled && strings.contains(resp, "run_replaced"), "chat reads belong to the new run too")
	delete(resp)
	resp, handled = bridge_run_drain_handle("r3", "agent.chat.send", `{"to":"inst_other","body":"hi"}`, rec)
	testing.expect(t, handled && strings.contains(resp, "run_replaced"), "sends to others are refused")
	delete(resp)
	testing.expect_value(t, len(drain_log.persisted), 0)

	resp, handled = bridge_run_drain_handle("r4", "agent.chat.send", `{"to":"inst_drain_a","body":"goal and next steps"}`, rec)
	testing.expect(t, handled && strings.contains(resp, "msg_pctx_drain"), "the self-send is saved as the note")
	delete(resp)
	testing.expect_value(t, len(drain_log.persisted), 1)
	if len(drain_log.persisted) == 1 do testing.expect_value(t, drain_log.persisted[0], `handoff_3_inst_drain_a hit_inst_drain_a~e3 goal and next steps 3 {"kind":"handoff","run_count":3}`)
	testing.expect_value(t, len(drain_log.notes), 1)
	if len(drain_log.notes) == 1 do testing.expect_value(t, drain_log.notes[0], "inst_drain_a msg_pctx_drain")
	// A resend saves again (idempotent at the Hub) but is announced once.
	resp, _ = bridge_run_drain_handle("r5", "agent.chat.send", `{"to":"inst_drain_a","body":"goal and next steps"}`, rec)
	delete(resp)
	testing.expect_value(t, len(drain_log.notes), 1)

	// The old run is closed shortly after its note, not at the deadline.
	now := bridge_local_now_unix_ms()
	bridge_run_drain_sweep("sock", now)
	testing.expect_value(t, len(drain_log.closes), 0)
	bridge_run_drain_sweep("sock", now + BRIDGE_DRAIN_AFTER_NOTE_MS + 1_000)
	testing.expect_value(t, len(drain_log.closes), 1)
	if len(drain_log.closes) == 1 do testing.expect_value(t, drain_log.closes[0], "inst_drain_a.draining.3")
	testing.expect_value(t, bridge_run_drain_count(), 0)
}

@(test)
bridge_run_drain_falls_back_to_close :: proc(t: ^testing.T) {
	id := "inst_drain_b"
	data_dir := drain_test_begin(t)
	defer drain_test_end(data_dir, id)
	agent := bridge_agent_token_issue(id, "hit_inst_drain_b~e3", .Agent, 3)

	// A fresh launch (no resume block) closes the old child as before.
	testing.expect(t, bridge_run_retire_old("sock", id, 4242))
	testing.expect_value(t, len(drain_log.drains), 0)
	testing.expect_value(t, len(drain_log.closes), 1)

	// The Hub already fenced the source: close it.
	bridge_launch_resume_note(id, `{"payload":{"resume":{"reason":"reconfiguration","previous_run_count":3,"source_fenced":true}}}`)
	testing.expect(t, bridge_run_retire_old("sock", id, 4242))
	testing.expect_value(t, len(drain_log.drains), 0)
	testing.expect_value(t, len(drain_log.closes), 2)

	// No live child, or an older daemon: close it.
	bridge_launch_resume_note(id, drain_test_resume(id))
	testing.expect(t, bridge_run_retire_old("sock", id, 0))
	testing.expect_value(t, len(drain_log.drains), 0)
	drain_log.drain_result = .Unsupported
	testing.expect(t, bridge_run_retire_old("sock", id, 4242))
	testing.expect_value(t, len(drain_log.drains), 1)
	testing.expect_value(t, len(drain_log.closes), 4)
	if len(drain_log.closes) == 4 do testing.expect_value(t, drain_log.closes[3], id)

	// Moved, but the run dir could not follow: the moved child is closed.
	drain_log.drain_result = .Set
	drain_log.rename_ok = false
	testing.expect_value(t, bridge_run_drain_aside("sock", id, 4242, 3, "reconfiguration"), Bridge_Drain_Outcome.Closed)
	testing.expect_value(t, drain_log.closes[len(drain_log.closes)-1], "inst_drain_b.draining.3")
	testing.expect_value(t, bridge_run_drain_count(), 0)
	_, still := bridge_agent_token_verify(agent.plaintext_token)
	testing.expect(t, still, "credentials are left to the relaunch's own invalidation")
	testing.expect_value(t, len(drain_log.delivered), 0)
}

@(test)
bridge_run_drain_sweep_is_the_backstop :: proc(t: ^testing.T) {
	id := "inst_drain_c"
	data_dir := drain_test_begin(t)
	defer drain_test_end(data_dir, id)
	_ = bridge_agent_token_issue(id, "hit_inst_drain_c~e5", .Agent, 5)
	testing.expect_value(t, bridge_run_drain_aside("sock", id, 77, 5, "user_restart"), Bridge_Drain_Outcome.Drained)
	now := bridge_local_now_unix_ms()
	// Alive without a note: kept until its deadline plus the grace.
	bridge_run_drain_sweep("sock", now + BRIDGE_DRAIN_SECONDS * 1000)
	testing.expect_value(t, len(drain_log.closes), 0)
	bridge_run_drain_sweep("sock", now + BRIDGE_DRAIN_SECONDS * 1000 + BRIDGE_DRAIN_BACKSTOP_GRACE_MS + 1_000)
	testing.expect_value(t, len(drain_log.closes), 1)
	testing.expect_value(t, bridge_run_drain_count(), 0)

	// A drained child that already exited is retired at the next sweep.
	_ = bridge_agent_token_issue(id, "hit_inst_drain_c~e6", .Agent, 6)
	testing.expect_value(t, bridge_run_drain_aside("sock", id, 78, 6, "context_rollover"), Bridge_Drain_Outcome.Drained)
	drain_log.alive = false
	bridge_run_drain_sweep("sock", bridge_local_now_unix_ms())
	testing.expect_value(t, len(drain_log.closes), 2)
	if len(drain_log.closes) == 2 do testing.expect_value(t, drain_log.closes[1], "inst_drain_c.draining.6")
}

@(test)
bridge_run_drain_request_text_names_the_reason :: proc(t: ^testing.T) {
	text := bridge_run_drain_request_text("inst_x", "context_rollover")
	defer delete(text)
	testing.expect(t, strings.contains(text, "for a context rollover"))
	testing.expect(t, strings.contains(text, "--to inst_x "))
	testing.expect(t, !strings.contains(text, "\n"), "one line")
	alias := bridge_run_drain_alias("inst_x", 12)
	defer delete(alias)
	testing.expect_value(t, alias, "inst_x.draining.12")
	testing.expect(t, bridge_run_drain_is_alias(alias))
	testing.expect(t, !bridge_run_drain_is_alias("inst_x"))
}
