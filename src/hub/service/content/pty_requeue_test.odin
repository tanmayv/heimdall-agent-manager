package content

import "core:mem/virtual"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"

// A PTY restart now gets a fresh launch epoch, so inputs bound to the previous
// run are reconciled: never-dispatched rows reopen, ambiguous ones are
// discarded, and a run that already moved on changes nothing.
@(test)
test_pty_restart_requeues_undispatched_inputs_of_the_old_run :: proc(t: ^testing.T) {
	arena := reply_test_arena(); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena); context.temp_allocator = context.allocator
	db, ok := reply_test_open(t); if !ok do return
	defer sqlite.close(&db)
	f: Reply_Origin_Test; reply_test_wire(&f, &db)
	reply_test_seed_conversation(t, &f)
	save_run :: proc(t: ^testing.T, f: ^Reply_Origin_Test, epoch: string, run: int) -> domain.Agent_Instance {
		inst, saved, _ := iface.agent_save_instance(&f.repos.agents, domain.Agent_Instance{agent_instance_id = REPLY_TEST_INSTANCE, owner_user_id = REPLY_TEST_OWNER, agent_id = "agt_reply", bridge_id = "brg_pty", runtime_transport = "pty", runtime_status = "running", startup_status = "ready", run_count = run, launch_epoch = epoch, conversation_id = REPLY_TEST_CONVERSATION})
		testing.expect(t, saved)
		return inst
	}
	row :: proc(f: ^Reply_Origin_Test, id: string) -> domain.ACP_Input_Delivery {
		got, _, _ := iface.content_get_input_delivery(&f.repos.content, id)
		return got
	}
	old := save_run(t, &f, "epoch_old", 1)
	now := platform.clock_now(&f.clock)
	Seed :: struct { id, epoch, state: string }
	for s in ([]Seed{{"msg_queued", "epoch_old", "queued"}, {"msg_dispatching", "epoch_old", "dispatching"}, {"msg_unbound", "", "sent"}, {"msg_current", "epoch_new", "queued"}, {"msg_delivered", "epoch_old", "delivered"}}) {
		reply_test_user_message(t, &f, s.id)
		err := iface.content_save_input_delivery(&f.repos.content, {message_id = s.id, owner_user_id = REPLY_TEST_OWNER, conversation_id = REPLY_TEST_CONVERSATION, agent_instance_id = REPLY_TEST_INSTANCE, launch_epoch = s.epoch, state = s.state, created_at = now, updated_at = now})
		testing.expect_value(t, err.code, domain.Error_Code.None)
	}
	current := save_run(t, &f, "epoch_new", 2)

	// A snapshot of the replaced run is fenced and changes nothing.
	testing.expect_value(t, reconcile_unread_for_pty(&f.svc, old).code, domain.Error_Code.Conflict)
	testing.expect_value(t, row(&f, "msg_queued").state, "queued")

	// The same pass twice: the second must not move anything again.
	for _ in 0 ..< 2 {
		testing.expect_value(t, reconcile_unread_for_pty(&f.svc, current).code, domain.Error_Code.None)
		queued := row(&f, "msg_queued")
		testing.expect(t, queued.state == "sent" && queued.launch_epoch == "")
		ambiguous := row(&f, "msg_dispatching")
		testing.expect(t, ambiguous.state == "discarded" && ambiguous.error == "agent_restarted")
		testing.expect_value(t, row(&f, "msg_unbound").state, "sent")
		kept := row(&f, "msg_current")
		testing.expect(t, kept.state == "queued" && kept.launch_epoch == "epoch_new")
		testing.expect_value(t, row(&f, "msg_delivered").state, "delivered")
	}
}

// Legacy run_count-only PTY runs carry no epoch and keep their ledger untouched.
@(test)
test_pty_without_epoch_leaves_the_input_ledger_alone :: proc(t: ^testing.T) {
	arena := reply_test_arena(); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena); context.temp_allocator = context.allocator
	db, ok := reply_test_open(t); if !ok do return
	defer sqlite.close(&db)
	f: Reply_Origin_Test; reply_test_wire(&f, &db)
	reply_test_seed_conversation(t, &f)
	inst, saved, _ := iface.agent_save_instance(&f.repos.agents, domain.Agent_Instance{agent_instance_id = REPLY_TEST_INSTANCE, owner_user_id = REPLY_TEST_OWNER, agent_id = "agt_reply", bridge_id = "brg_pty", runtime_transport = "pty", runtime_status = "running", startup_status = "ready", run_count = 2, conversation_id = REPLY_TEST_CONVERSATION})
	testing.expect(t, saved)
	reply_test_user_message(t, &f, "msg_queued")
	now := platform.clock_now(&f.clock)
	err := iface.content_save_input_delivery(&f.repos.content, {message_id = "msg_queued", owner_user_id = REPLY_TEST_OWNER, conversation_id = REPLY_TEST_CONVERSATION, agent_instance_id = REPLY_TEST_INSTANCE, launch_epoch = "epoch_old", state = "queued", created_at = now, updated_at = now})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, reconcile_unread_for_pty(&f.svc, inst).code, domain.Error_Code.None)
	got, _, _ := iface.content_get_input_delivery(&f.repos.content, "msg_queued")
	testing.expect(t, got.state == "queued" && got.launch_epoch == "epoch_old")
}
