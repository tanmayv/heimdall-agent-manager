package main

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"

// Tests that swap the global sealer, drain the global queue or emit events run
// one at a time (also taken by the M1.5 boundary tests, which emit).
sandbox_event_test_mu: sync.Mutex

@(private = "file")
fake_sealer :: proc(document: string, allocator: runtime.Allocator) -> string {
	return strings.clone("vault:v2:e1:FAKESEALED", allocator)
}

@(private = "file")
locked_sealer :: proc(document: string, allocator: runtime.Allocator) -> string {
	return ""
}

// The bridge never queues a plaintext detail: sealed with the keyring, or dropped
// when the vault is locked. The frame carries metadata plus the sealed token only.
@(test)
test_sandbox_event_emit_seals_or_drops_detail :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_sealer
	defer sandbox_event_sealer = saved
	_ = sandbox_event_take(1 << 20) // start empty
	sandbox_event_sealer = fake_sealer
	bridge_sandbox_event_emit("egress_deny", "inst_1", "chain_1", "proj_1", "deny", "evil.example.com:443")
	bridge_sandbox_event_emit("spawn", "inst_1", "chain_1", "proj_1", "", "")
	sandbox_event_sealer = locked_sealer
	bridge_sandbox_event_emit("capability_refused", "inst_1", "chain_1", "proj_1", "refused", "agent.shell.start")
	batch := sandbox_event_take(10)
	defer { for &e in batch do sandbox_event_entry_free(&e); delete(batch) }
	testing.expect_value(t, len(batch), 3)
	if len(batch) != 3 do return
	testing.expect_value(t, batch[0].detail_sealed, "vault:v2:e1:FAKESEALED")
	testing.expect_value(t, batch[1].detail_sealed, "")
	testing.expect_value(t, batch[2].detail_sealed, "")
	frame := sandbox_event_frame_json(batch[:])
	testing.expect(t, strings.contains(frame, `"type":"sandbox_event"`), "frame type")
	testing.expect(t, !strings.contains(frame, "evil.example.com") && !strings.contains(frame, "agent.shell.start"), "no plaintext detail in the frame")
	testing.expect(t, strings.contains(frame, `"kind":"capability_refused"`) && strings.contains(frame, `"decision":"refused"`), "metadata stays")
}

@(private = "file")
captured_doc: string

@(private = "file")
capturing_sealer :: proc(document: string, allocator: runtime.Allocator) -> string {
	delete(captured_doc, runtime.heap_allocator())
	captured_doc = strings.clone(document, runtime.heap_allocator())
	return strings.clone("vault:v2:e1:CAPTURED", allocator)
}

// What gets sealed is the typed wrapper {"type":"sandbox_event_detail","kind","detail"}
// (so a lifted sealed value cannot pass for an event detail), with the detail
// capped at SANDBOX_EVENT_DETAIL_MAX bytes on a UTF-8 boundary.
@(test)
test_sandbox_event_emit_seals_typed_capped_wrapper :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_sealer
	defer sandbox_event_sealer = saved
	defer { delete(captured_doc, runtime.heap_allocator()); captured_doc = "" }
	_ = sandbox_event_take(1 << 20)
	sandbox_event_sealer = capturing_sealer
	// 2047 ASCII bytes then a 3-byte rune straddling the cap, then more.
	long := strings.concatenate({strings.repeat("a", SANDBOX_EVENT_DETAIL_MAX - 1, context.temp_allocator), "€", strings.repeat("b", 100, context.temp_allocator)}, context.temp_allocator)
	bridge_sandbox_event_emit("egress_deny", "inst_1", "chain_1", "proj_1", "deny", long)
	batch := sandbox_event_take(10)
	defer { for &e in batch do sandbox_event_entry_free(&e); delete(batch) }
	testing.expect_value(t, len(batch), 1)
	Wrapper :: struct { type, kind, detail: string }
	w: Wrapper
	uerr := json.unmarshal_string(captured_doc, &w, allocator = context.temp_allocator)
	testing.expectf(t, uerr == nil, "sealed document is JSON: %v %q", uerr, captured_doc[:min(80, len(captured_doc))])
	testing.expect_value(t, w.type, "sandbox_event_detail")
	testing.expect_value(t, w.kind, "egress_deny")
	testing.expect_value(t, len(w.detail), SANDBOX_EVENT_DETAIL_MAX - 1) // the straddling rune is dropped whole
	testing.expect(t, !strings.contains(w.detail, "b"), "tail beyond the cap dropped")
	free_all(context.temp_allocator)
}
