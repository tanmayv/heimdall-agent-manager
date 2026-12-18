package agent

// Bridge roster-loss hints (contracts.Agent_Roster_Loss_Frame, REQ-HP-4
// follow-up). A bridge whose hosted pass found an agent run gone with no daemon
// tombstone has no exit code the Hub would accept as process_exit evidence, so
// it can only say "probe this run now". A hint is never evidence: it queues the
// instance for the existing generation-bound probe (agent_liveness ->
// probe_instance), and only that probe's answer may make the row terminal
// (apply_observed_absent_projection). The bridge reader only validates and
// queues; the probe waits for a reply on that same reader, so it runs from
// the task engine timer (taskv2.drain_roster_loss_hints).

import "base:runtime"
import "core:crypto/hash"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Bounds both the rate-limit table and the pending queue.
ROSTER_LOSS_HINT_ROWS :: 128
// A repeated hint for the same bridge, instance and run is dropped for this long.
ROSTER_LOSS_HINT_INTERVAL :: 60 * time.Second

Roster_Loss_Hint :: struct {
	bridge_id, instance_id: string,
	run_count:              int,
}

Roster_Loss_Hint_Row :: struct {
	key:  [32]byte,
	at:   time.Tick,
	used: bool,
}

// Both tables live on the heap, allocated on first use: Agent_Service is held by value (also on
// test threads' stacks), so it must not grow by the table's size.
Roster_Loss_Hints :: struct {
	mutex:   sync.Mutex,
	seen:    []Roster_Loss_Hint_Row,       // heap, ROSTER_LOSS_HINT_ROWS once allocated
	pending: [dynamic]Roster_Loss_Hint, // heap; strings heap-owned
}

Roster_Loss_Hint_Result :: enum {
	Queued,
	Ignored,      // malformed, not this bridge's, not the current run, or not eligible
	Rate_Limited, // the same run was hinted within ROSTER_LOSS_HINT_INTERVAL
	Full,         // the pending queue is at its bound
}

// roster_loss_hint_eligible: a row a hint may ask about. A terminal row needs
// nothing; launching and stopping rows belong to the start and stop paths,
// which run their own probes under their own fences.
roster_loss_hint_eligible :: proc(inst: domain.Agent_Instance) -> bool {
	if inst.run_count <= 0 do return false
	if inst.runtime_status == "launching" || inst.runtime_status == "stopping" do return false
	return inst.runtime_status == "unreachable" || runtime_expected_active(inst.runtime_status)
}

@(private = "file")
roster_loss_hint_key :: proc(bridge_id, instance_id: string, run_count: int) -> (key: [32]byte) {
	identity := fmt.tprintf("%q/%q/%d", bridge_id, instance_id, run_count)
	hash.hash_string_to_buffer(.SHA256, identity, key[:])
	return
}

