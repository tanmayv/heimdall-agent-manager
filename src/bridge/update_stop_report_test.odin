package main

// F5 fix A: a bridge update reports each agent it stopped to the Hub.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
stop_report_test_dir :: proc(name: string) -> string {
	return fmt.aprintf("/tmp/ham-f5-update-stop-%s-%d", name, os.get_pid())
}

@(private = "file")
fake_host :: proc(socket: string) -> (Pty_Host_Reply, bool) {
	reply := Pty_Host_Reply{kind = .Agent_List}
	reply.agents = make([]Pty_Host_Agent_Info, 4)
	reply.agents[0] = {instance_id = strings.clone("inst_gone"), alive = true, pid = 4101}
	reply.agents[1] = {instance_id = strings.clone("inst_unknown"), alive = true, pid = 4102}
	reply.agents[2] = {instance_id = strings.clone("inst_exited_before"), alive = false, has_exit_code = true, pid = 4103}
	reply.agents[3] = {instance_id = strings.clone("sh_shell_session"), alive = true, pid = 4104}
	return reply, true
}

@(private = "file")
fake_run_count :: proc(id: string) -> int {
	switch id {
	case "inst_gone": return 3
	case "inst_unknown": return 7
	case "inst_exited_before": return 2
	}
	return 0 // a shell session has no agent generation
}

@(private = "file")
fake_epoch :: proc(id: string) -> string {
	return strings.clone(fmt.tprintf("epoch_%s", id))
}

@(private = "file")
fake_observe :: proc(id: string, run_count: int, reap: bool) -> (Bridge_Agent_Process_State, i32, bool) {
	if reap do return .Unknown, 0, false // the report must never reap
	if id == "inst_gone" && run_count == 3 do return .Gone, 9001, false
	if id == "inst_unknown" do return .Unknown, 0, false
	return .Alive, 9002, false
}

@(private = "file")
stop_ok :: proc(socket: string) -> (bool, string) { return true, "" }

@(private = "file")
stop_aborted :: proc(socket: string) -> (bool, string) { return false, "pid 1 serving x is not ham-pty-host; update aborted before restart" }

// Each test owns its capture list and passes it as the drain's user pointer,
// so tests running on parallel threads share nothing.
@(private = "file")
capture_send :: proc(frame: string, user: rawptr) -> bool {
	frames := (^[dynamic]string)(user)
	append(frames, strings.clone(frame))
	return true
}

@(private = "file")
refuse_send :: proc(frame: string, user: rawptr) -> bool { return false }

@(private = "file")
captured_frames_delete :: proc(frames: ^[dynamic]string) {
	for f in frames do delete(f)
	delete(frames^)
}

@(private = "file")
outbox_file_count :: proc(data_dir: string) -> int {
	dir := bridge_update_stop_outbox_dir(data_dir)
	defer delete(dir)
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil do return 0
	defer os.file_info_slice_delete(infos, context.allocator)
	n := 0
	for info in infos do if strings.has_suffix(info.name, ".json") do n += 1
	return n
}

@(test)
test_update_stop_candidates_are_live_agents_with_a_generation :: proc(t: ^testing.T) {
	got := bridge_update_stop_candidates("unused.sock", fake_host, fake_run_count, fake_epoch)
	defer bridge_update_stopped_agents_delete(got)
	testing.expect_value(t, len(got), 2)
	if len(got) != 2 do return
	testing.expect_value(t, got[0].agent_instance_id, "inst_gone")
	testing.expect_value(t, got[0].run_count, 3)
	testing.expect_value(t, got[0].launch_epoch, "epoch_inst_gone")
	testing.expect_value(t, got[1].agent_instance_id, "inst_unknown")
}

