package app

// REQ-NMU-3 (incident U1, RCA art_18f581a7596176a0 §4 fix 1): the hub keeps waiting
// for the bridge up to the job's own signed deadline when no browser of the owner can
// answer, so a bridge reply after 1.5 s completes the job; with a live browser
// registration the 1.5 s hand-over is kept. The real mcp_bridge_await loop runs
// against the real broker and runtime registry; the bridge is a thread that answers.

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import mcp "odin_test:hub/service/mcp"
import project "odin_test:hub/service/project"
import vault "odin_test:lib/vault"

@(private = "file")
LATE_OWNER :: "usr_late"
@(private = "file")
LATE_BRIDGE :: "brg_late"
@(private = "file")
LATE_DEVICE :: "dev_late_bridge"

// The graph's broker is shared by the test and the answering thread only.
@(private = "file")
late_test_mu: sync.Mutex

@(private = "file")
Late_Bridge :: struct {
	g:          ^App_Graph,
	job:        vault.Control_Job,
	after:      time.Duration,
	generation: int,
	completed:  bool,
}

@(private = "file")
late_bridge_answer :: proc(l: ^Late_Bridge) {
	time.sleep(l.after)
	reply := vault.Control_Reply{request_id = l.job.request_id, generation = l.job.generation, device_id = LATE_DEVICE, deadline_ms = l.job.deadline_ms, result = "sealed-result"}
	l.completed = mcp.worker_complete(&l.g.mcp_control_handlers.workers, LATE_OWNER, LATE_DEVICE, reply, mcp_bridge_now_ms(), connection_generation = l.generation)
}

@(private = "file")
late_env :: proc(t: ^testing.T, request_id: string) -> (g: ^App_Graph, job: vault.Control_Job, generation: int) {
	g = new(App_Graph)
	_, generation, _ = project.bridge_runtime_registry_accept_live(&g.bridge_runtime_registry, LATE_BRIDGE, false, "", LATE_OWNER)
	testing.expect(t, generation != 0)
	job = vault.Control_Job{owner = LATE_OWNER, request_id = request_id, generation = "g1", operation = "read", payload = "{}", deadline_ms = mcp_bridge_now_ms() + 4000}
	testing.expect(t, mcp.worker_begin(&g.mcp_control_handlers.workers, job))
	testing.expect(t, mcp.worker_assign(&g.mcp_control_handlers.workers, job.request_id, job.generation, LATE_DEVICE, generation))
	return
}

@(private = "file")
late_env_destroy :: proc(g: ^App_Graph, job: vault.Control_Job) {
	mcp.worker_end(&g.mcp_control_handlers.workers, job.request_id, job.generation)
	mcp.worker_registrations_free(&g.mcp_control_handlers.registrations)
	project.bridge_runtime_registry_destroy(&g.bridge_runtime_registry)
	free(g)
}

@(test)
test_nmu3_bridge_reply_after_1_5_s_with_no_browser_completes_the_job :: proc(t: ^testing.T) {
	sync.mutex_lock(&late_test_mu); defer sync.mutex_unlock(&late_test_mu)
	context.allocator = runtime.heap_allocator() // the answering thread is created from here
	g, job, generation := late_env(t, "req_late_no_browser")
	defer late_env_destroy(g, job)
	l := Late_Bridge{g = g, job = job, after = 2200 * time.Millisecond, generation = generation}
	started := time.tick_now()
	th := thread.create_and_start_with_poly_data(&l, late_bridge_answer)
	result, ok, handed_over := mcp_bridge_await(g, job, LATE_BRIDGE, generation, started)
	elapsed := time.tick_since(started)
	thread.join(th); thread.destroy(th)
	testing.expect(t, l.completed, "the late reply still finds its job claimed")
	testing.expect(t, ok && !handed_over && result == "sealed-result", "a reply after 1.5 s is returned, not dropped")
	testing.expect(t, elapsed >= 2 * time.Second && elapsed < 4 * time.Second, "it waited past 1.5 s and inside the signed deadline")
}

@(test)
test_nmu3_with_a_live_browser_registration_the_bridge_hands_over_at_1_5_s :: proc(t: ^testing.T) {
	sync.mutex_lock(&late_test_mu); defer sync.mutex_unlock(&late_test_mu)
	context.allocator = runtime.heap_allocator()
	g, job, generation := late_env(t, "req_late_browser")
	defer late_env_destroy(g, job)
	now := mcp_bridge_now_ms()
	testing.expect(t, mcp.worker_register(&g.mcp_control_handlers.registrations, LATE_OWNER, "dev_browser", "tab_1", true, now + 30000, now))
	started := time.tick_now()
	_, ok, handed_over := mcp_bridge_await(g, job, LATE_BRIDGE, generation, started)
	elapsed := time.tick_since(started)
	testing.expect(t, !ok)
	testing.expect(t, handed_over, "a hand-over, not a bridge failure (REQ-NMU-4 does not fall through)")
	testing.expect(t, elapsed >= MCP_BRIDGE_SPLIT && elapsed < 2 * time.Second, "the browser keeps the rest of the window")
}

// The wait never runs past the job's own deadline (the deadline is not widened).
@(test)
test_nmu3_no_browser_wait_stops_at_the_signed_deadline :: proc(t: ^testing.T) {
	sync.mutex_lock(&late_test_mu); defer sync.mutex_unlock(&late_test_mu)
	context.allocator = runtime.heap_allocator()
	g, job, generation := late_env(t, "req_late_deadline")
	defer late_env_destroy(g, job)
	job.deadline_ms = mcp_bridge_now_ms() + 2000
	started := time.tick_now()
	_, ok, handed_over := mcp_bridge_await(g, job, LATE_BRIDGE, generation, started)
	elapsed := time.tick_since(started)
	testing.expect(t, !ok && !handed_over, "a deadline miss is a failure")
	testing.expect(t, elapsed >= MCP_BRIDGE_SPLIT && elapsed < 2500 * time.Millisecond, "the wait ends at the deadline")
}
