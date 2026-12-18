package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

// Sandbox audit events, bridge side (docs/specs/sandboxed-agents.md §5.10).
// Callers (launcher M1.2, channel gate M1.3, egress proxy M1.5) report a kind
// plus plaintext metadata and an optional human detail (hostname, command,
// path). The detail is sealed here with the account keyring before it is
// queued; with the vault locked it is dropped, never sent in plaintext. The
// queue drains as `sandbox_event` frames only to hubs that advertise
// contracts.BRIDGE_READY_SANDBOX_EVENTS.

SANDBOX_EVENT_QUEUE_CAP :: 512
// A detail is cut to this many bytes before sealing, so one event always fits a
// frame (an oversized frame would be dropped whole by the hub).
SANDBOX_EVENT_DETAIL_MAX :: 2048

Sandbox_Event_Entry :: struct {
	agent_instance_id, chain_id, project_id, kind, decision, detail_sealed: string, // heap-owned
	count: int,
	ts_ms: i64,
}

// Seam for tests: seal a plaintext detail document ("" = drop the detail).
Sandbox_Event_Sealer :: #type proc(document: string, allocator: runtime.Allocator) -> string

sandbox_event_sealer: Sandbox_Event_Sealer = sandbox_event_seal_with_keyring
bridge_hub_sandbox_events_supported: bool

@(private = "file")
sandbox_event_mutex: sync.Mutex
@(private = "file")
sandbox_event_queue: [dynamic]Sandbox_Event_Entry
@(private = "file")
sandbox_event_dropped: int

sandbox_event_seal_with_keyring :: proc(document: string, allocator: runtime.Allocator) -> string {
	status, kr := bridge_vault_status_and_key()
	defer vault.keyring_wipe(&kr)
	if status != .Unlocked do return ""
	sealed, ok := bridge_encrypt_vault_text(document, &kr, allocator)
	return sealed if ok else ""
}

// bridge_sandbox_event_emit queues one event. kind must be one of the hub's
// domain.SANDBOX_EVENT_KINDS; detail may be "" and is never queued in plaintext.
// Tests only: sees every emitted event with its plaintext detail.
sandbox_event_observer: proc(kind, instance_id, decision, detail: string)

bridge_sandbox_event_emit :: proc(kind, instance_id, chain_id, project_id, decision, detail: string) {
	if sandbox_event_observer != nil do sandbox_event_observer(kind, instance_id, decision, detail)
	heap := runtime.heap_allocator()
	sealed := ""
	detail := detail
	if len(detail) > SANDBOX_EVENT_DETAIL_MAX {
		// Cut on a UTF-8 boundary: never split a multi-byte rune.
		cut := SANDBOX_EVENT_DETAIL_MAX
		for cut > 0 && (detail[cut] & 0xC0) == 0x80 do cut -= 1
		detail = detail[:cut]
	}
	if detail != "" {
		// Typed wrapper so the sealed document cannot pass for another sealed value.
		doc, err := json.marshal(struct{type, kind, detail: string}{"sandbox_event_detail", kind, detail}, allocator = context.temp_allocator)
		if err == nil do sealed = sandbox_event_sealer(string(doc), heap)
	}
	e := Sandbox_Event_Entry{
		agent_instance_id = strings.clone(instance_id, heap), chain_id = strings.clone(chain_id, heap), project_id = strings.clone(project_id, heap),
		kind = strings.clone(kind, heap), decision = strings.clone(decision, heap), detail_sealed = sealed,
		count = 1, ts_ms = time.to_unix_nanoseconds(time.now()) / 1_000_000,
	}
	sync.mutex_lock(&sandbox_event_mutex)
	defer sync.mutex_unlock(&sandbox_event_mutex)
	if sandbox_event_queue == nil do sandbox_event_queue = make([dynamic]Sandbox_Event_Entry, heap)
	if len(sandbox_event_queue) >= SANDBOX_EVENT_QUEUE_CAP {
		sandbox_event_dropped += 1
		if sandbox_event_dropped == 1 || sandbox_event_dropped % 100 == 0 do fmt.eprintfln("sandbox events: queue full, %d event(s) dropped", sandbox_event_dropped)
		sandbox_event_entry_free(&e)
		return
	}
	append(&sandbox_event_queue, e)
}

