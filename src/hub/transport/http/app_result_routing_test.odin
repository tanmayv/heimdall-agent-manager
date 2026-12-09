package http

import "base:runtime"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"
import bridge_runtime_service "odin_test:hub/service/bridge_runtime"
import project_service "odin_test:hub/service/project"
import shell_session_svc "odin_test:hub/service/shell_session"

// Every app_* result frame a bridge sends (src/bridge: app_reply). Each must reach the Hub caller
// waiting on its command_id; an unrouted one is refused as an unknown frame and its caller waits the
// full timeout (B5: app_registry_result made every registry push in reconcile wait 10 s).
@(private = "file")
APP_RESULT_FRAMES := [?]string{
	"app_grant_op_result",
	"app_release_result",
	"app_prepare_result",
	"app_prepare_status_result",
	"app_start_result",
	"app_status_result",
	"app_run_input_result",
	"app_volume_delete_result",
	"app_purge_log_result",
	"app_registry_result",
}

// The repo-task delivery replies (src/bridge/delivery_query.odin, merge):
// unrouted, every ham-ctl/UI delivery detail call timed out.
@(private = "file")
DELIVERY_RESULT_FRAMES := [?]string{
	"delivery_query_result",
	"delivery_probe_result",
	"taskv2_merge_worktree_result",
}

@(test)
test_app_result_frames_reach_waiting_command :: proc(t: ^testing.T) {
	result_frames_reach_waiting_command(t, APP_RESULT_FRAMES[:])
}

@(test)
test_delivery_result_frames_reach_waiting_command :: proc(t: ^testing.T) {
	result_frames_reach_waiting_command(t, DELIVERY_RESULT_FRAMES[:])
}

@(private = "file")
result_frames_reach_waiting_command :: proc(t: ^testing.T, frames: []string) {
	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if listen_err != nil { testing.fail(t); return }
	defer net.close(listener)
	bound, _ := net.bound_endpoint(listener)
	client, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = bound.port})
	if dial_err != nil { testing.fail(t); return }
	defer net.close(client)
	hub, _, accept_err := net.accept_tcp(listener)
	if accept_err != nil { testing.fail(t); return }
	defer net.close(hub)

	registry := project_service.Bridge_Runtime_Registry{}
	bridge_id := "brg_app_results"
	project_service.bridge_runtime_registry_mark_live(&registry, bridge_id, false, "")
	project_service.bridge_runtime_registry_set_command_socket(&registry, bridge_id, hub)
	defer project_service.bridge_runtime_registry_destroy(&registry)
	generation := project_service.bridge_runtime_registry_generation(&registry, bridge_id)
	bh := Bridge_Handlers{bridge_runtime_registry = &registry}
	reassemblies := make([dynamic]Bridge_Chunk_Reassembly)
	defer bridge_chunk_reassemblies_free(&reassemblies)

	for frame_type in frames {
		command_id := strings.concatenate({"cmd_app_result_", frame_type}, context.temp_allocator)
		frame := strings.concatenate({`{"type":"`, frame_type, `","command_id":"`, command_id, `","ok":true}`})
		testing.expect(t, bridge_ws_process_frame(&bh, bridge_id, generation, hub, &reassemblies, frame), frame_type)

		// The same wait app_send uses, with the registry push's own timeout.
		started := time.now()
		reply, got := bridge_runtime_service.runtime_command_wait_terminal(&registry, bridge_id, generation, command_id, time.Duration(shell_session_svc.APP_REGISTRY_TIMEOUT_MS) * time.Millisecond)
		elapsed := time.since(started)
		testing.expectf(t, got, "%s: the waiting command got no reply", frame_type)
		testing.expectf(t, elapsed < time.Second, "%s: the reply took %v", frame_type, elapsed)
		if got {
			testing.expectf(t, strings.contains(reply, command_id), "%s: wrong reply %s", frame_type, reply)
			delete(reply, runtime.default_allocator()) // the registry hands out its own copy
		}
	}

	// No frame was refused: the Hub wrote nothing back to the bridge.
	_ = net.set_option(client, .Receive_Timeout, 200 * time.Millisecond)
	buf: [256]byte
	n, _ := net.recv_tcp(client, buf[:])
	testing.expectf(t, n <= 0, "the Hub refused a frame: %s", string(buf[:max(n, 0)]))
}
