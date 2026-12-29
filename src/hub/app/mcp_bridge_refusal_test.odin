package app

// REQ-NMU-5/6: a bridge's verified signed refusal ends the hub's wait at once
// (instead of the full signed deadline) and is kept for the request's error.

import "base:runtime"
import "core:testing"
import "core:thread"
import "core:time"
import mcp "odin_test:hub/service/mcp"
import project "odin_test:hub/service/project"
import vault "odin_test:lib/vault"

@(private = "file")
REFUSE_OWNER :: "usr_refuse"
@(private = "file")
REFUSE_BRIDGE :: "brg_refuse"
@(private = "file")
REFUSE_DEVICE :: "dev_refuse_bridge"

@(private = "file")
Refusing_Bridge :: struct {g: ^App_Graph, job: vault.Control_Job, generation: int, recorded: bool}

@(private = "file")
refusing_bridge :: proc(r: ^Refusing_Bridge) {
	time.sleep(300 * time.Millisecond)
	r.recorded = mcp.worker_refuse(&r.g.mcp_control_handlers.workers, REFUSE_OWNER, REFUSE_DEVICE, r.job.request_id, r.job.generation, r.job.deadline_ms, .Vault_Locked, mcp_bridge_now_ms(), connection_generation = r.generation)
}

@(test)
test_nmu5_a_signed_refusal_ends_the_bridge_wait_and_is_kept :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator() // the refusing thread is created from here
	g := new(App_Graph)
	defer free(g)
	_, generation, _ := project.bridge_runtime_registry_accept_live(&g.bridge_runtime_registry, REFUSE_BRIDGE, false, "", REFUSE_OWNER)
	defer project.bridge_runtime_registry_destroy(&g.bridge_runtime_registry)
	defer mcp.worker_registrations_free(&g.mcp_control_handlers.registrations)
	testing.expect(t, generation != 0)
	// A recall job waits to its full deadline when the bridge stays silent.
	job := vault.Control_Job{owner = REFUSE_OWNER, request_id = "req_refuse", generation = "g1", operation = vault.CONTROL_RECALL_OPERATION, payload = "{}", deadline_ms = mcp_bridge_now_ms() + 4000}
	testing.expect(t, mcp.worker_begin(&g.mcp_control_handlers.workers, job))
	defer mcp.worker_end(&g.mcp_control_handlers.workers, job.request_id, job.generation)
	testing.expect(t, mcp.worker_assign(&g.mcp_control_handlers.workers, job.request_id, job.generation, REFUSE_DEVICE, generation))
	r := Refusing_Bridge{g = g, job = job, generation = generation}
	started := time.tick_now()
	th := thread.create_and_start_with_poly_data(&r, refusing_bridge)
	_, ok, handed_over := mcp_bridge_await(g, job, REFUSE_BRIDGE, generation, started)
	elapsed := time.tick_since(started)
	thread.join(th); thread.destroy(th)
	testing.expect(t, r.recorded, "the refusal matched the assigned job")
	testing.expect(t, !ok && !handed_over)
	testing.expectf(t, elapsed < 2 * time.Second, "stopped at the refusal, not the 4 s deadline (%v)", elapsed)
	// The request reads it after the bridge's claim is released (dispatch's unclaim).
	mcp.worker_unclaim(&g.mcp_control_handlers.workers, job.request_id, job.generation, REFUSE_DEVICE, mcp_bridge_now_ms())
	reason, kept := mcp.worker_refused(&g.mcp_control_handlers.workers, job.request_id, job.generation)
	testing.expect(t, kept && reason == .Vault_Locked)
}
