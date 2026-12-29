package app

// C7b (plan docs/plans/c7-mcp-remote-increments.md rev 2 §3.2-§3.3): the real
// mcp_bridge_transform routes a device job to the owner's own bridge first and to the
// remote bridge last, tries one candidate, starts a sleeping remote bridge on demand
// without waiting, and gives a fixed hint when nothing can serve the job. Only the
// send-and-wait step is replaced (mcp_bridge_dispatch_hook) to record the choice.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import platform "odin_test:hub/platform"
import bridge_service "odin_test:hub/service/bridge"
import project "odin_test:hub/service/project"
import rb "odin_test:hub/service/remote_bridge"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

@(private = "file")
ROUTE_OWNER :: "usr_route"
@(private = "file")
KEY_L :: "04c3aff4d1055303dcc6b8910adc29b50a1980ad204cf9ef237027eaa6388a1aae40b2c948e711469eb35acffd04d185d7aa5f6d3b4ec1ccf59cdc83424df1ed8a"
@(private = "file")
KEY_R :: "0463854e30b4a82efff37a75264474262abebd420276d83920ac9b1dce39ee4e77c7e127edf6bdd9021f37af716006bfffcd438b1ccbe2df58371c777bf73dc1c0"

@(private = "file")
Route_Env :: struct {
	g:       ^App_Graph,
	kicks:   int,
	devices: [2]vault.Directory_Device_Item,
}

// The dispatch hook and the recorded choice are package-level, and Odin runs a
// package's tests on several threads: every test here holds this lock from route_env
// to route_env_destroy.
@(private = "file")
route_test_mu: sync.Mutex
@(private = "file")
route_dispatched: string
@(private = "file")
route_dispatches: int
@(private = "file")
route_device: string
@(private = "file")
route_generation: int

@(private = "file")
route_env :: proc(t: ^testing.T) -> ^Route_Env {
	sync.mutex_lock(&route_test_mu)
	e := new(Route_Env)
	e.g = new(App_Graph)
	g := e.g
	db, opened, _ := sqlite.open(":memory:")
	testing.expect(t, opened)
	g.db = db
	mig, _ := sqlite.run_migrations(&g.db)
	testing.expect(t, mig)
	_ = sqlite.exec(&g.db, "DROP TRIGGER IF EXISTS remote_bridges_transition_guard;")
	g.clock = platform.real_clock()
	g.repos.bridges = sqlite.new_bridge_repository(&g.sqlite_bridges, &g.db)
	g.bridges = bridge_service.new_bridge_service(&g.repos.bridges, &g.clock, &g.ids)
	g.remote_bridge_repo = sqlite.new_remote_bridge_repository(&g.sqlite_remote_bridge, &g.db)
	g.remote_bridges = rb.new_service(&g.remote_bridge_repo, &g.clock)
	g.remote_worker = rb.new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	rb.with_start_spawn(&g.remote_bridges, proc(ctx: rawptr, job: ^rb.Start_Job) {(^Route_Env)(ctx).kicks += 1}, e)
	dl, _ := vault.device_id_from_sign_pub(KEY_L, context.temp_allocator)
	dr, _ := vault.device_id_from_sign_pub(KEY_R, context.temp_allocator)
	e.devices = {{id = dl, kind = "bridge", approved = true}, {id = dr, kind = "remote_bridge", approved = true}}
	route_dispatched, route_dispatches = "", 0
	mcp_bridge_dispatch_hook = proc(g: ^App_Graph, job: vault.Control_Job, b: domain.Bridge, device: string, generation: int) -> (string, bool, bool) {
		route_dispatches += 1
		route_dispatched = strings.clone(b.bridge_id, context.temp_allocator)
		route_device, route_generation = strings.clone(device, context.temp_allocator), generation
		return "result", true, false
	}
	return e
}

@(private = "file")
route_env_destroy :: proc(e: ^Route_Env) {
	mcp_bridge_dispatch_hook = nil
	rb.start_state_destroy(&e.g.remote_bridges)
	rb.worker_client_destroy(&e.g.remote_worker)
	project.bridge_runtime_registry_destroy(&e.g.bridge_runtime_registry)
	sqlite.close(&e.g.db)
	free(e.g)
	free(e)
	sync.mutex_unlock(&route_test_mu)
}