sandbox_event_entry_free :: proc(e: ^Sandbox_Event_Entry) {
	heap := runtime.heap_allocator()
	delete(e.agent_instance_id, heap); delete(e.chain_id, heap); delete(e.project_id, heap)
	delete(e.kind, heap); delete(e.decision, heap); delete(e.detail_sealed, heap)
	e^ = {}
}

// sandbox_event_take removes up to max entries (oldest first) for one frame.
sandbox_event_take :: proc(max_entries: int) -> [dynamic]Sandbox_Event_Entry {
	sync.mutex_lock(&sandbox_event_mutex)
	defer sync.mutex_unlock(&sandbox_event_mutex)
	n := min(max_entries, len(sandbox_event_queue))
	out := make([dynamic]Sandbox_Event_Entry, 0, n, runtime.heap_allocator())
	for i in 0 ..< n do append(&out, sandbox_event_queue[i])
	remove_range(&sandbox_event_queue, 0, n)
	return out
}

@(private = "file")
sandbox_event_restore :: proc(batch: [dynamic]Sandbox_Event_Entry) {
	sync.mutex_lock(&sandbox_event_mutex)
	defer sync.mutex_unlock(&sandbox_event_mutex)
	inject_at(&sandbox_event_queue, 0, ..batch[:])
}

sandbox_event_frame_json :: proc(batch: []Sandbox_Event_Entry, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"type":"`)
	strings.write_string(&b, contracts.SANDBOX_EVENT_FRAME_TYPE)
	strings.write_string(&b, `","entries":[`)
	for e, i in batch {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, `{"agent_instance_id":`); json_write_string(&b, e.agent_instance_id)
		strings.write_string(&b, `,"chain_id":`); json_write_string(&b, e.chain_id)
		strings.write_string(&b, `,"project_id":`); json_write_string(&b, e.project_id)
		strings.write_string(&b, `,"kind":`); json_write_string(&b, e.kind)
		strings.write_string(&b, `,"decision":`); json_write_string(&b, e.decision)
		strings.write_string(&b, `,"detail":`); json_write_string(&b, e.detail_sealed)
		fmt.sbprintf(&b, `,"count":%d,"ts_ms":%d}}`, e.count, e.ts_ms)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)

	json_write_string :: proc(b: ^strings.Builder, s: string) {
		out, _ := json.marshal(s, allocator = context.temp_allocator)
		strings.write_string(b, string(out))
	}
}

// bridge_sandbox_events_drain sends at most one frame per hub-loop iteration.
bridge_sandbox_events_drain :: proc(conn: ^ws.Connection) {
	if !sync.atomic_load(&bridge_hub_sandbox_events_supported) do return
	batch := sandbox_event_take(contracts.SANDBOX_EVENT_MAX_ENTRIES)
	if len(batch) == 0 {
		delete(batch)
		return
	}
	frame := sandbox_event_frame_json(batch[:])
	for len(frame) > contracts.SANDBOX_EVENT_MAX_FRAME_BYTES && len(batch) > 1 {
		// Put the tail back and shrink the frame.
		tail := make([dynamic]Sandbox_Event_Entry, 0, 1, runtime.heap_allocator())
		append(&tail, pop(&batch))
		sandbox_event_restore(tail)
		delete(tail)
		frame = sandbox_event_frame_json(batch[:])
	}
	if !bridge_hub_send(conn, frame) {
		sandbox_event_restore(batch)
		delete(batch)
		return
	}
	for &e in batch do sandbox_event_entry_free(&e)
	delete(batch)
}
