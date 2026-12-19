package main

// Agent starts that arrive before the first hosted pass (F6, REQ-HP-8 step 5).
//
// A Hub start (start_agent, or the older launch_agent) for an agent may not run while the agent gate is
// closed (bridge_agent_gate): the bridge does not yet know which children survived its restart. The
// launch path refuses it with the retriable bridge_reconciling, but the Hub sends a user start or
// restart without waiting for the result, and nothing on the Hub retries a refused agent start (apps
// have a reconciler that does; agents do not). The refusal was lost and the instance stayed launching.
//
// So the bridge holds such a command instead of refusing it, and puts it back on the dispatcher (same
// per-agent ordering key, fresh budget) the moment the gate opens. Every launch fence (superseded
// run_count, stop intent, revoked runs) applies when it runs. Nothing is reported as a failure, so no
// restart budget or failure attempt is spent (REQ-HP-7).
//
//   hold     agent_start_hold, called first by the handler: true means held, the handler returns.
//   replace  a later start for the same instance replaces the held one, so the gate opening launches
//            the newest run once and never two runs back to back.
//   drop     a stop or force reset for the instance drops the held start: the newer intent wins.
//   release  agent_start_hold_release, run when the gate opens (hosted_gate_record).
//   retry    while anything is held and the gate is closed, the gate is asked again every
//            AGENT_START_HOLD_RETRY_INTERVAL, which kicks a reconcile pass (single-flight). A first pass
//            that failed (daemon slow or unreachable, a kind's pass incomplete) is retried until one
//            completes, as the Hub's app reconciler does for apps by retrying the start. Nothing else
//            would: the periodic daemon watch waits for an open gate, and the Hub sends no new command.
//   bound    AGENT_START_HOLD_LIMIT; a start that does not fit is refused as before. That refusal is
//            NOT retried by the Hub (it does not consume a failed agent start), so such an instance
//            stays launching: the limit is a memory bound, far above any real burst, and logged as an
//            error when reached.
//
// The table is process memory: a bridge that restarts again forgets what it held, as it forgets any
// command in flight. While the daemon stays unreachable the start stays held (and the Hub row
// launching); it launches as soon as a pass completes.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

AGENT_START_HOLD_LIMIT :: 64
AGENT_START_HOLD_RETRY_INTERVAL :: 2 * time.Second

Agent_Start_Held :: struct {
	command_type, command_id, text: string,
	instance_id: string, // "" for a command naming several instances
}

@(private = "file")
agent_start_hold_mu: sync.Mutex
@(private = "file")
agent_start_hold_items: [dynamic]Agent_Start_Held

// Seams: the gate the hold asks, how the retry asks for a pass, where a released command goes, and
// whether a hold starts the retry thread. Tests replace them and drive agent_start_hold_retry_tick.
agent_start_hold_gate_proc: proc() -> string = agent_start_hold_gate_default
agent_start_hold_kick_proc: proc() = agent_start_hold_kick_default
agent_start_hold_requeue_proc: proc(command_type, command_id, text: string) -> bool = bridge_command_dispatch_requeue
agent_start_hold_retry_autostart := true

@(private = "file")
agent_start_hold_gate_default :: proc() -> string {
	return bridge_agent_gate()
}

// The gate kicks a reconcile pass on a thread when it is closed (one in flight at a time).
@(private = "file")
agent_start_hold_kick_default :: proc() {
	_ = bridge_agent_gate()
}

@(private = "file")
agent_start_hold_retry_running: bool

// agent_start_hold_retry_tick is one retry step: false once nothing is held (or what was held was
// released because the gate opened), true while starts still wait for a pass.
agent_start_hold_retry_tick :: proc() -> bool {
	if agent_start_hold_count() == 0 do return false
	if !hosted_gate_open() do agent_start_hold_kick_proc()
	if hosted_gate_open() {
		agent_start_hold_release() // normally done by hosted_gate_record already; idempotent
		return false
	}
	return true
}

// agent_start_hold_retry_active reports whether the retry thread runs. Tests and diagnostics.
agent_start_hold_retry_active :: proc() -> bool {
	return sync.atomic_load(&agent_start_hold_retry_running)
}

// agent_start_hold_retry_ensure starts the retry thread unless one runs.
@(private = "file")
agent_start_hold_retry_ensure :: proc() {
	if !agent_start_hold_retry_autostart do return
	if _, won := sync.atomic_compare_exchange_strong(&agent_start_hold_retry_running, false, true); !won do return
	thread.run(proc() {
		for {
			time.sleep(AGENT_START_HOLD_RETRY_INTERVAL)
			if !agent_start_hold_retry_tick() do break
			free_all(context.temp_allocator)
		}
		sync.atomic_store(&agent_start_hold_retry_running, false)
		// A start held between the last tick and the store found the thread still running.
		if agent_start_hold_count() > 0 && !hosted_gate_open() do agent_start_hold_retry_ensure()
	})
}

// agent_start_hold_instance is the one agent a held command starts: the top-level agent_instance_id
// (start_agent names it when it has one run entry and no stop; launch_agent always does).
@(private = "file")
agent_start_hold_instance :: proc(command_type, text: string, allocator := context.allocator) -> string {
	key := bridge_command_ordering_key(command_type, text)
	defer delete(key)
	if strings.has_prefix(key, "agent:") do return strings.clone(key[len("agent:"):], allocator)
	return ""
}