// route_bridge saves a bridge row; live gives it a runtime connection and identity.
@(private = "file")
route_bridge :: proc(e: ^Route_Env, id, key: string, online, live: bool, feature := true, recall := false) {
	now := platform.clock_now(&e.g.clock)
	caps := `{"features":["mcp_transform_v1"]}` if feature else `{"features":[]}`
	if recall do caps = `{"features":["mcp_transform_v1","mcp_recall_v1"]}`
	_, _, _ = iface.bridge_save_bridge(&e.g.repos.bridges, domain.Bridge{bridge_id = id, owner_user_id = ROUTE_OWNER, label = id, status = .Online if online else .Offline, capabilities_json = caps, created_at = now, updated_at = now})
	if live {
		_, _, _ = project.bridge_runtime_registry_accept_live(&e.g.bridge_runtime_registry, id, false, "", ROUTE_OWNER)
		project.bridge_runtime_registry_set_unseal_identity(&e.g.bridge_runtime_registry, id, {identity_public_key = key})
	}
}

@(private = "file")
route_remote :: proc(e: ^Route_Env, bridge_id, state: string, last_error := "") {
	now := platform.clock_now(&e.g.clock)
	_ = sqlite.exec(&e.g.db, fmt.tprintf("INSERT INTO remote_bridges (owner_user_id, bridge_id, state, last_error, last_reason, created_at, updated_at) VALUES ('%s', '%s', '%s', '%s', 't', '%s', '%s') ON CONFLICT(owner_user_id) DO UPDATE SET bridge_id = excluded.bridge_id, state = excluded.state, last_error = excluded.last_error, updated_at = excluded.updated_at;", ROUTE_OWNER, bridge_id, state, last_error, now, now))
}

@(private = "file")
route_job :: proc(e: ^Route_Env) -> vault.Control_Job {
	return vault.Control_Job{owner = ROUTE_OWNER, request_id = "req_route", generation = "g1", directory = {devices = e.devices[:]}}
}

@(private = "file")
route :: proc(e: ^Route_Env) -> (string, bool, string) {
	return mcp_bridge_transform(e.g, route_job(e), nil)
}

@(test)
test_c7b_own_bridge_online_is_used_even_if_the_remote_is_connected :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_bridge(e, "brg_r", KEY_R, true, true)
	route_remote(e, "brg_r", "connected")
	// list_bridges orders by updated_at (newest first): make the remote bridge list first,
	// so only the local-first rule picks the own bridge.
	_ = sqlite.exec(&e.g.db, "UPDATE bridges SET updated_at = '2099-01-01T00:00:00Z' WHERE bridge_id = 'brg_r';")
	result, ok, hint := route(e)
	testing.expect(t, ok && result == "result" && hint == "", hint)
	testing.expect_value(t, route_dispatched, "brg_l")
	testing.expect_value(t, route_dispatches, 1)
}

@(test)
test_c7b_own_offline_remote_eligible_uses_the_remote :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_l", KEY_L, false, false)
	route_bridge(e, "brg_r", KEY_R, true, true)
	route_remote(e, "brg_r", "connected")
	_, ok, _ := route(e)
	testing.expect(t, ok, "served")
	testing.expect_value(t, route_dispatched, "brg_r")
	testing.expect_value(t, e.kicks, 0)
}

@(test)
test_c7b_remote_sleeping_is_started_once_and_the_transform_does_not_wait :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "sleeping")
	_, ok, hint := route(e)
	testing.expect(t, !ok && hint == MCP_HINT_STARTING, hint)
	testing.expect_value(t, e.kicks, 1)
	testing.expect_value(t, route_dispatches, 0)
	// A second job while it starts: the same hint, no second kick.
	_, ok, hint = route(e)
	testing.expect(t, !ok && hint == MCP_HINT_STARTING, hint)
	testing.expect_value(t, e.kicks, 1)
	// Once it connects and is eligible, the next job goes to it.
	route_bridge(e, "brg_r", KEY_R, true, true)
	route_remote(e, "brg_r", "connected")
	_, ok, _ = route(e)
	testing.expect(t, ok && route_dispatched == "brg_r", "dispatched after it connected")
}

