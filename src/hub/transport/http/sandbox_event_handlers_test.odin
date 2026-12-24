package http

import "core:testing"
import domain "odin_test:hub/domain"
import sandbox_events_service "odin_test:hub/service/sandbox_events"

// The ingest keeps only well-formed entries: known kind, an instance, and a
// detail that is sealed or empty. A plaintext hostname/command never queues.
@(test)
test_sandbox_event_frame_rejects_plaintext_and_unknown :: proc(t: ^testing.T) {
	svc := sandbox_events_service.new_service(nil)
	defer sandbox_events_service.service_free(&svc)
	frame := `{"type":"sandbox_event","entries":[` +
		`{"agent_instance_id":"inst_1","chain_id":"c","project_id":"p","kind":"egress_deny","decision":"deny","detail":"vault:v2:e1:abc","count":2,"ts_ms":1000},` +
		`{"agent_instance_id":"inst_1","kind":"egress_deny","detail":"evil.example.com","ts_ms":1000},` +
		`{"agent_instance_id":"inst_1","kind":"rm_rf","detail":"","ts_ms":1000},` +
		`{"agent_instance_id":"","kind":"spawn","detail":"","ts_ms":1000},` +
		`{"agent_instance_id":"inst_1","kind":"spawn","detail":"","ts_ms":999999999999999},` +
		// Plaintext smuggled through the metadata fields is refused too.
		`{"agent_instance_id":"inst_1","kind":"egress_deny","decision":"evil.example.com","detail":"","ts_ms":1000},` +
		`{"agent_instance_id":"inst_1","chain_id":"evil.example.com","kind":"egress_deny","decision":"deny","detail":"","ts_ms":1000},` +
		`{"agent_instance_id":"inst_1","project_id":"curl https://x","kind":"spawn","detail":"","ts_ms":1000},` +
		`{"agent_instance_id":"inst/../1","kind":"spawn","detail":"","ts_ms":1000}]}`
	stats := bridge_apply_sandbox_event_frame(&svc, "brg_1", frame, now_ms = 5000)
	testing.expect_value(t, stats.accepted, 2)
	testing.expect_value(t, stats.rejected, 7)
	testing.expect_value(t, len(svc.queue), 2)
	if len(svc.queue) == 2 {
		e := svc.queue[0]
		testing.expect_value(t, e.bridge_id, "brg_1")
		testing.expect_value(t, e.detail_sealed, "vault:v2:e1:abc")
		testing.expect_value(t, e.count, 2)
		testing.expect_value(t, svc.queue[1].ts_ms, i64(5000)) // far-future ts clamped to receipt
		for q in svc.queue do testing.expect(t, domain.sandbox_event_detail_acceptable(q.detail_sealed), "only sealed or empty details queue")
	}
}