@(test)
test_update_stop_reports_only_verified_gone_agents_and_survives_restart :: proc(t: ^testing.T) {
	data_dir := stop_report_test_dir("ok")
	defer delete(data_dir)
	defer os.remove_all(data_dir)
	_ = os.remove_all(data_dir)

	ok, detail := bridge_update_stop_pty_host_reporting("unused.sock", Bridge_Update_Stop_Report_IO{
		list = fake_host, stop = stop_ok, observe = fake_observe,
		run_count_of = fake_run_count, launch_epoch_of = fake_epoch, data_dir = data_dir,
	})
	testing.expect(t, ok, detail)
	// Persisted before anything is sent: this is what a restarted bridge replays.
	testing.expect_value(t, outbox_file_count(data_dir), 1)

	// A restart keeps nothing in memory; draining reads the disk only.
	captured_frames: [dynamic]string
	defer captured_frames_delete(&captured_frames)
	sent, drained := bridge_update_stop_outbox_drain(data_dir, bridge_now_unix_ms(), capture_send, &captured_frames)
	testing.expect(t, drained)
	testing.expect_value(t, sent, 1)
	testing.expect_value(t, len(captured_frames), 1)
	if len(captured_frames) == 1 {
		f := captured_frames[0]
		context.allocator = context.temp_allocator
		testing.expect_value(t, extract_json_string(f, "type", ""), "agent_instance_update_stopped")
		testing.expect_value(t, extract_json_string(f, "agent_instance_id", ""), "inst_gone")
		testing.expect_value(t, extract_json_string(f, "launch_epoch", ""), "epoch_inst_gone")
		testing.expect_value(t, extract_json_string(f, "reason", ""), "bridge_update")
		testing.expect_value(t, extract_json_int(f, "run_count", 0), 3)
		// The OS-verified recorded process, not the PTY host's roster pid.
		testing.expect_value(t, extract_json_int(f, "pid", 0), 9001)
	}
	// Delivered reports are removed, so they are not resent.
	testing.expect_value(t, outbox_file_count(data_dir), 0)
}

@(test)
test_update_stop_aborted_update_reports_nothing :: proc(t: ^testing.T) {
	data_dir := stop_report_test_dir("aborted")
	defer delete(data_dir)
	defer os.remove_all(data_dir)
	_ = os.remove_all(data_dir)

	ok, detail := bridge_update_stop_pty_host_reporting("unused.sock", Bridge_Update_Stop_Report_IO{
		list = fake_host, stop = stop_aborted, observe = fake_observe,
		run_count_of = fake_run_count, launch_epoch_of = fake_epoch, data_dir = data_dir,
	})
	testing.expect(t, !ok)
	testing.expect(t, strings.contains(detail, "aborted"), detail)
	testing.expect_value(t, outbox_file_count(data_dir), 0)
}

@(test)
test_update_stop_failed_send_keeps_the_report_for_the_next_connection :: proc(t: ^testing.T) {
	data_dir := stop_report_test_dir("resend")
	defer delete(data_dir)
	defer os.remove_all(data_dir)
	_ = os.remove_all(data_dir)

	agents := make([dynamic]Bridge_Update_Stopped_Agent)
	append(&agents, Bridge_Update_Stopped_Agent{agent_instance_id = strings.clone("inst_a"), launch_epoch = strings.clone("e1"), run_count = 1, pid = 11})
	append(&agents, Bridge_Update_Stopped_Agent{agent_instance_id = strings.clone("../escape"), launch_epoch = strings.clone("e2"), run_count = 2, pid = 12})
	defer bridge_update_stopped_agents_delete(agents)
	testing.expect_value(t, bridge_update_stop_outbox_write(data_dir, agents[:], bridge_now_unix_ms()), 2)
	// A wire id cannot name a file outside the outbox.
	testing.expect_value(t, outbox_file_count(data_dir), 2)

	sent, drained := bridge_update_stop_outbox_drain(data_dir, bridge_now_unix_ms(), refuse_send, nil)
	testing.expect(t, !drained)
	testing.expect_value(t, sent, 0)
	testing.expect_value(t, outbox_file_count(data_dir), 2)

	// Past the retention bound an undeliverable report is dropped, not resent forever.
	far_future := bridge_now_unix_ms() + BRIDGE_UPDATE_STOP_OUTBOX_MAX_AGE_MS + 60_000
	captured_frames: [dynamic]string
	defer captured_frames_delete(&captured_frames)
	sent, drained = bridge_update_stop_outbox_drain(data_dir, far_future, capture_send, &captured_frames)
	testing.expect(t, drained)
	testing.expect_value(t, sent, 0)
	testing.expect_value(t, len(captured_frames), 0)
	testing.expect_value(t, outbox_file_count(data_dir), 0)
}
