package main

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

// agent_roster_loss hints (contracts.Agent_Roster_Loss_Frame, REQ-HP-4
// follow-up). The agent hosted pass found a run gone without a tombstone
// (agent_hosted_report_lost): absent from a complete roster, OS identity gone,
// and no exit code the Hub would accept. The pass only notes it here (it holds
// the kind lock: no I/O); the hub-runtime loop sends it and keeps it pending
// while a send fails. The caller's exit_reported fence makes a run's hint
// one-shot across bridge restarts; a pending hint lives in memory only, so a
// restart before it is sent leaves the run to the Hub's ordinary probes.
// The Hub treats it as a request to probe, never as evidence.

@(private = "file")
bridge_agent_roster_loss_mu: sync.Mutex
@(private = "file")
bridge_agent_roster_loss_pending: map[string]int // instance (heap) -> lost run

BRIDGE_AGENT_ROSTER_LOSS_MAX :: 4096

// bridge_agent_roster_loss_note records a lost run for the Hub. A later run of
// the same instance replaces an older pending one (the Hub ignores any run
// that is not the row's current one); keep_newer never lowers it.
bridge_agent_roster_loss_note :: proc(instance: string, run_count: int) {
	if instance == "" || run_count <= 0 || len(instance) > contracts.AGENT_ROSTER_LOSS_INSTANCE_ID_MAX do return
	heap := runtime.heap_allocator()
	sync.mutex_lock(&bridge_agent_roster_loss_mu); defer sync.mutex_unlock(&bridge_agent_roster_loss_mu)
	if bridge_agent_roster_loss_pending == nil do bridge_agent_roster_loss_pending = make(map[string]int, allocator = heap)
	if previous, exists := bridge_agent_roster_loss_pending[instance]; exists {
		if run_count > previous do bridge_agent_roster_loss_pending[instance] = run_count
		return
	}
	if len(bridge_agent_roster_loss_pending) >= BRIDGE_AGENT_ROSTER_LOSS_MAX do return
	bridge_agent_roster_loss_pending[strings.clone(instance, heap)] = run_count
}

// bridge_agent_roster_loss_take removes and returns every pending hint (temp).
bridge_agent_roster_loss_take :: proc() -> []contracts.Agent_Roster_Loss_Frame {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&bridge_agent_roster_loss_mu); defer sync.mutex_unlock(&bridge_agent_roster_loss_mu)
	frames := make([dynamic]contracts.Agent_Roster_Loss_Frame, context.temp_allocator)
	for instance, run in bridge_agent_roster_loss_pending {
		append(&frames, contracts.Agent_Roster_Loss_Frame{type = contracts.AGENT_ROSTER_LOSS_FRAME, agent_instance_id = strings.clone(instance, context.temp_allocator), run_count = run})
		delete(instance, heap)
	}
	clear(&bridge_agent_roster_loss_pending)
	return frames[:]
}

// bridge_agent_roster_loss_drain sends the pending hints on the hub-runtime
// socket; a failed send keeps the rest pending for the next connection.
bridge_agent_roster_loss_drain :: proc(conn: ^ws.Connection) {
	bridge_agent_roster_loss_drain_via(conn, bridge_hub_send)
}

bridge_agent_roster_loss_drain_via :: proc(conn: ^ws.Connection, send: proc(conn: ^ws.Connection, text: string) -> bool) {
	frames := bridge_agent_roster_loss_take()
	for frame, i in frames {
		data, err := json.marshal(frame, allocator = context.temp_allocator)
		if err != nil do continue
		if !send(conn, string(data)) {
			for rest in frames[i:] do bridge_agent_roster_loss_note(rest.agent_instance_id, rest.run_count)
			return
		}
	}
}

// bridge_agent_roster_loss_reset drops pending hints (tests).
bridge_agent_roster_loss_reset :: proc() {
	_ = bridge_agent_roster_loss_take()
}
