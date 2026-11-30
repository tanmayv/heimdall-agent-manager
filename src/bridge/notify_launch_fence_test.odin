package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

notify_fence_frame :: proc(instance, message, epoch: string) -> string {
	return fmt.tprintf(`{{"type":"notify_agent_message","agent_instance_id":"%s","message_id":"%s","sender":"user","sender_display_name":"User","expected_launch_epoch":"%s"}}`, instance, message, epoch)
}

// Adds the instance's launch credentials and returns the records to restore.
notify_fence_credentials :: proc(id, epoch: string, invalidated: i64 = 0) -> [dynamic]Bridge_Local_Agent_Token_Record {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&bridge_local_token_mutex); defer sync.mutex_unlock(&bridge_local_token_mutex)
	saved := bridge_local_token_records
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, heap)
	for rec in saved do append(&bridge_local_token_records, rec)
	append(&bridge_local_token_records, Bridge_Local_Agent_Token_Record{agent_instance_id = id, token_hash = "notify-fence", instance_token = fmt.aprintf("hit_%s~%s", id, epoch, allocator = heap), role = .Agent, run_count = 11, invalidated_at_unix_ms = invalidated})
	return saved
}

notify_fence_restore :: proc(saved: [dynamic]Bridge_Local_Agent_Token_Record) {
	sync.mutex_lock(&bridge_local_token_mutex); defer sync.mutex_unlock(&bridge_local_token_mutex)
	delete(bridge_local_token_records[len(bridge_local_token_records)-1].instance_token, runtime.heap_allocator())
	delete(bridge_local_token_records)
	bridge_local_token_records = saved
}

// Mundus Ninjy 2026-11-30: a PTY launch records no epoch in the launch
// registry, so every notice fenced on the PTY instance's epoch was refused.
@(test)
notify_epoch_fence_admits_the_current_pty_launch :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	env := pty_test_begin("notify-fence-pty"); defer pty_test_end(&env)
	id := "inst_pty_notify_fence"
	saved := notify_fence_credentials(id, "launch_now"); defer notify_fence_restore(saved)
	pty_test_activity(id, "active", "claude_extension")
	defer bridge_runtime_set_status(id, "stopped", "idle")
	heap := runtime.heap_allocator()
	bridge_runtime_record_launch({agent_instance_id = strings.clone(id, heap), pane_id = strings.clone("pty-host:1", heap)})
	defer bridge_runtime_remove_launch(id)

	bridge_hub_cmd_notify_agent_message(nil, notify_fence_frame(id, "msg_old", "launch_before"))
	testing.expect_value(t, len(pty_test_queued(id)), 0)
	bridge_hub_cmd_notify_agent_message(nil, notify_fence_frame(id, "msg_now", "launch_now"))
	queued := pty_test_queued(id)
	testing.expect(t, len(queued) == 1 && queued[0] == "msg_now", fmt.tprint(queued))

	// A bridge restart empties the launch registry; the adopted child keeps
	// its credentials and stays reachable.
	bridge_runtime_remove_launch(id)
	bridge_hub_cmd_notify_agent_message(nil, notify_fence_frame(id, "msg_after_restart", "launch_now"))
	queued = pty_test_queued(id)
	testing.expect(t, len(queued) == 1 && queued[0] == "msg_after_restart", fmt.tprint(queued))
	bridge_hub_cmd_notify_agent_message(nil, notify_fence_frame(id, "msg_old_again", "launch_before"))
	queued = pty_test_queued(id)
	testing.expect(t, len(queued) == 1 && queued[0] == "msg_after_restart", fmt.tprint(queued))
}

// Revoked credentials (a stopped run) and instances this bridge does not run
// are never the current launch.
@(test)
notify_epoch_fence_refuses_stopped_and_unknown_instances :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	env := pty_test_begin("notify-fence-stopped"); defer pty_test_end(&env)
	id := "inst_pty_notify_stopped"
	saved := notify_fence_credentials(id, "launch_now", invalidated = 1); defer notify_fence_restore(saved)
	pty_test_activity(id, "idle", "claude_extension")
	defer bridge_runtime_set_status(id, "stopped", "idle")
	bridge_hub_cmd_notify_agent_message(nil, notify_fence_frame(id, "msg_revoked", "launch_now"))
	testing.expect_value(t, len(pty_test_queued(id)), 0)
	testing.expect(t, !bridge_notice_for_current_launch("inst_pty_notify_unknown", "launch_now"))
}

// ACP launches record their epoch; the fence answers the same for them.
@(test)
notify_epoch_fence_is_the_same_for_acp :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	id := "inst_acp_notify_fence"
	saved := notify_fence_credentials(id, "launch_acp"); defer notify_fence_restore(saved)
	bridge_runtime_set_status(id, "running", "idle")
	defer bridge_runtime_set_status(id, "stopped", "idle")
	heap := runtime.heap_allocator()
	bridge_runtime_record_launch({agent_instance_id = strings.clone(id, heap), effective_transport = "acp", launch_epoch = strings.clone("launch_acp", heap)})
	defer bridge_runtime_remove_launch(id)
	testing.expect(t, bridge_notice_for_current_launch(id, "launch_acp"))
	testing.expect(t, !bridge_notice_for_current_launch(id, "launch_before"))
}
