package agent

import "core:strings"
import "core:sync"
import "core:testing"

// The drain registry is process-wide; tests that touch it take turns.
hub_run_drain_test_mutex: sync.Mutex

@(test)
test_hub_run_drain_matches_only_the_old_token_until_the_deadline :: proc(t: ^testing.T) {
	sync.mutex_lock(&hub_run_drain_test_mutex)
	defer sync.mutex_unlock(&hub_run_drain_test_mutex)
	hub_run_drain_reset()
	defer hub_run_drain_reset()
	now := i64(1_000_000)
	hub_run_drain_open("inst_a", "ep_1", 3, now)
	run, ok := hub_run_drain_match("inst_a", "hit_inst_a~ep_1", now + 1)
	testing.expect(t, ok && run == 3, "the old run's token matches while draining")
	_, ok = hub_run_drain_match("inst_a", "hit_inst_a~ep_2", now + 1)
	testing.expect(t, !ok, "another token never matches")
	_, ok = hub_run_drain_match("inst_b", "hit_inst_a~ep_1", now + 1)
	testing.expect(t, !ok, "another instance never matches")
	_, ok = hub_run_drain_match("inst_a", "hit_inst_a~ep_1", now + HUB_RUN_DRAIN_MS)
	testing.expect(t, !ok, "refused from the two-minute deadline on")
	testing.expect_value(t, hub_run_drain_count(), 0)

	hub_run_drain_open("inst_a", "ep_1", 3, now)
	hub_run_drain_open("inst_a", "ep_2", 4, now)
	_, ok = hub_run_drain_match("inst_a", "hit_inst_a~ep_1", now + 1)
	testing.expect(t, !ok, "a newer drain replaces the older one")
	hub_run_drain_fence("inst_a")
	_, ok = hub_run_drain_match("inst_a", "hit_inst_a~ep_2", now + 1)
	testing.expect(t, !ok, "a fence ends the drain at once")

	// Nothing to drain without an old epoch or run.
	hub_run_drain_open("inst_a", "", 3, now)
	hub_run_drain_open("inst_a", "ep_1", 0, now)
	testing.expect_value(t, hub_run_drain_count(), 0)
}

@(test)
test_launch_drain_decide_fences_when_the_old_run_cannot_write :: proc(t: ^testing.T) {
	sync.mutex_lock(&hub_run_drain_test_mutex)
	defer sync.mutex_unlock(&hub_run_drain_test_mutex)
	hub_run_drain_reset()
	defer hub_run_drain_reset()
	resume := launch_resume_for(.User_Restart, 2, "claude", "opus")
	// No service: the Bridge's support is unknown, so the old run is fenced.
	out := launch_drain_decide(nil, resume, "inst_a", "ep_1", "br_1", "br_1", true, false, 0)
	testing.expect(t, out.source_fenced, "no drain-capable bridge")
	testing.expect_value(t, hub_run_drain_count(), 0)
	// Reason, liveness, force and bridge all fence before the bridge is asked.
	failover := launch_resume_for(.Provider_Failover, 2, "claude", "opus")
	testing.expect(t, launch_drain_decide(nil, failover, "inst_a", "ep_1", "br_1", "br_1", true, false, 0).source_fenced, "out of quota")
	testing.expect(t, launch_drain_decide(nil, resume, "inst_a", "ep_1", "br_1", "br_1", false, false, 0).source_fenced, "not running")
	testing.expect(t, launch_drain_decide(nil, resume, "inst_a", "ep_1", "br_1", "br_1", true, true, 0).source_fenced, "forced")
	testing.expect(t, launch_drain_decide(nil, resume, "inst_a", "ep_1", "br_1", "br_2", true, false, 0).source_fenced, "another bridge")
	// A fenced decision also closes a drain left open for the instance.
	hub_run_drain_open("inst_a", "ep_0", 1, 0)
	_ = launch_drain_decide(nil, resume, "inst_a", "ep_1", "br_1", "br_2", true, false, 0)
	testing.expect_value(t, hub_run_drain_count(), 0)
	// A launch that continues nothing has no resume block to mark.
	none := launch_drain_decide(nil, {}, "inst_a", "ep_1", "br_1", "br_1", true, false, 0)
	testing.expect_value(t, none.reason, Start_Reason.Unspecified)
}

@(test)
test_launch_payload_marks_a_fenced_source :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	b := strings.builder_make()
	resume := launch_resume_for(.Reconfiguration, 3, "claude", "opus")
	write_launch_resume_json(&b, resume)
	testing.expect(t, !strings.contains(strings.to_string(b), "source_fenced"), "a draining source is not marked")
	resume.source_fenced = true
	strings.builder_reset(&b)
	write_launch_resume_json(&b, resume)
	testing.expect(t, strings.has_suffix(strings.to_string(b), `"previous_model":"opus","source_fenced":true}`), "a fenced source is marked")
	cloned := launch_resume_clone(resume)
	testing.expect(t, cloned.source_fenced, "clone keeps the mark")
}