@(test)
test_c7b_remote_connected_but_not_eligible_gives_not_ready :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_r", KEY_R, true, true, feature = false)
	route_remote(e, "brg_r", "connected")
	_, ok, hint := route(e)
	testing.expect(t, !ok && hint == MCP_HINT_NOT_READY, hint)
	testing.expect_value(t, route_dispatches, 0)
}

@(test)
test_c7b_off_reenroll_not_configured_draining_start_failed_give_their_fixed_phrase :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_r", KEY_R, false, false)
	cases := []struct{state, last_error, want: string}{
		{"disabled", "", MCP_HINT_OFF},
		{"needs_reenroll", "", MCP_HINT_REENROLL},
		{"draining", "", MCP_HINT_DRAINING},
		{"sleeping", "unavailable", MCP_HINT_START_FAILED}, // a failure inside the 60 s backoff
	}
	for c in cases {
		route_remote(e, "brg_r", c.state, c.last_error)
		_, ok, hint := route(e)
		testing.expectf(t, !ok && hint == c.want, "%s: %s", c.state, hint)
	}
	testing.expect_value(t, e.kicks, 0)
	// No Worker configured on this hub.
	rb.worker_client_destroy(&e.g.remote_worker)
	e.g.remote_worker = rb.new_worker_client("", "")
	route_remote(e, "brg_r", "sleeping")
	_, _, hint := route(e)
	testing.expect_value(t, hint, MCP_HINT_NOT_CONFIGURED)
	// No phrase mentions pairing or internal text.
	for h in ([]string{MCP_HINT_STARTING, MCP_HINT_NOT_READY, MCP_HINT_DRAINING, MCP_HINT_OFF, MCP_HINT_REENROLL, MCP_HINT_NOT_CONFIGURED, MCP_HINT_START_FAILED}) {
		testing.expectf(t, !strings.contains(strings.to_lower(h, context.temp_allocator), "pair") && !strings.contains(h, "unavailable") && !strings.contains(h, "error"), "phrase %q", h)
	}
}

@(test)
test_c7b_no_remote_and_no_local_gives_no_hint :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	result, ok, hint := route(e)
	testing.expect(t, !ok && result == "" && hint == "", hint)
	// A local bridge that is offline, and no remote record: still no hint.
	route_bridge(e, "brg_l", KEY_L, false, false)
	_, ok, hint = route(e)
	testing.expect(t, !ok && hint == "", hint)
	testing.expect_value(t, e.kicks, 0)
}

@(test)
test_c7b_one_candidate_only_and_unapproved_bridges_are_skipped :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_bridge(e, "brg_r", KEY_R, true, true)
	route_remote(e, "brg_r", "connected")
	// The local bridge is not approved in the job's directory: the remote one is tried.
	e.devices[0].approved = false
	_, ok, _ := route(e)
	testing.expect(t, ok && route_dispatched == "brg_r", route_dispatched)
	// A failed dispatch is not retried on another bridge with the same job: the caller
	// gets the cloud bridge's hint and sends it a FRESH job (REQ-NMU-4, below).
	e.devices[0].approved = true
	route_dispatches = 0
	mcp_bridge_dispatch_hook = proc(g: ^App_Graph, job: vault.Control_Job, b: domain.Bridge, device: string, generation: int) -> (string, bool, bool) {
		route_dispatches += 1
		return "", false, false
	}
	_, served, hint := route(e)
	testing.expect(t, !served && hint == MCP_HINT_NOT_READY && route_dispatches == 1, "one candidate per job")
}

// The REAL dispatch sends only to the device and connection generation the directory
// check verified: after a reconnect with another identity (re-enrolment attaching to
// the same bridge_id) the job is not sent.
@(test)
test_c7b_dispatch_refuses_a_bridge_whose_identity_changed_after_the_check :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	_, ok, _ := route(e)
	if !testing.expect(t, ok && route_device == e.devices[0].id && route_generation > 0, "the check verified brg_l's device") do return
	verified_device, verified_generation := route_device, route_generation
	// The bridge reconnects with another identity: a new connection generation.
	_, _, _ = project.bridge_runtime_registry_accept_live(&e.g.bridge_runtime_registry, "brg_l", false, "", ROUTE_OWNER)
	project.bridge_runtime_registry_set_unseal_identity(&e.g.bridge_runtime_registry, "brg_l", {identity_public_key = KEY_R})
	row, _, _ := iface.bridge_get_bridge(&e.g.repos.bridges, "brg_l")
	defer domain.bridge_destroy(&row)
	result, sent, _ := mcp_bridge_dispatch(e.g, route_job(e), row, verified_device, verified_generation)
	testing.expect(t, !sent && result == "", "not sent to the unchecked identity")
	_, taken := mcp.worker_result(&e.g.mcp_control_handlers.workers, "req_route", "g1")
	testing.expect(t, !taken, "nothing assigned or answered")
}