@(private = "file")
agent_start_held_delete :: proc(h: ^Agent_Start_Held) {
	delete(h.command_type, runtime.default_allocator())
	delete(h.command_id, runtime.default_allocator())
	delete(h.text, runtime.default_allocator())
	delete(h.instance_id, runtime.default_allocator())
	h^ = {}
}

// agent_start_hold holds a Hub agent start the closed gate would refuse. false: run it now (the gate is
// open, the command has no id, or the table is full and the launch path refuses it as before).
agent_start_hold :: proc(command_type, command_id, text: string) -> bool {
	if command_id == "" do return false
	refusal := agent_start_hold_gate_proc()
	if refusal == "" do return false
	instance_id := agent_start_hold_instance(command_type, text)
	defer delete(instance_id)
	held := false
	replaced := ""
	defer delete(replaced)
	{
		sync.mutex_guard(&agent_start_hold_mu)
		if agent_start_hold_items == nil do agent_start_hold_items = make([dynamic]Agent_Start_Held, runtime.default_allocator())
		for item in agent_start_hold_items {
			if item.command_id == command_id do return true // a Hub retry of a start already held
		}
		slot := -1
		if instance_id != "" {
			for item, i in agent_start_hold_items {
				if item.instance_id == instance_id { slot = i; break }
			}
		}
		entry := Agent_Start_Held{
			command_type = strings.clone(command_type, runtime.default_allocator()),
			command_id = strings.clone(command_id, runtime.default_allocator()),
			text = strings.clone(text, runtime.default_allocator()),
			instance_id = strings.clone(instance_id, runtime.default_allocator()),
		}
		if slot >= 0 {
			replaced = strings.clone(agent_start_hold_items[slot].command_id)
			agent_start_held_delete(&agent_start_hold_items[slot])
			agent_start_hold_items[slot] = entry
			held = true
		} else if len(agent_start_hold_items) < AGENT_START_HOLD_LIMIT {
			append(&agent_start_hold_items, entry)
			held = true
		} else {
			agent_start_held_delete(&entry)
		}
	}
	if !held {
		// Not retriable in practice: the Hub does not retry a refused agent start (see the header).
		fmt.eprintln("bridge agent start refused: hold table full; the Hub will not retry it", "type=", command_type, "command=", command_id, "instance=", instance_id, "refusal=", refusal)
		return false
	}
	fmt.println("bridge agent start held until the first hosted pass", "type=", command_type, "command=", command_id, "instance=", instance_id, "gate=", refusal)
	if replaced != "" do fmt.println("bridge agent start superseded while held", "command=", replaced, "by=", command_id, "instance=", instance_id)
	// The gate may have opened between its answer and the hold: release now, or nothing would.
	if hosted_gate_open() {
		agent_start_hold_release()
	} else {
		agent_start_hold_retry_ensure() // keep asking for a pass until one completes
	}
	return true
}

// agent_start_hold_drop forgets the held start of an instance a stop or force reset now owns.
agent_start_hold_drop :: proc(instance_id: string) {
	if strings.trim_space(instance_id) == "" do return
	dropped := make([dynamic]string, context.temp_allocator)
	{
		sync.mutex_guard(&agent_start_hold_mu)
		for i := len(agent_start_hold_items) - 1; i >= 0; i -= 1 {
			if agent_start_hold_items[i].instance_id != instance_id do continue
			append(&dropped, strings.clone(agent_start_hold_items[i].command_id, context.temp_allocator))
			agent_start_held_delete(&agent_start_hold_items[i])
			ordered_remove(&agent_start_hold_items, i)
		}
	}
	for id in dropped do fmt.println("bridge agent start dropped while held: a stop for the instance came after it", "command=", id, "instance=", instance_id)
}

// agent_start_hold_release puts every held start back on the dispatcher, in arrival order.
agent_start_hold_release :: proc() {
	items: [dynamic]Agent_Start_Held
	{
		sync.mutex_guard(&agent_start_hold_mu)
		if len(agent_start_hold_items) == 0 do return
		items = agent_start_hold_items
		agent_start_hold_items = make([dynamic]Agent_Start_Held, runtime.default_allocator())
	}
	defer delete(items)
	for &item in items {
		requeued := agent_start_hold_requeue_proc(item.command_type, item.command_id, item.text)
		fmt.println("bridge agent start released: the first hosted pass completed", "type=", item.command_type, "command=", item.command_id, "instance=", item.instance_id, "requeued=", requeued)
		agent_start_held_delete(&item)
	}
}

// agent_start_hold_count is how many starts are held. Tests and diagnostics.
agent_start_hold_count :: proc() -> int {
	sync.mutex_guard(&agent_start_hold_mu)
	return len(agent_start_hold_items)
}

// agent_start_hold_reset forgets every held start without running it. Tests only.
agent_start_hold_reset :: proc() {
	sync.mutex_guard(&agent_start_hold_mu)
	for &item in agent_start_hold_items do agent_start_held_delete(&item)
	delete(agent_start_hold_items)
	agent_start_hold_items = nil
}
