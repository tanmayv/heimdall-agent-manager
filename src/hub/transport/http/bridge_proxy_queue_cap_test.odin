package http

// REQ-MEM-HUB-3: the bridge proxy tunnel registered its stream with max_queued = 0 (no
// limit), so bytes the target sent faster than the relay drained them queued without
// bound on the hub heap. These tests drive the registration and the relay worker the
// proxy path uses against a capturing command sink.

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import domain "odin_test:hub/domain"
import project_service "odin_test:hub/service/project"
import shell_session_svc "odin_test:hub/service/shell_session"

@(private = "file")
Queue_Capture :: struct {
	mu:     sync.Mutex,
	bodies: [dynamic]string,
}

@(private = "file")
queue_capture_send :: proc(ctx: rawptr, command: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	c := (^Queue_Capture)(ctx)
	sync.mutex_lock(&c.mu)
	append(&c.bodies, strings.clone(command.body_json, runtime.heap_allocator()))
	sync.mutex_unlock(&c.mu)
	return true, {}
}

@(private = "file")
queue_capture_destroy :: proc(c: ^Queue_Capture) {
	for b in c.bodies do delete(b, runtime.heap_allocator())
	delete(c.bodies)
}

@(private = "file")
queue_relay_data :: proc(h: ^Bridge_Handlers, stream: ^shell_session_svc.Preview_Tunnel_Stream, stream_id, proxy_id: string) -> ^Hub_Proxy_Relay_Data {
	heap := runtime.heap_allocator()
	d := new(Hub_Proxy_Relay_Data, heap)
	d^ = Hub_Proxy_Relay_Data{
		h = h, stream = stream,
		stream_id = strings.clone(stream_id, heap), proxy_id = strings.clone(proxy_id, heap),
		key = strings.clone(proxy_id, heap),
		origin_bridge_id = strings.clone("brg_qcap_origin", heap), target_bridge_id = strings.clone("brg_qcap_target", heap),
	}
	return d
}

@(test)
bridge_proxy_tunnel_queue_is_capped_and_ends_stalled :: proc(t: ^testing.T) {
	capture: Queue_Capture
	defer queue_capture_destroy(&capture)
	svc := shell_session_svc.Shell_Session_Service{}
	svc.bridge_command_sink = project_service.Bridge_Command_Sink{ctx = &capture, send_runtime_command = queue_capture_send}
	h := Bridge_Handlers{shell_sessions = &svc}
	defer delete(svc.tunnel_streams)
	hub_proxy_ensure_init()

	STREAM :: "pxqcap_stalled"
	stream := bridge_proxy_tunnel_register(&h, STREAM)
	testing.expect_value(t, stream.max_queued, HUB_PROXY_STREAM_QUEUE_MAX)
	testing.expect(t, HUB_PROXY_STREAM_QUEUE_MAX > 0, "the proxy queue has a byte cap")

	// The target keeps sending and nobody drains: the queue never exceeds the cap, and
	// past it the stream is closed with nothing kept.
	chunk := make([]byte, 1024 * 1024)
	defer delete(chunk)
	for _ in 0 ..< HUB_PROXY_STREAM_QUEUE_MAX / len(chunk) + 4 {
		shell_session_svc.shell_session_tunnel_deliver(&svc, STREAM, chunk)
		testing.expect(t, sync.atomic_load(&stream.queued) <= HUB_PROXY_STREAM_QUEUE_MAX, "queued stays within the cap")
	}
	testing.expect(t, stream.closed && sync.atomic_load(&stream.overflow), "past the cap the stream is closed as overflowed")
	testing.expect_value(t, len(stream.chunks), 0)

	bridge_proxy_relay_worker(queue_relay_data(&h, stream, STREAM, "px_qcap_stalled"))
	stalled := false
	for b in capture.bodies do if strings.contains(b, "\"proxy_close\"") && strings.contains(b, "client_stalled") do stalled = true
	testing.expect(t, stalled, "the origin leg is told the stream ended client_stalled")
}

@(test)
bridge_proxy_relay_worker_releases_queued_bytes :: proc(t: ^testing.T) {
	capture: Queue_Capture
	defer queue_capture_destroy(&capture)
	svc := shell_session_svc.Shell_Session_Service{}
	svc.bridge_command_sink = project_service.Bridge_Command_Sink{ctx = &capture, send_runtime_command = queue_capture_send}
	h := Bridge_Handlers{shell_sessions = &svc}
	defer delete(svc.tunnel_streams)
	hub_proxy_ensure_init()

	// A healthy stream that relays more than the cap in total must not trip it: what
	// the worker relays is taken off the queue count.
	STREAM :: "pxqcap_healthy"
	stream := bridge_proxy_tunnel_register(&h, STREAM)
	worker := thread.create_and_start_with_data(rawptr(queue_relay_data(&h, stream, STREAM, "px_qcap_healthy")), bridge_proxy_relay_worker)
	chunk := make([]byte, 1024 * 1024)
	defer delete(chunk)
	sent := 0
	for sent <= HUB_PROXY_STREAM_QUEUE_MAX + 4 * len(chunk) {
		shell_session_svc.shell_session_tunnel_deliver(&svc, STREAM, chunk)
		sent += len(chunk)
		deadline := time.tick_now()
		for sync.atomic_load(&stream.queued) != 0 && time.tick_since(deadline) < 2 * time.Second do time.sleep(time.Millisecond)
		if sync.atomic_load(&stream.overflow) do break
	}
	testing.expect(t, !sync.atomic_load(&stream.overflow), "a drained stream never reaches the cap")
	shell_session_svc.shell_session_tunnel_close_stream(&svc, STREAM)
	thread.join(worker)
	thread.destroy(worker)
	done, stalled := false, false
	for b in capture.bodies {
		if !strings.contains(b, "\"proxy_close\"") do continue
		if strings.contains(b, "client_stalled") do stalled = true
		if strings.contains(b, "\"done\"") do done = true
	}
	testing.expect(t, done && !stalled, "a drained stream ends done, not client_stalled")
}