// A bridge of kind remote that the record no longer names (an older remote bridge
// after a re-enrolment) is ordered with the remote one, after the own bridges.
@(test)
test_c7b_a_remote_kind_bridge_the_record_does_not_name_is_ordered_after_local :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_bridge(e, "brg_old", KEY_R, true, true)
	route_remote(e, "brg_new", "sleeping") // the record names another (new) remote bridge
	_ = sqlite.exec(&e.g.db, "UPDATE bridges SET kind = 'remote', updated_at = '2099-01-01T00:00:00Z' WHERE bridge_id = 'brg_old';")
	_, ok, _ := route(e)
	testing.expect(t, ok && route_dispatched == "brg_l", route_dispatched)
}

// P-cloud4 M0 (REQ-CLD-20): mcp_bridge_wait is the device job's wake probe. It never
// dispatches, never kicks a start and never clears a hold.
@(private = "file")
wait_probe :: proc(e: ^Route_Env) -> (bool, bool, string) {
	return mcp_bridge_wait(e.g, route_job(e), nil)
}

@(test)
test_m0_wait_probe_is_waiting_while_the_remote_starts_and_ready_once_eligible :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "starting")
	ready, waiting, hint := wait_probe(e)
	testing.expect(t, !ready && waiting && hint == MCP_HINT_STARTING, hint)
	// Connected but not yet advertising the transform: still worth waiting for.
	route_bridge(e, "brg_r", KEY_R, true, true, feature = false)
	route_remote(e, "brg_r", "connected")
	ready, waiting, hint = wait_probe(e)
	testing.expect(t, !ready && waiting && hint == MCP_HINT_NOT_READY, hint)
	route_bridge(e, "brg_r", KEY_R, true, true)
	ready, waiting, hint = wait_probe(e)
	testing.expect(t, ready && !waiting && hint == "", hint)
	testing.expect_value(t, route_dispatches, 0)
	testing.expect_value(t, e.kicks, 0)
}

@(test)
test_m0_wait_probe_has_no_side_effect_on_a_sleeping_record :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "sleeping")
	_, waiting, _ := wait_probe(e)
	testing.expect(t, waiting, "a sleeping record that would be started reads as starting")
	rec, found, _ := iface.remote_bridge_get(e.g.remote_bridges.repo, domain.User_ID(ROUTE_OWNER))
	testing.expect(t, found && rec.state == .Sleeping, "no transition")
	testing.expect_value(t, e.kicks, 0)
}

@(test)
test_m0_wait_probe_stops_on_off_failure_and_a_hold_and_never_starts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_r", KEY_R, false, false)
	cases := []struct{state, last_error, want: string}{
		{"disabled", "", MCP_HINT_OFF},
		{"needs_reenroll", "", MCP_HINT_REENROLL},
		{"draining", "", MCP_HINT_DRAINING},
		{"sleeping", "unavailable", MCP_HINT_START_FAILED},
	}
	for c in cases {
		route_remote(e, "brg_r", c.state, c.last_error)
		ready, waiting, hint := wait_probe(e)
		testing.expectf(t, !ready && !waiting && hint == c.want, "%s: %s", c.state, hint)
	}
	// A user_stop hold (admission refusal): no waiting, the fixed phrase, no start.
	route_remote(e, "brg_r", "sleeping")
	rb.with_admission_check(&e.g.remote_bridges, proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {
		return {ok = false, reason = rb.ADMISSION_USER_STOP}
	}, nil)
	ready, waiting, hint := wait_probe(e)
	testing.expect(t, !ready && !waiting && hint == MCP_HINT_REFUSED, hint)
	_, ok, thint := route(e)
	testing.expect(t, !ok && thint == MCP_HINT_REFUSED, thint)
	testing.expect_value(t, e.kicks, 0)
	rec, _, _ := iface.remote_bridge_get(e.g.remote_bridges.repo, domain.User_ID(ROUTE_OWNER))
	testing.expect(t, rec.state == .Sleeping, "the hold is not cleared and nothing starts")
}

