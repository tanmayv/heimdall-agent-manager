package taskv2

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"

// Sandboxed agents (M1.9): events an agent writes carry the hub-decided origin,
// and lease switch stays inside the caller's own chain.

origin_last_event :: proc(fx: ^Fixture, task_id, kind: string) -> (domain.Task_Event, bool) {
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, domain.Task_ID(task_id), "u1")
	for i := len(evs) - 1; i >= 0; i -= 1 do if evs[i].kind == kind do return evs[i], true
	return {}, false
}

origin_mark_sandboxed :: proc(t: ^testing.T, fx: ^Fixture, instance_id: string, run_count := 0) {
	err := iface.agent_set_instance_launch_mode(&fx.agents, "u1", instance_id, domain.EXECUTION_MODE_SANDBOX, run_count, platform.clock_now(&fx.clock))
	testing.expectf(t, err.code == .None, "launch mode recorded: %s", err.message)
}

@(test)
test_submit_event_origin_sandbox_vs_host :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "origin_submit")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_origin_submit")
	_ = publish_task(t, fx, chain, "task_host", brief = `{"goal":"g","assignee":"agt_c"}`, priority = .P1)
	_ = publish_task(t, fx, chain, "task_sbx", brief = `{"goal":"g","assignee":"agt_c"}`, priority = .P2)
	auth := inst_auth("inst_coord")

	res, nok, _ := lease_next(&fx.svc, auth, Lease_Next_Input{})
	if !testing.expect(t, nok && res.status == "granted" && res.task.task_id == "task_host", "pulled the host task") do return
	_, sok, serr := lease_submit(&fx.svc, auth, Submit_Input{summary = "host done", vcs_json = GREEN_VCS})
	if !testing.expect(t, sok, fmt.tprintf("host submit: %s", serr.message)) do return
	host_ev, host_found := origin_last_event(fx, "task_host", EV_SUBMITTED)
	testing.expect(t, host_found, "host submitted event")
	testing.expect_value(t, host_ev.content_origin, domain.CONTENT_ORIGIN_HOST)

	// The same instance's current generation is now recorded as sandboxed.
	origin_mark_sandboxed(t, fx, "inst_coord")
	res2, nok2, _ := lease_next(&fx.svc, auth, Lease_Next_Input{})
	if !testing.expect(t, nok2 && res2.status == "granted" && res2.task.task_id == "task_sbx", "pulled the second task") do return
	_, sok2, serr2 := lease_submit(&fx.svc, auth, Submit_Input{summary = "sandbox done", vcs_json = GREEN_VCS})
	if !testing.expect(t, sok2, fmt.tprintf("sandbox submit: %s", serr2.message)) do return
	sbx_ev, sbx_found := origin_last_event(fx, "task_sbx", EV_SUBMITTED)
	testing.expect(t, sbx_found, "sandbox submitted event")
	testing.expect_value(t, sbx_ev.content_origin, domain.CONTENT_ORIGIN_SANDBOX)
	// Hub-written events stay host even on the sandboxed instance's task.
	created, created_found := origin_last_event(fx, "task_sbx", EV_CREATED)
	testing.expect(t, created_found, "created event")
	testing.expect_value(t, created.content_origin, domain.CONTENT_ORIGIN_HOST)
}

// A launch-mode row for an older generation reads as host (fail safe).
@(test)
test_event_origin_stale_generation_is_host :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "origin_stale")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_origin_stale")
	_ = publish_task(t, fx, chain, "task_stale", brief = `{"goal":"g","assignee":"agt_c"}`)
	origin_mark_sandboxed(t, fx, "inst_coord", run_count = 7)
	auth := inst_auth("inst_coord")
	res, nok, _ := lease_next(&fx.svc, auth, Lease_Next_Input{})
	if !testing.expect(t, nok && res.status == "granted", "pulled") do return
	_, sok, serr := lease_submit(&fx.svc, auth, Submit_Input{summary = "done", vcs_json = GREEN_VCS})
	if !testing.expect(t, sok, fmt.tprintf("submit: %s", serr.message)) do return
	ev, found := origin_last_event(fx, "task_stale", EV_SUBMITTED)
	testing.expect(t, found, "submitted event")
	testing.expect_value(t, ev.content_origin, domain.CONTENT_ORIGIN_HOST)
}