// note_roster_loss_hint validates a hint against the instance row and queues
// it. bridge_id is the authenticated connection's. Safe on the bridge reader:
// one row read, no Bridge I/O, no state change.
note_roster_loss_hint :: proc(service: ^Agent_Service, bridge_id, instance_id: string, run_count: int) -> Roster_Loss_Hint_Result {
	if service == nil || service.agents == nil || bridge_id == "" || run_count <= 0 do return .Ignored
	if instance_id == "" || len(instance_id) > contracts.AGENT_ROSTER_LOSS_INSTANCE_ID_MAX do return .Ignored
	inst, found, _ := iface.agent_get_instance(service.agents, instance_id)
	if !found do return .Ignored
	defer domain.agent_instance_destroy(&inst)
	if inst.bridge_id != bridge_id || inst.run_count != run_count || !roster_loss_hint_eligible(inst) do return .Ignored

	key := roster_loss_hint_key(bridge_id, instance_id, run_count)
	hints := &service.roster_loss_hints
	sync.mutex_lock(&hints.mutex)
	defer sync.mutex_unlock(&hints.mutex)
	heap := runtime.heap_allocator()
	if hints.seen == nil do hints.seen = make([]Roster_Loss_Hint_Row, ROSTER_LOSS_HINT_ROWS, heap)
	slot := -1
	oldest := -1
	for row, i in hints.seen {
		if row.used && row.key == key {
			if time.tick_since(row.at) < ROSTER_LOSS_HINT_INTERVAL do return .Rate_Limited
			slot = i
			break
		}
		if !row.used {
			if slot < 0 do slot = i
		} else if oldest < 0 || row.at._nsec < hints.seen[oldest].at._nsec {
			oldest = i
		}
	}
	if len(hints.pending) >= ROSTER_LOSS_HINT_ROWS do return .Full
	if slot < 0 do slot = oldest
	hints.seen[slot] = {key = key, at = time.tick_now(), used = true}
	if hints.pending == nil do hints.pending = make([dynamic]Roster_Loss_Hint, heap)
	append(&hints.pending, Roster_Loss_Hint{strings.clone(bridge_id, heap), strings.clone(instance_id, heap), run_count})
	return .Queued
}

// roster_loss_hints_take removes and returns every queued hint (temp strings).
roster_loss_hints_take :: proc(service: ^Agent_Service) -> []Roster_Loss_Hint {
	if service == nil do return nil
	heap := runtime.heap_allocator()
	hints := &service.roster_loss_hints
	sync.mutex_lock(&hints.mutex)
	defer sync.mutex_unlock(&hints.mutex)
	if len(hints.pending) == 0 do return nil
	out := make([]Roster_Loss_Hint, len(hints.pending), context.temp_allocator)
	for h, i in hints.pending {
		out[i] = {strings.clone(h.bridge_id, context.temp_allocator), strings.clone(h.instance_id, context.temp_allocator), h.run_count}
		delete(h.bridge_id, heap)
		delete(h.instance_id, heap)
	}
	clear(&hints.pending)
	return out
}

// roster_loss_hints_destroy frees the queue (tests and shutdown).
roster_loss_hints_destroy :: proc(service: ^Agent_Service) {
	if service == nil do return
	_ = roster_loss_hints_take(service)
	delete(service.roster_loss_hints.pending)
	service.roster_loss_hints.pending = nil
	delete(service.roster_loss_hints.seen, runtime.heap_allocator())
	service.roster_loss_hints.seen = nil
}

// roster_loss_hint_probe re-reads the hinted row and, while it is still the
// hinted bridge and run and still eligible, runs the existing generation-bound
// probe now (bypassing a cached live answer). ok=false: the hint is stale and
// nothing was asked. The returned row is the probed one; the caller destroys it
// and must apply any projection guarded by its generation. Call outside a UoW
// and off the bridge reader.
roster_loss_hint_probe :: proc(service: ^Agent_Service, hint: Roster_Loss_Hint) -> (inst: domain.Agent_Instance, fact: Agent_Liveness, ok: bool) {
	if service == nil || service.agents == nil do return
	found: bool
	inst, found, _ = iface.agent_get_instance(service.agents, hint.instance_id)
	if !found do return {}, {}, false
	if inst.bridge_id != hint.bridge_id || inst.run_count != hint.run_count || !roster_loss_hint_eligible(inst) {
		domain.agent_instance_destroy(&inst)
		return {}, {}, false
	}
	fact = agent_liveness(service, inst, force_probe = true)
	return inst, fact, true
}

// roster_loss_absence: the probe proved the run gone (the only answers that
// may project a row terminal without a child exit report).
roster_loss_absence :: proc(fact: Agent_Liveness) -> (Agent_Liveness_Reason, bool) {
	if fact.state != .Exited do return .not_observed, false
	if fact.reason == .missing_from_pty_roster || fact.reason == .orphan_reaped do return fact.reason, true
	return .not_observed, false
}