@(test)
test_m0_wait_probe_with_no_remote_record_does_not_wait :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_l", KEY_L, false, false)
	ready, waiting, hint := wait_probe(e)
	testing.expect(t, !ready && !waiting && hint == "", hint)
}

// Hobbyist gate: a free owner's sleeping cloud bridge is not started by MCP routing,
// and the hint names the plan (the generic refusal phrase otherwise).
@(test)
test_c7b_free_plan_is_refused_with_the_plan_hint_and_no_start :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "sleeping")
	free_lookup :: proc(ctx: rawptr, user_id: string) -> (domain.User_Entitlements, domain.Domain_Error) {
		ents := domain.unlimited_entitlements()
		ents.cloud_bridge_enabled = false
		return ents, {}
	}
	e.g.remote_bridges.entitlements = {lookup = free_lookup}
	_, ok, hint := route(e)
	testing.expect(t, !ok)
	testing.expect_value(t, hint, MCP_HINT_PLAN_REQUIRED)
	testing.expect_value(t, e.kicks, 0)
	testing.expect(t, strings.contains(MCP_HINT_PLAN_REQUIRED, "Hobbyist"))
	testing.expect_value(t, mcp_bridge_hint(.Refused, "limit_reached"), MCP_HINT_REFUSED)
}

// A recall job passes over a bridge that cannot search, so a newer one answers.
@(test)
test_mcp_recall_job_goes_to_a_bridge_that_can_search :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_remote(e, "brg_r", "connected")
	job := route_job(e)
	job.operation = vault.CONTROL_RECALL_OPERATION
	_, ok, _ := mcp_bridge_transform(e.g, job, nil)
	testing.expect(t, !ok && route_dispatches == 0, "an old bridge is not asked")
	route_bridge(e, "brg_r", KEY_R, true, true, recall = true)
	_, ok, _ = mcp_bridge_transform(e.g, job, nil)
	testing.expect(t, ok && route_dispatched == "brg_r", route_dispatched)
	_, ok, _ = route(e)
	testing.expect(t, ok && route_dispatched == "brg_l", "other jobs still go to the own bridge first")
}

// REQ-NMU-4 (incident U2): a REAL failure of the owner's own bridge falls through to
// the cloud bridge. The failed job is never re-sent; the caller's FRESH job skips the
// bridges this request already tried, so it reaches the cloud bridge, local first
// otherwise. The hook below fails brg_l and answers on any other bridge.
@(private = "file")
route_local_sends: int
@(private = "file")
route_remote_sends: int
@(private = "file")
route_local_handover: bool

@(private = "file")
route_fail_local :: proc(e: ^Route_Env) {
	route_local_sends, route_remote_sends, route_local_handover = 0, 0, false
	mcp_bridge_dispatch_hook = proc(g: ^App_Graph, job: vault.Control_Job, b: domain.Bridge, device: string, generation: int) -> (string, bool, bool) {
		route_dispatches += 1
		route_dispatched = strings.clone(b.bridge_id, context.temp_allocator)
		route_device, route_generation = strings.clone(device, context.temp_allocator), generation
		if b.bridge_id == "brg_l" {route_local_sends += 1; return "", false, route_local_handover}
		route_remote_sends += 1
		return strings.clone(job.request_id, context.temp_allocator), true, false
	}
}

@(private = "file")
route_job_id :: proc(e: ^Route_Env, id: string, recall := false) -> vault.Control_Job {
	job := route_job(e)
	job.request_id, job.generation = id, strings.concatenate({id, "_g"}, context.temp_allocator)
	if recall do job.operation = vault.CONTROL_RECALL_OPERATION
	return job
}

