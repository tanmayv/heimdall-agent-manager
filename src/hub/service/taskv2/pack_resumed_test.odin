package taskv2

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"

// REQ-SBX-RES-4: the pack's `resumed` object names why the interrupted run of a
// sandboxed agent ended, for the work lease that resumes it, and only for it.

@(private = "file")
rs_grant :: proc(id: i64, lease: string, kind := "work") -> domain.Task_Event {
	return {event_id = id, ts_ms = id * 1000, kind = EV_LEASE_GRANTED, payload_json = strings.concatenate({`{"kind":"`, kind, `","lease_id":"`, lease, `"}`}, context.temp_allocator)}
}

@(private = "file")
rs_ev :: proc(id: i64, kind, payload: string) -> domain.Task_Event {
	return {event_id = id, ts_ms = id * 1000, kind = kind, payload_json = payload}
}

@(private = "file")
RS_BLOCK :: `{"lease_id":"l1","kind":"work","attempt_no":1,"dispatch_failed":true,"waiting_on":{"kind":"agent_not_running","agent_id":"a","since_ms":9500}}`

@(test)
test_pack_resumed_names_the_sandbox_restart :: proc(t: ^testing.T) {
	work2 := domain.Task_Lease{lease_id = "l2", kind = domain.LEASE_KIND_WORK, attempt_no = 2}
	// A new attempt after a counted OOM restart.
	evs := []domain.Task_Event{
		rs_grant(1, "l1"),
		rs_ev(9, EV_HEARTBEAT, `{"note":"x"}`),
		rs_ev(10, EV_BLOCKED, RS_BLOCK),
		rs_ev(40, EV_RECOVERY_RESTARTED, `{"agent_id":"a","target":"agent","sandbox_cause":"oom","sandbox_restart":1,"sandbox_restarts_max":3}`),
		rs_ev(41, EV_ANSWERED, `{}`),
		rs_grant(48, "l2"),
	}
	got, ok := resumed_pack_json(evs, work2)
	testing.expectf(t, ok, "resumed after a restart: %s", got)
	testing.expect_value(t, jsonx.extract_string(got, "cause", "", true, context.temp_allocator), "oom")
	testing.expect_value(t, jsonx.extract_int(got, "restart", 0, true), 1)
	testing.expect_value(t, jsonx.extract_int(got, "restarts_max", 0, true), 3)
	testing.expect_value(t, jsonx.extract_string(got, "interrupted_at", "", true, context.temp_allocator), ms_to_rfc3339(9500))
	testing.expect_value(t, jsonx.extract_string(got, "restarted_at", "", true, context.temp_allocator), ms_to_rfc3339(40_000))

	// Each cause the hub restarts for, including the uncounted capability wait
	// (no restart number) and a reap after a bridge/VM restart (unknown).
	for cause in ([]string{"crash", "wall_clock", "sandbox_unavailable", "unknown"}) {
		payload := strings.concatenate({`{"agent_id":"a","target":"agent","sandbox_cause":"`, cause, `"`, `,"sandbox_restart":2,"sandbox_restarts_max":3}` if cause != "sandbox_unavailable" else `}`}, context.temp_allocator)
		evs[3] = rs_ev(40, EV_RECOVERY_RESTARTED, payload)
		r, rok := resumed_pack_json(evs, work2)
		testing.expectf(t, rok && jsonx.extract_string(r, "cause", "", true, context.temp_allocator) == cause, "%s: %s", cause, r)
		_, numbered := jsonx.extract_int_found(r, "restart", true)
		testing.expectf(t, numbered == (cause != "sandbox_unavailable"), "%s: restart number: %s", cause, r)
	}

	// A retained claim (the same lease, active again after the restart).
	evs[3] = rs_ev(40, EV_RECOVERY_RESTARTED, `{"agent_id":"a","target":"agent","sandbox_cause":"crash","sandbox_restart":1,"sandbox_restarts_max":3}`)
	retained := evs[:5]
	_, rok := resumed_pack_json(retained, domain.Task_Lease{lease_id = "l1", kind = domain.LEASE_KIND_WORK, attempt_no = 1})
	testing.expect(t, rok, "a retained claim resumes from the restart too")

	// Not resumed: a review lease; a host-mode restart (no sandbox_cause); work
	// submitted or handed off since; a later attempt of another lease.
	_, rv := resumed_pack_json(evs, domain.Task_Lease{lease_id = "r1", kind = domain.LEASE_KIND_REVIEW, attempt_no = 2})
	testing.expect(t, !rv, "a review lease is never resumed")
	host := []domain.Task_Event{rs_grant(1, "l1"), rs_ev(10, EV_BLOCKED, RS_BLOCK), rs_ev(40, EV_RECOVERY_RESTARTED, `{"agent_id":"a","target":"agent"}`), rs_grant(48, "l2")}
	_, hv := resumed_pack_json(host, work2)
	testing.expect(t, !hv, "a host-mode restart is not a sandbox resume")
	for kind in ([]string{EV_SUBMITTED, EV_HANDOFF}) {
		later := make([dynamic]domain.Task_Event, context.temp_allocator)
		append(&later, ..evs)
		append(&later, rs_ev(60, kind, `{"lease_id":"l2"}`), rs_grant(70, "l3"))
		_, lv := resumed_pack_json(later[:], domain.Task_Lease{lease_id = "l3", kind = domain.LEASE_KIND_WORK, attempt_no = 3})
		testing.expectf(t, !lv, "after %s the restart is history", kind)
	}
	next := make([dynamic]domain.Task_Event, context.temp_allocator)
	append(&next, ..evs)
	append(&next, rs_grant(70, "l3"))
	_, nv := resumed_pack_json(next[:], domain.Task_Lease{lease_id = "l3", kind = domain.LEASE_KIND_WORK, attempt_no = 3})
	testing.expect(t, !nv, "another lease's later grant is not resumed from it")
	// No block recorded: no interrupted_at, the restart time still is.
	bare := []domain.Task_Event{rs_grant(1, "l1"), rs_ev(40, EV_RECOVERY_RESTARTED, `{"agent_id":"a","target":"agent","sandbox_cause":"crash"}`), rs_grant(48, "l2")}
	b, bok := resumed_pack_json(bare, work2)
	testing.expectf(t, bok && !strings.contains(b, "interrupted_at") && strings.contains(b, "restarted_at"), "bare: %s", b)
}