// lease.switch only grants a task of the caller's own chain, so a sandboxed
// caller cannot switch into another chain; its current lease is kept.
@(test)
test_sandboxed_lease_switch_to_other_chain_refused :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "origin_switch")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_switch_own")
	other := seed_chain(t, fx, "chain_switch_other", true)
	_ = publish_task(t, fx, chain, "task_own", brief = `{"goal":"g","assignee":"agt_c"}`)
	_ = publish_task(t, fx, other, "task_foreign", brief = `{"goal":"g","assignee":"agt_c"}`)
	auth := inst_auth("inst_coord")
	res, nok, _ := lease_next(&fx.svc, auth, Lease_Next_Input{})
	if !testing.expect(t, nok && res.status == "granted" && res.task.task_id == "task_own", "pulled own task") do return
	origin_mark_sandboxed(t, fx, "inst_coord")
	_, sok, serr := lease_switch(&fx.svc, auth, Switch_Input{task_id = "task_foreign", summary = "try other chain"})
	testing.expectf(t, !sok && serr.code == .Not_Found, "cross-chain switch refused, got %v %v %s", sok, serr.code, serr.message)
	still, held := lease_of(fx, "inst_coord")
	testing.expect(t, held && still.lease_id == res.lease.lease_id, "the current lease is kept")
	_, foreign_held := lease_of_task(fx, "task_foreign")
	testing.expect(t, !foreign_held, "no lease on the other chain's task")
}

@(private = "file")
lease_of_task :: proc(fx: ^Fixture, task_id: string) -> (domain.Task_Lease, bool) {
	leases, _ := iface.taskchain_list_leases_by_task(&fx.repo, domain.Task_ID(task_id))
	for l in leases do if l.kind == domain.LEASE_KIND_WORK do return l, true
	return {}, false
}

// Review finding (major): events written through append_event directly by an
// agent actor (attempt start, heartbeat note, comment audit) carry the same
// hub-decided origin as record_event's.
@(test)
test_direct_agent_events_origin_sandbox :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "origin_direct")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_origin_direct")
	_ = publish_task(t, fx, chain, "task_direct", brief = `{"goal":"g","assignee":"agt_c"}`, priority = .P1)
	origin_mark_sandboxed(t, fx, "inst_coord")
	auth := inst_auth("inst_coord")
	res, nok, _ := lease_next(&fx.svc, auth, Lease_Next_Input{})
	if !testing.expect(t, nok && res.status == "granted", "granted") do return
	_, hok, herr := lease_heartbeat(&fx.svc, auth, Lease_Heartbeat_Input{lease_id = res.lease.lease_id, note = "box progress"})
	testing.expectf(t, hok, "heartbeat: %s", herr.message)
	task, _, _ := iface.taskchain_get_task(&fx.repo, "task_direct")
	cerr := task_comment(&fx.svc, task, Actor{kind = ACTOR_AGENT, id = "inst_coord"}, "cmt_1")
	testing.expectf(t, cerr.code == .None, "comment event: %s", cerr.message)
	_ = task_comment(&fx.svc, task, hub_actor(), "cmt_2")
	for kind in ([]string{EV_ATTEMPT_STARTED, EV_HEARTBEAT}) {
		ev, found := origin_last_event(fx, "task_direct", kind)
		testing.expectf(t, found, "%s event", kind)
		testing.expectf(t, ev.content_origin == domain.CONTENT_ORIGIN_SANDBOX, "%s is sandbox (%q)", kind, ev.content_origin)
	}
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, "task_direct", "u1")
	agent_comment, hub_comment := "", "?"
	for ev in evs do if ev.kind == EV_COMMENT {
		if ev.actor_kind == ACTOR_AGENT do agent_comment = ev.content_origin
		else do hub_comment = ev.content_origin
	}
	testing.expect_value(t, agent_comment, domain.CONTENT_ORIGIN_SANDBOX)
	testing.expect_value(t, hub_comment, domain.CONTENT_ORIGIN_HOST)
}

// Guard for future code: every append_event call in this package either writes
// as the hub or passes an origin, so a new agent event cannot silently be host.
@(test)
test_append_event_callers_pass_origin :: proc(t: ^testing.T) {
	dir := "src/hub/service/taskv2"
	handle, err := os.open(dir)
	if !testing.expectf(t, err == nil, "open %s (run from the repo root)", dir) do return
	defer os.close(handle)
	entries, _ := os.read_dir(handle, -1, context.temp_allocator)
	missing := 0
	for e in entries {
		if !strings.has_suffix(e.name, ".odin") || strings.has_suffix(e.name, "_test.odin") do continue
		data, _ := os.read_entire_file(e.fullpath, context.temp_allocator)
		src := string(data)
		for {
			i := strings.index(src, "append_event(")
			if i < 0 do break
			prev := src[max(0, i - 1):i]
			src = src[i + len("append_event("):]
			if prev == "_" || prev == "." || (len(prev) == 1 && prev[0] >= 'a' && prev[0] <= 'z') do continue
			// Arguments up to the matching close paren.
			depth, commas, j := 1, 0, 0
			for ; j < len(src) && depth > 0; j += 1 {
				switch src[j] {
				case '(', '{', '[': depth += 1
				case ')', '}', ']': depth -= 1
				case ',': if depth == 1 do commas += 1
				}
			}
			args := src[:j]
			if commas >= 6 || strings.contains(args, "hub_actor()") do continue
			missing += 1
			testing.expectf(t, false, "%s: append_event(%.80s...) has a non-hub actor and no origin", e.name, args)
		}
	}
	testing.expect_value(t, missing, 0)
}