@(test)
test_nmu4_own_bridge_fails_and_remote_sleeping_starts_the_remote_once_then_a_fresh_job_goes_to_it :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_fail_local(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "sleeping")
	r: mcp.Bridge_Route
	first := route_job_id(e, "req_first")
	_, ok, hint := mcp_bridge_transform(e.g, first, &r)
	testing.expect(t, !ok && hint == MCP_HINT_STARTING, hint)
	testing.expect_value(t, e.kicks, 1)
	testing.expect_value(t, route_local_sends, 1)
	testing.expect(t, r.kind == .Local && r.reason == .Failed && r.start == "starting" && mcp.bridge_route_tried(&r, "brg_l"), mcp.bridge_route_line(&r))
	rec, _, _ := iface.remote_bridge_get(e.g.remote_bridges.repo, domain.User_ID(ROUTE_OWNER))
	testing.expect(t, rec.state == .Starting, "sleeping -> starting once")
	// While it starts: worth waiting, no new kick, the failed own bridge is not asked again.
	ready, waiting, whint := mcp_bridge_wait(e.g, first, &r)
	testing.expect(t, !ready && waiting && whint == MCP_HINT_STARTING, whint)
	_, ok, hint = mcp_bridge_transform(e.g, route_job_id(e, "req_early"), &r)
	testing.expect(t, !ok && hint == MCP_HINT_STARTING && route_local_sends == 1 && e.kicks == 1, hint)
	// It connects: the probe is ready and the FRESH job goes to the cloud bridge's
	// verified device (only that device's signed reply can complete the job).
	route_bridge(e, "brg_r", KEY_R, true, true)
	route_remote(e, "brg_r", "connected")
	ready, _, _ = mcp_bridge_wait(e.g, first, &r)
	testing.expect(t, ready, "ready once the cloud bridge is eligible")
	result, served, _ := mcp_bridge_transform(e.g, route_job_id(e, "req_fresh"), &r)
	testing.expect(t, served && result == "req_fresh", "the fresh job, not the spent one, is answered")
	testing.expect_value(t, route_dispatched, "brg_r")
	testing.expect_value(t, route_device, e.devices[1].id)
	testing.expect(t, route_local_sends == 1 && route_remote_sends == 1 && e.kicks == 1, "one send per bridge, one start")
	testing.expect(t, r.kind == .Remote && r.reason == .Answered && r.n_tried == 2, mcp.bridge_route_line(&r))
	// The route line has fixed words, the bridge id and counts only.
	testing.expect_value(t, mcp.bridge_route_line(&r), "mcp device_job route=remote reason=answered start=starting bridge=brg_r tried=2")
}

@(test)
test_nmu4_own_bridge_fails_and_remote_eligible_is_ready_for_a_fresh_job :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := route_env(t); defer route_env_destroy(e)
	route_fail_local(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_bridge(e, "brg_r", KEY_R, true, true)
	route_remote(e, "brg_r", "connected")
	r: mcp.Bridge_Route
	_, ok, hint := mcp_bridge_transform(e.g, route_job_id(e, "req_first"), &r)
	testing.expect(t, !ok && hint != "" && route_remote_sends == 0, "the failed job itself is not re-sent to the cloud bridge")
	testing.expect_value(t, e.kicks, 0)
	ready, _, _ := mcp_bridge_wait(e.g, route_job_id(e, "req_first"), &r)
	testing.expect(t, ready, "the connected cloud bridge is ready for a fresh job")
	result, served, _ := mcp_bridge_transform(e.g, route_job_id(e, "req_fresh"), &r)
	testing.expect(t, served && result == "req_fresh" && route_dispatched == "brg_r", route_dispatched)
	// If the cloud bridge then fails too, neither is asked again and waiting stops.
	r2: mcp.Bridge_Route
	_ = mcp.bridge_route_add(&r2, "brg_l"); _ = mcp.bridge_route_add(&r2, "brg_r")
	again, waiting, _ := mcp_bridge_wait(e.g, route_job_id(e, "req_x"), &r2)
	testing.expect(t, !again && !waiting, "every bridge tried: stop waiting")
}

@(test)
test_nmu4_own_bridge_fails_and_no_remote_is_unchanged :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := route_env(t); defer route_env_destroy(e)
	route_fail_local(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	r: mcp.Bridge_Route
	result, ok, hint := mcp_bridge_transform(e.g, route_job_id(e, "req_first"), &r)
	testing.expect(t, !ok && result == "" && hint == "", hint)
	testing.expect(t, route_local_sends == 1 && e.kicks == 0, "one send, no start")
	ready, waiting, whint := mcp_bridge_wait(e.g, route_job_id(e, "req_first"), &r)
	testing.expect(t, !ready && !waiting && whint == "", "nothing to wait for")
	testing.expect_value(t, mcp.bridge_route_line(&r), "mcp device_job route=local reason=failed start=- bridge=brg_l tried=1")
}

@(test)
test_nmu4_own_bridge_answers_and_the_remote_is_never_asked :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "sleeping")
	r: mcp.Bridge_Route
	_, ok, hint := mcp_bridge_transform(e.g, route_job_id(e, "req_first"), &r)
	testing.expect(t, ok && hint == "" && route_dispatched == "brg_l" && route_dispatches == 1, hint)
	testing.expect_value(t, e.kicks, 0)
	testing.expect(t, r.kind == .Local && r.reason == .Answered, mcp.bridge_route_line(&r))
	rec, _, _ := iface.remote_bridge_get(e.g.remote_bridges.repo, domain.User_ID(ROUTE_OWNER))
	testing.expect(t, rec.state == .Sleeping, "no start")
}

// A slow own bridge that hands the job to an unlocked browser has not failed: no
// cloud start, no hint (the browser may still answer the same job).
@(test)
test_nmu4_a_hand_over_to_a_browser_does_not_fall_through :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := route_env(t); defer route_env_destroy(e)
	route_fail_local(e)
	route_local_handover = true
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "sleeping")
	r: mcp.Bridge_Route
	_, ok, hint := mcp_bridge_transform(e.g, route_job_id(e, "req_first"), &r)
	testing.expect(t, !ok && hint == "" && e.kicks == 0, hint)
	testing.expect(t, r.reason == .Handed_Over, mcp.bridge_route_line(&r))
}

// A user_stop hold: the own bridge failed, but the cloud bridge is refused, not woken,
// and a connected one gets no fresh job either.
@(test)
test_nmu4_own_bridge_fails_and_a_user_stopped_remote_is_refused_and_not_woken :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := route_env(t); defer route_env_destroy(e)
	route_fail_local(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "sleeping")
	rb.with_admission_check(&e.g.remote_bridges, proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {
		return {ok = false, reason = rb.ADMISSION_USER_STOP}
	}, nil)
	r: mcp.Bridge_Route
	_, ok, hint := mcp_bridge_transform(e.g, route_job_id(e, "req_first"), &r)
	testing.expect(t, !ok && hint == MCP_HINT_REFUSED, hint)
	testing.expect_value(t, e.kicks, 0)
	testing.expect_value(t, r.start, "refused")
	ready, waiting, whint := mcp_bridge_wait(e.g, route_job_id(e, "req_first"), &r)
	testing.expect(t, !ready && !waiting && whint == MCP_HINT_REFUSED, whint)
	rec, _, _ := iface.remote_bridge_get(e.g.remote_bridges.repo, domain.User_ID(ROUTE_OWNER))
	testing.expect(t, rec.state == .Sleeping, "nothing woke")
	// Connected and otherwise eligible, still held: no fresh job reaches it.
	route_bridge(e, "brg_r", KEY_R, true, true)
	route_remote(e, "brg_r", "connected")
	ready, _, _ = mcp_bridge_wait(e.g, route_job_id(e, "req_first"), &r)
	testing.expect(t, !ready, "a held cloud bridge is not eligible for new work")
	_, ok, hint = mcp_bridge_transform(e.g, route_job_id(e, "req_fresh"), &r)
	testing.expect(t, !ok && hint == MCP_HINT_REFUSED && route_remote_sends == 0, hint)
}

// A connected cloud bridge without the job's feature (v0.5.170 has no recall): the
// outdated hint at once, not a 24 s wait.
@(test)
test_nmu4_remote_connected_without_the_recall_feature_is_outdated_and_not_waited_for :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_r", KEY_R, true, true) // mcp_transform_v1 only
	route_remote(e, "brg_r", "connected")
	r: mcp.Bridge_Route
	recall := route_job_id(e, "req_recall", recall = true)
	_, ok, hint := mcp_bridge_transform(e.g, recall, &r)
	testing.expect(t, !ok && hint == MCP_HINT_OUTDATED && route_dispatches == 0, hint)
	testing.expect(t, r.reason == .Outdated, mcp.bridge_route_line(&r))
	ready, waiting, whint := mcp_bridge_wait(e.g, recall, &r)
	testing.expect(t, !ready && !waiting && whint == MCP_HINT_OUTDATED, whint)
	// The own bridge can search but fails: the fall-through also says outdated at once.
	route_fail_local(e)
	route_bridge(e, "brg_l", KEY_L, true, true, recall = true)
	r2: mcp.Bridge_Route
	_, ok, hint = mcp_bridge_transform(e.g, route_job_id(e, "req_recall2", recall = true), &r2)
	testing.expect(t, !ok && hint == MCP_HINT_OUTDATED && route_local_sends == 1 && e.kicks == 0, hint)
	// A bridge that has not reported features yet is still worth waiting for (M0).
	route_bridge(e, "brg_r", KEY_R, true, true, feature = false)
	_, waiting, whint = mcp_bridge_wait(e.g, recall, &r2) // brg_l already tried
	testing.expect(t, waiting && whint == MCP_HINT_NOT_READY, whint)
	testing.expect(t, !strings.contains(MCP_HINT_OUTDATED, "error") && !strings.contains(strings.to_lower(MCP_HINT_OUTDATED, context.temp_allocator), "pair"))
}

@(test)
test_nmu4_concurrent_requests_kick_the_remote_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := route_env(t); defer route_env_destroy(e)
	route_fail_local(e)
	route_bridge(e, "brg_l", KEY_L, true, true)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "sleeping")
	r1, r2: mcp.Bridge_Route
	_, _, h1 := mcp_bridge_transform(e.g, route_job_id(e, "req_a"), &r1)
	_, _, h2 := mcp_bridge_transform(e.g, route_job_id(e, "req_b"), &r2)
	testing.expect(t, h1 == MCP_HINT_STARTING && h2 == MCP_HINT_STARTING, h2)
	testing.expect_value(t, e.kicks, 1)
	testing.expect_value(t, route_local_sends, 2) // each request tries its own bridge once
}

// The record is bounded: a full record sends nothing more.
@(test)
test_nmu4_route_record_is_bounded_and_one_attempt_per_bridge :: proc(t: ^testing.T) {
	r: mcp.Bridge_Route
	for i in 0 ..< mcp.BRIDGE_ROUTE_TRIED_MAX do testing.expect(t, mcp.bridge_route_add(&r, fmt.tprintf("brg_%d", i)))
	testing.expect(t, mcp.bridge_route_add(&r, "brg_0"), "already tried: still one entry")
	testing.expect(t, !mcp.bridge_route_add(&r, "brg_new"), "full")
	testing.expect_value(t, r.n_tried, mcp.BRIDGE_ROUTE_TRIED_MAX)
	testing.expect(t, !mcp.bridge_route_add(&r, ""), "empty id")
	r2: mcp.Bridge_Route
	r2.kind, r2.reason = .Early, .Directory
	testing.expect_value(t, mcp.bridge_route_line(&r2), "mcp device_job route=early reason=directory start=- bridge=- tried=0")
}

// F7 (REQ-NMU-4): the hub runs with Odin's no-op logger, so a failed cloud bridge
// start/wait check must reach stderr, the hub's visible log stream. With the no-op
// logger in place, the real transform and wait probe write exactly one fixed-words
// line each (journald warning priority, the error code enum only).
@(test)
test_nmu7_cloud_bridge_start_and_wait_check_failures_reach_stderr :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // repository rows are cloned per read
	e := route_env(t); defer route_env_destroy(e)
	route_bridge(e, "brg_r", KEY_R, false, false)
	route_remote(e, "brg_r", "sleeping")
	broken_lookup :: proc(ctx: rawptr, user_id: string) -> (domain.User_Entitlements, domain.Domain_Error) {
		return {}, domain.Domain_Error{code = .Internal_Error, message = "plan read failed: secret detail"}
	}
	e.g.remote_bridges.entitlements = {lookup = broken_lookup}
	captured := strings.builder_make(context.temp_allocator)
	mcp.diag_capture = &captured; defer mcp.diag_capture = nil
	{
		context.logger = runtime.default_logger()
		_, ok, hint := route(e)
		testing.expect(t, !ok && hint == "", "a failed check gives no hint, as before")
		_, waiting, _ := wait_probe(e)
		testing.expect(t, !waiting)
	}
	testing.expect_value(t, strings.to_string(captured), "<4>mcp: cloud bridge start check failed code=Internal_Error\n<4>mcp: cloud bridge wait check failed code=Internal_Error\n")
	testing.expect_value(t, e.kicks, 0)
}
