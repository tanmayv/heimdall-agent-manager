package main

// C4.2a (plan docs/plans/c4-placement-increments.md rev 3 §3.3, increment 4.2a):
// instances and coordinators on a sleeping remote bridge get a pending start. Driven
// through the production paths: device-flow enrolment of a remote bridge, the HTTP
// routes, a fake Worker (start kicks captured), the admitted hello
// (bridge_admit_hello), the connect catalogue request and a fake
// provider_discovery_report frame (bridge_extension_frame), and the reaper's sweep.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import app "odin_test:hub/app"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent_service "odin_test:hub/service/agent"
import project_service "odin_test:hub/service/project"
import rb "odin_test:hub/service/remote_bridge"
import api_http "odin_test:hub/transport/http"
import eventinbox "odin_test:hub/service/eventinbox"
import httpc "odin_test:lib/httpc"
import platform "odin_test:hub/platform"
import "core:time"

PENDING_MODEL :: "claude-sonnet-5-5"

@(private = "file")
Pending_Env :: struct {
	graph:    app.App_Graph,
	db_path:  string,
	user_id:  string,
	headers:  [1]contracts.HTTP_Header,
	box:      Attach_Enrollment,
	agent_id: string,
	// The bridge command sink: every command the hub sent (heap clones).
	mu:          sync.Mutex,
	command_ids: [dynamic]string,
	bodies:      [dynamic]string,
	fail_launch: bool,
	// The fake Worker: start calls, and whether start fails.
	worker_starts: int,
	worker_fail:   bool,
	// Captured start kicks (run with rb.run_start_job).
	jobs: [dynamic]^rb.Start_Job,
	// Connect catalogue retries the hub scheduled (attempt numbers).
	retries: [dynamic]int,
	// A fake hold (stands in for C5.2): admission refuses user_stop while held.
	held:      bool,
	hold_log:  [dynamic]string,
	hold_on:   bool,
	// The hub clock runs this far ahead of the wall clock (ms).
	clock_offset_ms: i64,
}

@(private = "file")
pending_clock_now :: proc(ctx: rawptr) -> string {
	env := (^Pending_Env)(ctx)
	return platform.format_rfc3339_utc(time.time_add(time.now(), time.Duration(env.clock_offset_ms) * time.Millisecond))
}

@(private = "file")
pending_sink_send :: proc(ctx: rawptr, cmd: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	env := (^Pending_Env)(ctx)
	sync.mutex_lock(&env.mu)
	defer sync.mutex_unlock(&env.mu)
	append(&env.command_ids, strings.clone(cmd.command_id, runtime.heap_allocator()))
	append(&env.bodies, strings.clone(cmd.body_json, runtime.heap_allocator()))
	if env.fail_launch && !strings.has_prefix(cmd.command_id, "rb-connect-") do return false, domain.domain_error(.Bridge_Offline, "synthetic send failure")
	return true, {}
}

@(private = "file")
pending_worker_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	env := (^Pending_Env)(ctx)
	last := req.path[len(req.path) - 1]
	if last == "start" {
		env.worker_starts += 1
		if env.worker_fail do return 500, `{"error":"synthetic"}`, true, .None
		return 200, `{"state":"running","start_id":"s1","boot_verifier":"v1"}`, true, .None
	}
	return 200, `{"state":"stopped"}`, true, .None
}

@(private = "file")
pending_worker_sleep :: proc(ctx: rawptr, ms: int) {}

@(private = "file")
pending_capture_spawn :: proc(ctx: rawptr, job: ^rb.Start_Job) {
	env := (^Pending_Env)(ctx)
	append(&env.jobs, job)
}

@(private = "file")
pending_retry_schedule :: proc(h: ^api_http.Bridge_Handlers, bridge_id: string, generation, attempt: int) {
	env := (^Pending_Env)(h.remote_discover_schedule_ctx)
	append(&env.retries, attempt)
}

@(private = "file")
pending_admission :: proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {
	env := (^Pending_Env)(ctx)
	append(&env.hold_log, "admit")
	if env.held do return {ok = false, reason = rb.ADMISSION_USER_STOP}
	return {ok = true}
}

@(private = "file")
pending_hold_clear :: proc(ctx: rawptr, owner: domain.User_ID, kind: rb.Hold_Kind) -> bool {
	env := (^Pending_Env)(ctx)
	append(&env.hold_log, "clear")
	was := env.held
	if kind == .User_Stop do env.held = false
	return was
}

// pending_env: alice, whose only bridge is an enrolled (sleeping) remote bridge; a
// fake Worker; kicks captured; the command sink recorded; an agent "Coder".
@(private = "file")
pending_env :: proc(t: ^testing.T, name: string) -> (^Pending_Env, bool) {
	env := new(Pending_Env)
	db_path, built := attach_test_graph(t, &env.graph, name)
	env.db_path = db_path
	if !built do return env, false
	g := &env.graph
	g.clock = platform.Clock{ctx = env, now = pending_clock_now}
	env.headers = hub_test_user_headers(g, "alice")
	env.user_id = vt_user_id(g, env.headers[:])
	box, ok := attach_enroll(g, env.headers[:], "cloud-box", remote = true)
	if !testing.expect(t, ok && attach_commit(g, box.bridge_id), "remote enrolment commits") do return env, false
	env.box = box
	g.remote_worker = rb.new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	g.remote_worker.send, g.remote_worker.send_ctx, g.remote_worker.sleep = pending_worker_send, env, pending_worker_sleep
	// Appended from inside the services, whose scratch arenas do not outlive a call.
	env.jobs = make([dynamic]^rb.Start_Job, 0, 8, runtime.heap_allocator())
	env.command_ids = make([dynamic]string, 0, 16, runtime.heap_allocator())
	env.bodies = make([dynamic]string, 0, 16, runtime.heap_allocator())
	env.retries = make([dynamic]int, 0, 4, runtime.heap_allocator())
	env.hold_log = make([dynamic]string, 0, 8, runtime.heap_allocator())
	rb.with_start_spawn(&g.remote_bridges, pending_capture_spawn, env)
	g.agents.bridge_command_sink = project_service.Bridge_Command_Sink{ctx = env, send_runtime_command = pending_sink_send}
	g.bridge_handlers.remote_discover_schedule = pending_retry_schedule
	g.bridge_handlers.remote_discover_schedule_ctx = env
	res := pending_call(env, "POST", "/api/v1/agents", `{"name":"Coder","slug":"pending-coder","default_provider":"claude","default_model":"claude-sonnet-5-5"}`)
	if !testing.expectf(t, res.status == 201, "agent: %d %s", res.status, res.body) do return env, false
	env.agent_id = strings.clone(device_test_json_string(res.body, "agent_id"))
	return env, true
}

@(private = "file")
pending_env_close :: proc(env: ^Pending_Env) {
	app.shutdown_graph(&env.graph)
	_ = os.remove(env.db_path)
	for s in env.command_ids do delete(s, runtime.heap_allocator())
	for s in env.bodies do delete(s, runtime.heap_allocator())
	delete(env.command_ids)
	delete(env.bodies)
	for job in env.jobs do if job != nil do free(job, runtime.heap_allocator())
	delete(env.jobs)
	delete(env.retries)
	delete(env.hold_log)
	free(env)
}

@(private = "file")
pending_call :: proc(env: ^Pending_Env, method, path, body: string, headers: []contracts.HTTP_Header = nil) -> api_http.Response {
	h := headers if headers != nil else env.headers[:]
	return api_http.router_dispatch(&env.graph.router, api_http.Request{method = method, path = path, body = body, request_id = "req_pending", remote_addr = "127.0.0.1", headers = h})
}

// pending_hold installs the fake hold (admission + clear_hold seams).
@(private = "file")
pending_hold :: proc(env: ^Pending_Env, held: bool) {
	env.held = held
	rb.with_admission_check(&env.graph.remote_bridges, pending_admission, env)
	rb.with_hold_clear(&env.graph.remote_bridges, pending_hold_clear, env)
}

// pending_run_jobs runs every captured kick (the Worker start) once.
@(private = "file")
pending_run_jobs :: proc(env: ^Pending_Env) {
	for &job in env.jobs {
		if job == nil do continue
		j := job
		job = nil
		rb.run_start_job(j) // frees the job
	}
}

@(private = "file")
pending_kicks :: proc(env: ^Pending_Env) -> int {return len(env.jobs)}

@(private = "file")
pending_record :: proc(env: ^Pending_Env) -> domain.Remote_Bridge {
	r, _, _ := iface.remote_bridge_get(&env.graph.remote_bridge_repo, domain.User_ID(env.user_id))
	return r
}

// pending_hello: the remote bridge's admitted hello, then the hub's connect catalogue
// request (the WS handler's steps after bridge_ready). Answers the connection generation.
@(private = "file")
pending_hello :: proc(t: ^testing.T, env: ^Pending_Env, bridge_id := "", token := "") -> int {
	id := bridge_id if bridge_id != "" else env.box.bridge_id
	tok := token if token != "" else env.box.access_token
	row, found, _ := iface.bridge_get_bridge(env.graph.bridges.repo, id)
	if !testing.expect(t, found, "bridge row") do return 0
	defer domain.bridge_destroy(&row)
	hello, _, admitted, herr := api_http.bridge_admit_hello(&env.graph.bridge_handlers, row, tok, "cloud-box", "linux", "amd64", `{"protocol_version":2,"capabilities":[]}`, "", "", "", "")
	if !testing.expectf(t, admitted, "hello admitted: %s", herr.message) do return 0
	fresh, _, _ := iface.bridge_get_bridge(env.graph.bridges.repo, id)
	defer domain.bridge_destroy(&fresh)
	_ = api_http.bridge_remote_connect_discover(&env.graph.bridge_handlers, fresh, hello.generation)
	return hello.generation
}

PENDING_PRESENT :: `{"profile_id":"claude","provider":"claude","binary_path":"/usr/local/bin/claude","version_text":"2.1.0","state":"present","checked_at":"2026-12-22T00:00:00Z","extension_state":"","extension_version":"","extension_checked_at":"","acp_adapter":null}`
PENDING_ABSENT :: `{"profile_id":"claude","provider":"claude","binary_path":"","version_text":"","state":"absent","checked_at":"2026-12-22T00:00:00Z","extension_state":"","extension_version":"","extension_checked_at":"","acp_adapter":null}`

// pending_report: the bridge's provider_discovery_report for the connect request.
@(private = "file")
pending_report :: proc(env: ^Pending_Env, generation: int, item := PENDING_PRESENT, bridge_id := "") -> domain.Domain_Error {
	id := bridge_id if bridge_id != "" else env.box.bridge_id
	rid := api_http.remote_connect_discover_request_id(generation, 0)
	text := strings.concatenate({`{"type":"provider_discovery_report","request_id":"`, rid, `","command_id":"`, rid, `","providers":[`, item, `]}`}, context.temp_allocator)
	return api_http.bridge_extension_frame(&env.graph.bridge_handlers, id, "provider_discovery_report", text)
}

// pending_launches counts launch commands sent for instance_id.
@(private = "file")
pending_launches :: proc(env: ^Pending_Env, instance_id: string) -> int {
	n := 0
	for body, i in env.bodies {
		if strings.has_prefix(env.command_ids[i], "rb-connect-") do continue
		if strings.contains(body, instance_id) && (strings.contains(body, `"launch_agent"`) || strings.contains(body, `"start_agent"`)) do n += 1
	}
	return n
}

@(private = "file")
pending_discovers :: proc(env: ^Pending_Env, bridge_id: string) -> (n: int, last: string) {
	for id, i in env.command_ids {
		if strings.has_prefix(id, "rb-connect-") && strings.contains(env.bodies[i], `"type":"provider_discover"`) {
			n += 1
			last = id
		}
	}
	return
}

@(private = "file")
pending_of :: proc(env: ^Pending_Env, instance_id: string) -> string {
	r, _ := iface.agent_pending_start_get(&env.graph.repos.agents, instance_id)
	return r
}

@(private = "file")
pending_instance :: proc(env: ^Pending_Env, instance_id: string) -> domain.Agent_Instance {
	i, _, _ := iface.agent_get_instance(&env.graph.repos.agents, instance_id)
	return i
}

// pending_create: POST /agent-instances naming the remote bridge (or none).
@(private = "file")
pending_create :: proc(env: ^Pending_Env, name_bridge := true) -> api_http.Response {
	bridge := fmt.tprintf(`"bridge_id":"%s",`, env.box.bridge_id) if name_bridge else ""
	return pending_call(env, "POST", "/api/v1/agent-instances", fmt.tprintf(`{{"agent_id":"%s",%s"provider":"claude","model":"%s"}}`, env.agent_id, bridge, PENDING_MODEL))
}

@(private = "file")
pending_id_of :: proc(body: string, key := "agent_instance_id") -> string {
	return strings.clone(device_test_json_string(body, key), context.temp_allocator)
}

@(private = "file")
session_auth :: proc(env: ^Pending_Env) -> contracts.Auth_Context {
	return contracts.Auth_Context{kind = .Session, user_id = env.user_id}
}

// A stopped instance on the remote bridge (created by the owner, not started).
@(private = "file")
pending_stopped_instance :: proc(t: ^testing.T, env: ^Pending_Env) -> string {
	inst, ok, err := agent_service.create_instance_stopped(&env.graph.agents, session_auth(env), {agent_id = env.agent_id, bridge_id = env.box.bridge_id, provider = "claude", model = PENDING_MODEL})
	testing.expectf(t, ok, "stopped instance: %s", err.message)
	return strings.clone(inst.agent_instance_id, context.temp_allocator)
}

@(private = "file")
expect_card :: proc(t: ^testing.T, env: ^Pending_Env, instance_id, reason, sentence: string, loc := #caller_location) {
	i := pending_instance(env, instance_id)
	testing.expectf(t, i.runtime_status == "failed" && strings.contains(i.last_error_json, reason) && strings.contains(i.last_error_json, sentence), "card %s: status=%s last_error=%s", reason, i.runtime_status, i.last_error_json, loc = loc)
	testing.expectf(t, strings.contains(i.last_error_json, `"class":"recoverable"`), "the card is recoverable (no automatic re-wake): %s", i.last_error_json, loc = loc)
	testing.expect_value(t, pending_of(env, instance_id), "", loc = loc)
}

@(test)
test_c42a_instance_on_a_sleeping_remote_bridge_one_kick_202_launched_after_the_catalogue_report_not_at_hello :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-one-kick")
	defer pending_env_close(env)
	if !ok do return
	res := pending_create(env)
	testing.expectf(t, res.status == 202 && strings.contains(res.body, `"pending_start":"remote_start"`), "202: %d %s", res.status, res.body)
	id := pending_id_of(res.body)
	testing.expect_value(t, pending_of(env, id), "remote_start")
	testing.expect_value(t, pending_kicks(env), 1)
	testing.expect_value(t, pending_record(env).state, domain.Remote_Bridge_State.Starting)
	testing.expect_value(t, pending_instance(env, id).runtime_status, "stopped")
	pending_run_jobs(env)
	testing.expect_value(t, env.worker_starts, 1)
	gen := pending_hello(t, env)
	testing.expect_value(t, pending_record(env).state, domain.Remote_Bridge_State.Connected)
	testing.expect_value(t, pending_launches(env, id), 0) // not at hello
	_ = agent_service.sweep_pending_starts(&env.graph.agents)
	testing.expect_value(t, pending_launches(env, id), 0)
	testing.expect_value(t, pending_report(env, gen).code, domain.Error_Code.None)
	testing.expect_value(t, pending_launches(env, id), 1)
	testing.expect_value(t, pending_of(env, id), "")
	inst := pending_instance(env, id)
	testing.expectf(t, inst.run_count == 1 && inst.runtime_status == "launching", "launched: run=%d status=%s", inst.run_count, inst.runtime_status)
	// A repeated report (or the sweep) launches nothing more; still one kick.
	_ = pending_report(env, gen)
	_ = agent_service.sweep_pending_starts(&env.graph.agents)
	testing.expect_value(t, pending_launches(env, id), 1)
	testing.expect_value(t, pending_kicks(env), 1)
}

@(test)
test_c42a_hello_before_the_report_nothing_launches_until_the_report :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-hello-first")
	defer pending_env_close(env)
	if !ok do return
	id := pending_id_of(pending_create(env).body)
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	// Connected and live, but no report yet: the launcher, the sweep and a start all wait.
	testing.expect_value(t, agent_service.launch_pending_starts(&env.graph.agents, env.box.bridge_id), 0)
	_ = agent_service.sweep_pending_starts(&env.graph.agents)
	res := pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/start", id), "")
	testing.expectf(t, res.status == 202 && strings.contains(res.body, `"pending_start":"remote_start"`), "still pending: %d %s", res.status, res.body)
	testing.expect_value(t, pending_launches(env, id), 0)
	_ = pending_report(env, gen)
	testing.expect_value(t, pending_launches(env, id), 1)
	// A new connection resets the gate: the next connect waits for its own report.
	_, seen, _ := project_service.bridge_runtime_registry_catalogue_state(&env.graph.bridge_runtime_registry, env.box.bridge_id)
	testing.expect(t, seen, "reported")
	gen2 := pending_hello(t, env)
	_, seen2, _ := project_service.bridge_runtime_registry_catalogue_state(&env.graph.bridge_runtime_registry, env.box.bridge_id)
	testing.expect(t, gen2 != gen && !seen2, "a new connection is unreported")
}

@(test)
test_c42a_the_hub_sends_provider_discover_on_a_remote_connect_not_on_a_local_one_and_retries_a_not_ready_answer :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-discover")
	defer pending_env_close(env)
	if !ok do return
	gen := pending_hello(t, env)
	n, last := pending_discovers(env, env.box.bridge_id)
	testing.expectf(t, n == 1 && last == fmt.tprintf("rb-connect-%d", gen), "one request on connect: %d %s", n, last)
	// A local bridge: no request.
	local, lok := attach_enroll(&env.graph, env.headers[:], "alice-laptop")
	if !testing.expect(t, lok && attach_commit(&env.graph, local.bridge_id), "local enrolment") do return
	_ = pending_hello(t, env, local.bridge_id, local.access_token)
	n2, _ := pending_discovers(env, local.bridge_id)
	testing.expect_value(t, n2, 1)
	// Not ready (no provider catalogue yet): asked again (every 5 s, here at once).
	failed := fmt.tprintf(`{{"type":"command_result","command_id":"rb-connect-%d","status":"failed","error":{{"code":"bridge_busy","class":"retriable","cause":"provider_catalog_not_ready","message":"not ready"}}}}`, gen)
	testing.expect_value(t, api_http.bridge_extension_frame(&env.graph.bridge_handlers, env.box.bridge_id, "command_result", failed).code, domain.Error_Code.None)
	testing.expect(t, len(env.retries) == 1 && env.retries[0] == 1, "one retry scheduled")
	testing.expect(t, api_http.remote_connect_discover_send(&env.graph.bridge_handlers, env.box.bridge_id, gen, 1), "the retry is sent")
	n3, last3 := pending_discovers(env, env.box.bridge_id)
	testing.expectf(t, n3 == 2 && last3 == fmt.tprintf("rb-connect-%d-1", gen), "retry id: %d %s", n3, last3)
	// Once reported, no further request goes out; an older generation never does.
	_ = pending_report(env, gen)
	testing.expect(t, !api_http.remote_connect_discover_send(&env.graph.bridge_handlers, env.box.bridge_id, gen, 2), "no request after the report")
	testing.expect(t, !api_http.remote_connect_discover_send(&env.graph.bridge_handlers, env.box.bridge_id, gen - 1, 1), "no request for an old connection")
}

@(test)
test_c42a_a_draining_connected_remote_bridge_is_not_eligible_for_a_new_launch_the_owners_launch_becomes_a_pending_start :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-draining")
	defer pending_env_close(env)
	if !ok do return
	gen := pending_hello(t, env)
	_ = pending_report(env, gen)
	cur := pending_record(env)
	_, terr := rb.transition(&env.graph.remote_bridges, rb.Transition_Request{owner = domain.User_ID(env.user_id), to = .Draining, reason = "test", actor_kind = .System, expected_version = cur.state_version})
	testing.expect_value(t, terr.code, domain.Error_Code.None)
	res := pending_create(env)
	testing.expectf(t, res.status == 202 && strings.contains(res.body, `"pending_start":"remote_start"`), "pending on a draining bridge: %d %s", res.status, res.body)
	id := pending_id_of(res.body)
	testing.expect_value(t, pending_launches(env, id), 0)
	testing.expect_value(t, pending_kicks(env), 0) // draining: nothing to start yet
	// A report on the draining connection launches nothing either.
	_ = pending_report(env, gen)
	testing.expect_value(t, pending_launches(env, id), 0)
	testing.expect_value(t, pending_of(env, id), "remote_start")
}

@(test)
test_c42a_draining_then_sleeping_the_sweep_starts_the_bridge_again_and_the_instance_launches :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-drain-restart")
	defer pending_env_close(env)
	if !ok do return
	gen := pending_hello(t, env)
	_ = pending_report(env, gen)
	cur := pending_record(env)
	_, _ = rb.transition(&env.graph.remote_bridges, rb.Transition_Request{owner = domain.User_ID(env.user_id), to = .Draining, reason = "test", actor_kind = .System, expected_version = cur.state_version})
	id := pending_id_of(pending_create(env).body)
	testing.expect_value(t, pending_kicks(env), 0)
	// The drain ends: the container is gone, the record goes back to sleeping (quietly,
	// as the disconnect path does), and the sweep is the restart.
	project_service.bridge_runtime_registry_mark_offline(&env.graph.bridge_runtime_registry, env.box.bridge_id, gen)
	testing.expect_value(t, rb.sync_with_liveness(&env.graph.remote_bridges, env.box.bridge_id, "disconnect").code, domain.Error_Code.None)
	testing.expect_value(t, pending_record(env).state, domain.Remote_Bridge_State.Sleeping)
	testing.expect_value(t, pending_kicks(env), 0)
	_ = agent_service.sweep_pending_starts(&env.graph.agents)
	testing.expect_value(t, pending_kicks(env), 1)
	testing.expect_value(t, pending_record(env).state, domain.Remote_Bridge_State.Starting)
	pending_run_jobs(env)
	gen2 := pending_hello(t, env)
	testing.expect_value(t, pending_launches(env, id), 0)
	_ = pending_report(env, gen2)
	testing.expect_value(t, pending_launches(env, id), 1)
}

@(test)
test_c42a_a_hold_user_stop_blocks_the_sweeps_restart :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-hold-sweep")
	defer pending_env_close(env)
	if !ok do return
	gen := pending_hello(t, env)
	_ = pending_report(env, gen)
	cur := pending_record(env)
	_, _ = rb.transition(&env.graph.remote_bridges, rb.Transition_Request{owner = domain.User_ID(env.user_id), to = .Draining, reason = "test", actor_kind = .System, expected_version = cur.state_version})
	id := pending_id_of(pending_create(env).body)
	// The owner stops the bridge (user_stop hold) while the drain finishes.
	pending_hold(env, true)
	project_service.bridge_runtime_registry_mark_offline(&env.graph.bridge_runtime_registry, env.box.bridge_id, gen)
	_ = rb.sync_with_liveness(&env.graph.remote_bridges, env.box.bridge_id, "disconnect")
	agent_service.pending_start_restart_sleeping(&env.graph.agents)
	_ = agent_service.sweep_pending_starts(&env.graph.agents)
	testing.expect_value(t, pending_kicks(env), 0)
	testing.expect_value(t, pending_record(env).state, domain.Remote_Bridge_State.Sleeping)
	expect_card(t, env, id, "remote_user_stop", "You stopped your cloud bridge")
}

@(test)
test_c42a_an_owner_ui_launch_clears_user_stop_then_starts_mcp_hamctl_or_bridge_token_launches_do_not_clear_it_and_are_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-user-stop")
	defer pending_env_close(env)
	if !ok do return
	id := pending_stopped_instance(t, env)
	pending_hold(env, true)
	others := []contracts.Auth_Context{
		{kind = .Internal_User, user_id = env.user_id, mcp_grant_id = "grant_1"},          // MCP
		{kind = .Instance_Token, user_id = env.user_id, agent_instance_id = "inst_other"}, // ham-ctl
		{kind = .Bridge_Token, user_id = env.user_id, bridge_id = env.box.bridge_id},      // bridge token
	}
	for auth in others {
		_, _, started, err := agent_service.start(&env.graph.agents, auth, id, {if_live = .Refuse, reason = .User_Start})
		testing.expectf(t, !started && strings.contains(err.details_json, `"code":"remote_user_stop"`), "%v refused: %s %s", auth.kind, err.message, err.details_json)
	}
	for entry in env.hold_log do testing.expect(t, entry != "clear", "only the owner's UI action clears the hold")
	testing.expect(t, env.held, "still held")
	testing.expect_value(t, pending_of(env, id), "")
	testing.expect_value(t, pending_kicks(env), 0)
	clear(&env.hold_log)
	// The owner's browser session: clear, then admit, then start.
	res := pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/start", id), "")
	testing.expectf(t, res.status == 202 && strings.contains(res.body, `"pending_start":"remote_start"`), "owner start: %d %s", res.status, res.body)
	testing.expect(t, len(env.hold_log) >= 2 && env.hold_log[0] == "clear" && env.hold_log[1] == "admit", "clear-then-admit")
	testing.expect(t, !env.held, "cleared")
	testing.expect_value(t, pending_kicks(env), 1)
}

@(test)
test_c42a_catalogue_mismatch_clears_the_pending_start_and_raises_the_card :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-mismatch")
	defer pending_env_close(env)
	if !ok do return
	id := pending_id_of(pending_create(env).body)
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	_ = pending_report(env, gen, PENDING_ABSENT)
	testing.expect_value(t, pending_launches(env, id), 0)
	expect_card(t, env, id, "remote_catalogue_mismatch", "Your cloud bridge cannot run this agent: claude/")
}

@(test)
test_c42a_launch_failure_for_another_reason_no_claude_login_raises_the_start_error_card :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-launch-fail")
	defer pending_env_close(env)
	if !ok do return
	// The launch is refused when it is sent: the pending start is cleared with that error.
	refused := pending_id_of(pending_create(env).body)
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	env.fail_launch = true
	_ = pending_report(env, gen)
	env.fail_launch = false
	expect_card(t, env, refused, "remote_launch_failed", "synthetic send failure")
	// The launch is sent and the bridge reports no Claude login: today's start-error card.
	// (The bridge is connected and reported now, so this start launches at once: 201.)
	created := pending_create(env)
	testing.expectf(t, created.status == 201, "launch at once: %d %s", created.status, created.body)
	id := pending_id_of(created.body)
	testing.expect_value(t, pending_launches(env, id), 1)
	inst := pending_instance(env, id)
	exit := agent_service.Process_Exit_Evidence{pid = 4242, exit_code = i32(1), run_count = inst.run_count}
	_, applied, aerr := api_http.bridge_apply_validated_status(&env.graph.bridge_handlers, env.box.bridge_id, gen, id, 1, "failed", "unknown", inst.launch_epoch, `{"code":"provider_unavailable","class":"recoverable","cause":"provider_not_logged_in","message":"Claude is not logged in"}`, reason = "pty_child_exited", process_exit = &exit)
	testing.expectf(t, applied, "status applied: %s", aerr.message)
	failed := pending_instance(env, id)
	testing.expectf(t, failed.runtime_status == "failed" && strings.contains(failed.last_error_json, "provider_not_logged_in"), "start error: %s %s", failed.runtime_status, failed.last_error_json)
}

// pending_launch_command: the id of the last launch command sent for instance_id.
@(private = "file")
pending_launch_command :: proc(env: ^Pending_Env, instance_id: string) -> string {
	id := ""
	for body, i in env.bodies {
		if strings.has_prefix(env.command_ids[i], agent_service.LAUNCH_COMMAND_PREFIX) && strings.contains(body, instance_id) do id = env.command_ids[i]
	}
	return id
}

E8F3_REFUSAL :: "Conversations in a private repository need a task on a cloud bridge for now: start the work as a task, or start this conversation on a local bridge"

@(private = "file")
e8f3_failed_result :: proc(command_id: string, runtime_status := "failed", message := E8F3_REFUSAL) -> string {
	result := fmt.tprintf(`,"result":{{"runtime_status":"%s"}}`, runtime_status) if runtime_status != "" else ""
	return fmt.tprintf(`{{"type":"command_result","protocol_version":1,"command_id":"%s","ok":false,"error":{{"code":"internal_error","class":"fatal","cause":"agent_launch_failed","message":"%s"}},"payload":{{"status":"failed"%s}}}}`, command_id, message, result)
}

// E8-F3: a conversation in a private-repo project, started on a sleeping cloud
// bridge: the bridge cannot check the repo out (no repo token without a task) and
// answers the launch with a failed command_result. The instance leaves "launching"
// with the bridge's reason on the existing pending-start card.
@(test)
test_e8f3_a_failed_launch_on_a_cloud_bridge_raises_the_card_with_the_bridges_reason :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "e8f3-launch-refused")
	defer pending_env_close(env)
	if !ok do return
	id := pending_id_of(pending_create(env).body)
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	_ = pending_report(env, gen)
	testing.expect_value(t, pending_instance(env, id).runtime_status, "launching")
	command := pending_launch_command(env, id)
	if !testing.expectf(t, command != "", "a launch command was sent: %v", env.command_ids) do return
	// Not this launch's failure, or not a failed launch: nothing changes.
	stop_command := strings.concatenate({"cmd_stop_x_", id})
	testing.expect(t, !agent_service.apply_remote_launch_command_result(&env.graph.agents, env.box.bridge_id, stop_command, e8f3_failed_result(stop_command)), "a stop result is not a launch")
	testing.expect(t, !agent_service.apply_remote_launch_command_result(&env.graph.agents, env.box.bridge_id, command, e8f3_failed_result(command, runtime_status = "")), "a start the bridge could not confirm is not a failed launch")
	testing.expect(t, !agent_service.apply_remote_launch_command_result(&env.graph.agents, "brg_other", command, e8f3_failed_result(command)), "another bridge's answer")
	ok_result := fmt.tprintf(`{{"type":"command_result","protocol_version":1,"command_id":"%s","ok":true,"payload":{{"status":"succeeded"}}}}`, command)
	testing.expect(t, !agent_service.apply_remote_launch_command_result(&env.graph.agents, env.box.bridge_id, command, ok_result), "a successful launch")
	testing.expect_value(t, pending_instance(env, id).runtime_status, "launching")
	// The bridge's failed launch: the card, with its reason.
	testing.expect(t, agent_service.apply_remote_launch_command_result(&env.graph.agents, env.box.bridge_id, command, e8f3_failed_result(command)), "the failed launch is applied")
	expect_card(t, env, id, "remote_launch_failed", E8F3_REFUSAL)
	// A repeat of the same answer changes nothing more (no longer launching).
	testing.expect(t, !agent_service.apply_remote_launch_command_result(&env.graph.agents, env.box.bridge_id, command, e8f3_failed_result(command)), "applied once")
}

@(test)
test_c42a_no_report_within_60_s_raises_the_card :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-no-report")
	defer pending_env_close(env)
	if !ok do return
	id := pending_id_of(pending_create(env).body)
	pending_run_jobs(env)
	_ = pending_hello(t, env)
	_, _, hello_at := project_service.bridge_runtime_registry_catalogue_state(&env.graph.bridge_runtime_registry, env.box.bridge_id)
	testing.expect_value(t, agent_service.sweep_pending_starts(&env.graph.agents, hello_at + 59_000), 0)
	testing.expect_value(t, pending_of(env, id), "remote_start")
	testing.expect_value(t, agent_service.sweep_pending_starts(&env.graph.agents, hello_at + 61_000), 1)
	expect_card(t, env, id, "remote_catalogue_missing", "Your cloud bridge did not report its agents")
	testing.expect_value(t, pending_launches(env, id), 0)
}

@(test)
test_c42a_stop_archive_or_delete_while_pending_cleared_and_a_later_report_does_not_launch_it :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-stop-archive")
	defer pending_env_close(env)
	if !ok do return
	// Stop.
	stopped := pending_id_of(pending_create(env).body)
	res := pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/stop", stopped), "")
	testing.expectf(t, res.status == 202, "stop: %d %s", res.status, res.body)
	testing.expect_value(t, pending_of(env, stopped), "")
	testing.expect_value(t, pending_instance(env, stopped).stopped_by, agent_service.STOPPED_BY_USER)
	// Archive the chain of a pending coordinator.
	chain := pending_call(env, "POST", "/api/v1/task-chains", fmt.tprintf(`{{"title":"Archive me","coordinator_agent_id":"%s","provider":"claude","model":"%s"}}`, env.agent_id, PENDING_MODEL))
	testing.expectf(t, chain.status == 202, "chain: %d %s", chain.status, chain.body)
	chain_id := pending_id_of(chain.body, "chain_id")
	coordinator := pending_id_of(chain.body, "coordinator_agent_instance_id")
	testing.expect_value(t, pending_of(env, coordinator), "remote_start")
	archived := pending_call(env, "PATCH", fmt.tprintf("/api/v1/task-chains/%s", chain_id), `{"status":"archived"}`)
	testing.expectf(t, archived.status == 200, "archive: %d %s", archived.status, archived.body)
	testing.expect_value(t, pending_of(env, coordinator), "")
	// Delete.
	deleted := pending_id_of(pending_create(env).body)
	// (Agent instances have no delete route; only provider tests are deleted. A row that
	// is gone is cleared by the launcher and never launched.)
	testing.expect(t, sqlite.exec(&env.graph.db, fmt.tprintf("DELETE FROM agent_instances WHERE agent_instance_id = '%s';", deleted)), "deleted")
	// The CAS refuses a closed chain even if its pending start was not cleared.
	sneaky := pending_call(env, "POST", "/api/v1/task-chains", fmt.tprintf(`{{"title":"Closed","coordinator_agent_id":"%s","provider":"claude","model":"%s"}}`, env.agent_id, PENDING_MODEL))
	sneaky_coordinator := pending_id_of(sneaky.body, "coordinator_agent_instance_id")
	testing.expect(t, sqlite.exec(&env.graph.db, fmt.tprintf("UPDATE task_chains SET status = 'archived' WHERE chain_id = '%s';", pending_id_of(sneaky.body, "chain_id"))), "archive behind the service")
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	_ = pending_report(env, gen)
	names := []string{"stopped", "archived", "deleted", "closed behind the service"}
	for id, i in ([]string{stopped, coordinator, deleted, sneaky_coordinator}) do testing.expectf(t, pending_launches(env, id) == 0, "%s (%s) not launched", names[i], id)
}

@(test)
test_c42a_a_second_start_while_pending_is_the_same_202 :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-second-start")
	defer pending_env_close(env)
	if !ok do return
	id := pending_id_of(pending_create(env).body)
	testing.expect_value(t, pending_kicks(env), 1)
	for _ in 0 ..< 2 {
		res := pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/start", id), "")
		testing.expectf(t, res.status == 202 && strings.contains(res.body, `"pending_start":"remote_start"`) && strings.contains(res.body, id), "same 202: %d %s", res.status, res.body)
	}
	testing.expect_value(t, pending_kicks(env), 1)
	testing.expect_value(t, pending_of(env, id), "remote_start")
}

@(test)
test_c42a_restart_failover_reconfiguration_and_matcher_launches_still_refuse_an_offline_remote_bridge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-refuse-others")
	defer pending_env_close(env)
	if !ok do return
	id := pending_stopped_instance(t, env)
	res := pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/restart", id), "")
	testing.expectf(t, res.status >= 400 && !strings.contains(res.body, "pending_start"), "restart refused: %d %s", res.status, res.body)
	auth := contracts.Auth_Context{kind = .Internal_User, user_id = env.user_id}
	// C9 9.4: Coordinator_Wake (with the message and event wakes) now waits for a remote
	// bridge like an owner's start (remote_bridge_pending_start_test, the 9.4 section).
	for reason in ([]agent_service.Start_Reason{.User_Restart, .Provider_Failover, .Reconfiguration, .Lease_Wake, .Coordinator_Dispatch}) {
		_, _, started, err := agent_service.start(&env.graph.agents, auth, id, {if_live = .Relaunch, reason = reason})
		testing.expectf(t, !started && err.code != .None, "%v refused: %s", reason, err.message)
	}
	testing.expect_value(t, pending_of(env, id), "")
	testing.expect_value(t, pending_kicks(env), 0)
}

@(test)
test_c42a_start_failure_the_sweep_clears_it_and_raises_retry_no_automatic_rekick :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-start-failed")
	defer pending_env_close(env)
	if !ok do return
	env.worker_fail = true
	id := pending_id_of(pending_create(env).body)
	pending_run_jobs(env)
	r := pending_record(env)
	testing.expectf(t, r.state == .Sleeping && r.last_error != "", "start failed: %v %s", r.state, r.last_error)
	starts := env.worker_starts
	env.clock_offset_ms += agent_service.PENDING_START_GRACE_MS + 1_000
	for _ in 0 ..< 3 {
		_ = agent_service.sweep_pending_starts(&env.graph.agents)
		agent_service.pending_start_restart_sleeping(&env.graph.agents)
	}
	expect_card(t, env, id, "remote_start_failed", "Your cloud bridge could not start")
	testing.expect_value(t, pending_kicks(env), 1)
	testing.expect_value(t, env.worker_starts, starts)
	// The card's action is Retry; a ham-ctl or MCP start now is refused (no re-kick) ...
	_, _, started, err := agent_service.start(&env.graph.agents, contracts.Auth_Context{kind = .Internal_User, user_id = env.user_id, mcp_grant_id = "g"}, id, {if_live = .Refuse, reason = .User_Start})
	testing.expect(t, !started && strings.contains(err.details_json, `"action":"retry_remote_start"`), err.details_json)
	testing.expect_value(t, pending_kicks(env), 1)
	// ... and the owner's Start again kicks at once (.Now).
	res := pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/start", id), "")
	testing.expectf(t, res.status == 202, "start again: %d %s", res.status, res.body)
	testing.expect_value(t, pending_kicks(env), 2)
}

@(test)
test_c42a_coordinator_card_shows_on_the_chain :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-coordinator-card")
	defer pending_env_close(env)
	if !ok do return
	chain := pending_call(env, "POST", "/api/v1/task-chains", fmt.tprintf(`{{"title":"Card","coordinator_agent_id":"%s","provider":"claude","model":"%s"}}`, env.agent_id, PENDING_MODEL))
	testing.expectf(t, chain.status == 202, "chain: %d %s", chain.status, chain.body)
	chain_id := pending_id_of(chain.body, "chain_id")
	coordinator := pending_id_of(chain.body, "coordinator_agent_instance_id")
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	_ = pending_report(env, gen, PENDING_ABSENT)
	expect_card(t, env, coordinator, "remote_catalogue_mismatch", "cannot run this agent")
	// The chain's page reads its coordinator, which carries the card.
	detail := pending_call(env, "GET", fmt.tprintf("/api/v1/task-chains/%s", chain_id), "")
	testing.expectf(t, detail.status == 200 && strings.contains(detail.body, coordinator), "chain detail: %s", detail.body)
	shown := pending_call(env, "GET", fmt.tprintf("/api/v1/agent-instances/%s", coordinator), "")
	testing.expectf(t, strings.contains(shown.body, `"runtime_status":"failed"`) && strings.contains(shown.body, "remote_catalogue_mismatch"), "coordinator card: %s", shown.body)
}

@(test)
test_c42a_a_chain_with_a_coordinator_is_created_and_run_by_a_user_whose_only_bridge_is_the_remote_one :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-remote-only-chain")
	defer pending_env_close(env)
	if !ok do return
	// Create Chain sends no bridge: choose_bridge picks the sleeping remote bridge.
	chain := pending_call(env, "POST", "/api/v1/task-chains", fmt.tprintf(`{{"title":"Remote only","coordinator_agent_id":"%s","provider":"claude","model":"%s"}}`, env.agent_id, PENDING_MODEL))
	testing.expectf(t, chain.status == 202 && strings.contains(chain.body, `"pending_start":"remote_start"`), "chain: %d %s", chain.status, chain.body)
	coordinator := pending_id_of(chain.body, "coordinator_agent_instance_id")
	testing.expect(t, coordinator != "", "coordinator id")
	testing.expect_value(t, pending_instance(env, coordinator).bridge_id, env.box.bridge_id)
	testing.expect_value(t, pending_kicks(env), 1)
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	testing.expect_value(t, pending_launches(env, coordinator), 0)
	_ = pending_report(env, gen)
	testing.expect_value(t, pending_launches(env, coordinator), 1)
	inst := pending_instance(env, coordinator)
	// The bridge reports the coordinator started: the chain runs on the remote bridge.
	_, ready, rerr := agent_service.mark_instance_start_success(&env.graph.agents, {kind = .Instance_Token, user_id = env.user_id, agent_instance_id = coordinator}, inst.run_count)
	testing.expectf(t, ready, "start success: %s", rerr.message)
	running := pending_instance(env, coordinator)
	testing.expectf(t, running.startup_status == "ready" && running.run_count == 1, "running: %s %s", running.startup_status, running.runtime_status)
}

// The launcher takes each pending start with a compare-and-set: a second launcher
// that runs while the first is launching (here: re-entered after the take) launches
// nothing.
@(private = "file")
pending_reenter_env: ^Pending_Env

@(private = "file")
pending_reenter :: proc(service: ^agent_service.Agent_Service, instance_id: string) {
	service.fixture_pending_launch = nil
	_ = agent_service.launch_pending_starts(service, pending_reenter_env.box.bridge_id)
}

@(test)
test_c42a_two_launchers_launch_a_pending_start_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-cas")
	defer pending_env_close(env)
	if !ok do return
	id := pending_id_of(pending_create(env).body)
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	// Only this test sets the fixture (tests share no graph); it is cleared on first use.
	pending_reenter_env = env
	env.graph.agents.fixture_pending_launch = pending_reenter
	_ = pending_report(env, gen)
	testing.expect_value(t, pending_launches(env, id), 1)
	// Exactly one launcher acted: the other found nothing to take, so no second start
	// was attempted (which would have failed against the live one and raised a card).
	inst := pending_instance(env, id)
	testing.expectf(t, inst.run_count == 1 && inst.runtime_status == "launching" && inst.last_error_json == "", "one launch, no card: run=%d status=%s error=%s", inst.run_count, inst.runtime_status, inst.last_error_json)
}

// The owner's start after their own stop supersedes it: the pending start launches.
@(test)
test_c42a_a_start_after_the_owners_stop_launches_after_the_report :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-restart-after-stop")
	defer pending_env_close(env)
	if !ok do return
	id := pending_id_of(pending_create(env).body)
	_ = pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/stop", id), "")
	testing.expect_value(t, pending_instance(env, id).stopped_by, agent_service.STOPPED_BY_USER)
	res := pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/start", id), "")
	testing.expectf(t, res.status == 202 && strings.contains(res.body, `"pending_start":"remote_start"`), "start: %d %s", res.status, res.body)
	testing.expect_value(t, pending_instance(env, id).stopped_by, "")
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	_ = pending_report(env, gen)
	testing.expect_value(t, pending_launches(env, id), 1)
}

// Review round 1, finding 2: a live connection that did not report within the bound is
// asked again when the owner starts something on it; the bound then runs from that request.
@(test)
test_c42a_a_connection_unreported_past_60_s_is_asked_again_by_a_later_owner_start :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-ask-again")
	defer pending_env_close(env)
	if !ok do return
	gen := pending_hello(t, env)
	n, _ := pending_discovers(env, env.box.bridge_id)
	testing.expect_value(t, n, 1)
	// Not ready the whole time: the last request is now older than the bound.
	stale := project_service.bridge_runtime_wall_ms() - 61_000
	testing.expect(t, project_service.bridge_runtime_registry_mark_catalogue_asked(&env.graph.bridge_runtime_registry, env.box.bridge_id, gen, stale), "aged")
	res := pending_create(env)
	testing.expectf(t, res.status == 202 && strings.contains(res.body, `"pending_start":"remote_start"`), "pending: %d %s", res.status, res.body)
	id := pending_id_of(res.body)
	n2, last := pending_discovers(env, env.box.bridge_id)
	testing.expectf(t, n2 == 2 && last == fmt.tprintf("rb-connect-%d", gen), "a fresh request: %d %s", n2, last)
	_, _, asked := project_service.bridge_runtime_registry_catalogue_state(&env.graph.bridge_runtime_registry, env.box.bridge_id)
	testing.expect(t, asked > stale, "the bound runs from the new request")
	// The sweep does not clear it as "did not report" within the new bound.
	testing.expect_value(t, agent_service.sweep_pending_starts(&env.graph.agents, asked + 30_000), 0)
	testing.expect_value(t, pending_of(env, id), "remote_start")
	// A second start within the bound asks nothing more.
	_ = pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/start", id), "")
	n3, _ := pending_discovers(env, env.box.bridge_id)
	testing.expect_value(t, n3, 2)
	_ = pending_report(env, gen)
	testing.expect_value(t, pending_launches(env, id), 1)
	testing.expect_value(t, pending_kicks(env), 0) // live: nothing to start
}

// Review round 1, finding 3: a new pending start clears the card an earlier one left,
// on the instance and on a chain's coordinator.
@(test)
test_c42a_a_new_pending_start_clears_the_previous_card :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-clear-card")
	defer pending_env_close(env)
	if !ok do return
	env.worker_fail = true
	id := pending_id_of(pending_create(env).body)
	chain := pending_call(env, "POST", "/api/v1/task-chains", fmt.tprintf(`{{"title":"Card again","coordinator_agent_id":"%s","provider":"claude","model":"%s"}}`, env.agent_id, PENDING_MODEL))
	coordinator := pending_id_of(chain.body, "coordinator_agent_instance_id")
	pending_run_jobs(env)
	env.clock_offset_ms += agent_service.PENDING_START_GRACE_MS + 1_000
	testing.expect_value(t, agent_service.sweep_pending_starts(&env.graph.agents), 2)
	expect_card(t, env, id, "remote_start_failed", "could not start")
	expect_card(t, env, coordinator, "remote_start_failed", "could not start")
	env.worker_fail = false
	for inst in ([]string{id, coordinator}) {
		res := pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/start", inst), "")
		testing.expectf(t, res.status == 202 && strings.contains(res.body, `"pending_start":"remote_start"`), "start again: %d %s", res.status, res.body)
		i := pending_instance(env, inst)
		testing.expectf(t, i.runtime_status == "stopped" && i.last_error_json == "", "the old card is gone: %s %s", i.runtime_status, i.last_error_json)
		shown := pending_call(env, "GET", fmt.tprintf("/api/v1/agent-instances/%s", inst), "")
		testing.expectf(t, !strings.contains(shown.body, "remote_start_failed"), "not shown: %s", shown.body)
	}
}

// Review round 1, finding 4: an owner UI start on a record that is sleeping with a
// failed start records the pending start inside start_begin; its .Now kick runs after
// the commit. A reaper pass in between does not take the old failure for this start's.
@(test)
test_c42a_a_sweep_between_the_record_and_the_kick_keeps_the_owners_start :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c42a-race")
	defer pending_env_close(env)
	if !ok do return
	env.worker_fail = true
	id := pending_stopped_instance(t, env)
	_ = pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/start", id), "")
	pending_run_jobs(env)
	env.clock_offset_ms += agent_service.PENDING_START_GRACE_MS + 1_000
	_ = agent_service.sweep_pending_starts(&env.graph.agents)
	r := pending_record(env)
	testing.expect(t, r.state == .Sleeping && r.last_error != "", "the bridge failed to start")
	env.worker_fail = false
	// The owner starts it again: start_begin records it; the kick has not run yet.
	ticket, err := agent_service.start_begin(&env.graph.agents, session_auth(env), id, {if_live = .Relaunch, reason = .User_Start})
	if !testing.expectf(t, err.code == .None && ticket.pending_start == "remote_start", "recorded: %s", err.message) do return
	defer agent_service.start_ticket_destroy(&ticket)
	// A reaper pass now (same instant on the hub clock) keeps it ...
	testing.expect_value(t, agent_service.sweep_pending_starts(&env.graph.agents), 0)
	testing.expect_value(t, pending_of(env, id), "remote_start")
	// ... and the kick starts the bridge for it.
	before := pending_kicks(env)
	agent_service.pending_start_kick(&env.graph.agents, ticket)
	testing.expect_value(t, pending_kicks(env), before + 1)
	testing.expect_value(t, pending_record(env).state, domain.Remote_Bridge_State.Starting)
	// The bridge start succeeds; the start still waits for the report.
	pending_run_jobs(env)
	testing.expect_value(t, pending_of(env, id), "remote_start")
}

// C9 9.4: an idle coordinator on a cloud bridge sleeps with the bridge drain; a new
// message wakes it. Driven through the production paths of this file: the chain
// route, the chat message route, the event-inbox notice, the Worker kick, the hello
// and the catalogue report.

@(private = "file")
Drained :: struct {
	coordinator, chain_id, conversation_id: string,
}

// pending_drained_coordinator: a chain whose coordinator launched on the cloud
// bridge, then the bridge drained (disconnect, back to sleeping) and the monitor read
// the container stopped (the run closed).
@(private = "file")
pending_drained_coordinator :: proc(t: ^testing.T, env: ^Pending_Env) -> (d: Drained, ok: bool) {
	chain := pending_call(env, "POST", "/api/v1/task-chains", fmt.tprintf(`{{"title":"Sleepy","coordinator_agent_id":"%s","provider":"claude","model":"%s"}}`, env.agent_id, PENDING_MODEL))
	if !testing.expectf(t, chain.status == 202, "chain: %d %s", chain.status, chain.body) do return
	d.chain_id = pending_id_of(chain.body, "chain_id")
	d.coordinator = pending_id_of(chain.body, "coordinator_agent_instance_id")
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	_ = pending_report(env, gen)
	if !testing.expect_value(t, pending_launches(env, d.coordinator), 1) do return
	owner := domain.User_ID(env.user_id)
	cur := pending_record(env)
	_, _ = rb.transition(&env.graph.remote_bridges, rb.Transition_Request{owner = owner, to = .Draining, reason = "idle", actor_kind = .System, expected_version = cur.state_version})
	project_service.bridge_runtime_registry_mark_offline(&env.graph.bridge_runtime_registry, env.box.bridge_id, gen)
	_ = rb.sync_with_liveness(&env.graph.remote_bridges, env.box.bridge_id, "disconnect")
	_ = agent_service.mark_bridge_instances_unreachable(&env.graph.agents, env.box.bridge_id)
	_, _ = rb.run_on_status(&env.graph.remote_bridges, owner, "stopped")
	_, open, _ := iface.remote_bridge_open_run(&env.graph.remote_bridge_repo, owner)
	if !testing.expect(t, !open && pending_record(env).state == .Sleeping, "drained: sleeping with no open run") do return
	d.conversation_id = strings.clone(pending_instance(env, d.coordinator).conversation_id, context.temp_allocator)
	if !testing.expect(t, d.conversation_id != "", "the coordinator has its conversation") do return
	return d, true
}

@(private = "file")
pending_message :: proc(env: ^Pending_Env, d: Drained, body: string) -> api_http.Response {
	return pending_call(env, "POST", fmt.tprintf("/api/v1/chats/%s/messages", d.conversation_id), fmt.tprintf(`{{"body":"%s"}}`, body))
}

@(private = "file")
internal_auth :: proc(env: ^Pending_Env) -> contracts.Auth_Context {
	return contracts.Auth_Context{kind = .Internal_User, user_id = env.user_id}
}

@(private = "file")
pending_event_wake :: proc(env: ^Pending_Env, id: string) -> eventinbox.Notice_Dispatch {
	return app.event_inbox_notice(&env.graph, env.user_id, id, domain.Event_Notice_Target{instance_id = id}, 1, true)
}

@(test)
test_message_wakes_a_coordinator_on_a_drained_cloud_bridge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c94-message-wake")
	defer pending_env_close(env)
	if !ok do return
	d, dok := pending_drained_coordinator(t, env)
	if !dok do return
	fact := agent_service.agent_liveness(&env.graph.agents, pending_instance(env, d.coordinator))
	testing.expectf(t, fact.state == .Exited && fact.reason == .container_stopped, "drained coordinator exited: %v", fact)
	kicks := pending_kicks(env)
	res := pending_message(env, d, "wake up")
	testing.expectf(t, res.status == 201, "message: %d %s", res.status, res.body)
	testing.expect_value(t, pending_of(env, d.coordinator), "remote_start")
	testing.expect_value(t, pending_kicks(env), kicks + 1)
	testing.expect_value(t, pending_record(env).state, domain.Remote_Bridge_State.Starting)
	row := pending_instance(env, d.coordinator)
	testing.expectf(t, row.runtime_status == "stopped" && row.status_message == agent_service.CONTAINER_STOPPED_STATUS && row.run_count == 1, "the evidence stays on the row: %s %s run=%d", row.runtime_status, row.status_message, row.run_count)
	// An event for the sleeping coordinator counts as started (the inbox does not
	// retry every 5 s) and records nothing new.
	testing.expect_value(t, pending_event_wake(env, d.coordinator), eventinbox.Notice_Dispatch.Sent)
	testing.expect_value(t, pending_kicks(env), kicks + 1)
	testing.expect_value(t, pending_of(env, d.coordinator), "remote_start")
	// The bridge starts, connects, reports: the coordinator launches (run 2) then.
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	testing.expect_value(t, pending_launches(env, d.coordinator), 1) // not at hello
	testing.expect_value(t, pending_report(env, gen).code, domain.Error_Code.None)
	testing.expect_value(t, pending_launches(env, d.coordinator), 2)
	testing.expect_value(t, pending_of(env, d.coordinator), "")
	launched := pending_instance(env, d.coordinator)
	testing.expectf(t, launched.run_count == 2 && launched.runtime_status == "launching" && launched.status_message == "", "relaunched: run=%d status=%s msg=%s", launched.run_count, launched.runtime_status, launched.status_message)
	// The message is there for the relaunched coordinator to read.
	got := pending_call(env, "GET", fmt.tprintf("/api/v1/chats/%s/messages", d.conversation_id), "")
	testing.expectf(t, got.status == 200 && strings.contains(got.body, "wake up"), "message stored: %d %s", got.status, got.body)
}

@(test)
test_automatic_wake_of_a_user_stopped_cloud_coordinator_records_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c94-user-stopped")
	defer pending_env_close(env)
	if !ok do return
	d, dok := pending_drained_coordinator(t, env)
	if !dok do return
	testing.expect(t, sqlite.exec(&env.graph.db, fmt.tprintf("UPDATE agent_instances SET stopped_by = '%s' WHERE agent_instance_id = '%s';", agent_service.STOPPED_BY_USER, d.coordinator)), "the owner stopped it")
	kicks := pending_kicks(env)
	for reason in ([]agent_service.Start_Reason{.Coordinator_Wake, .Event_Wake}) {
		_, _, started, err := agent_service.start(&env.graph.agents, internal_auth(env), d.coordinator, {if_live = .Refuse, reason = reason})
		testing.expectf(t, !started && err.code == .Conflict && strings.contains(err.details_json, `"code":"user_stopped"`), "%v refused: %v %s", reason, err.code, err.details_json)
	}
	testing.expect_value(t, pending_event_wake(env, d.coordinator), eventinbox.Notice_Dispatch.Stopped_By_User)
	testing.expect_value(t, pending_of(env, d.coordinator), "")
	testing.expect_value(t, pending_kicks(env), kicks)
	testing.expect_value(t, pending_instance(env, d.coordinator).stopped_by, agent_service.STOPPED_BY_USER)
	// The owner's own message supersedes the stop, as their Start does.
	res := pending_message(env, d, "back to work")
	testing.expectf(t, res.status == 201, "message: %d %s", res.status, res.body)
	testing.expect_value(t, pending_of(env, d.coordinator), "remote_start")
	testing.expect_value(t, pending_instance(env, d.coordinator).stopped_by, "")
	testing.expect_value(t, pending_kicks(env), kicks + 1)
}

@(test)
test_user_stop_between_record_and_launch_cancels_the_wake :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c94-stop-cancels")
	defer pending_env_close(env)
	if !ok do return
	d, dok := pending_drained_coordinator(t, env)
	if !dok do return
	res := pending_message(env, d, "wake up")
	testing.expectf(t, res.status == 201, "message: %d %s", res.status, res.body)
	testing.expect_value(t, pending_of(env, d.coordinator), "remote_start")
	stop := pending_call(env, "POST", fmt.tprintf("/api/v1/agent-instances/%s/stop", d.coordinator), "")
	testing.expectf(t, stop.status == 202, "stop: %d %s", stop.status, stop.body)
	testing.expect_value(t, pending_of(env, d.coordinator), "")
	testing.expect_value(t, pending_instance(env, d.coordinator).stopped_by, agent_service.STOPPED_BY_USER)
	pending_run_jobs(env)
	gen := pending_hello(t, env)
	_ = pending_report(env, gen)
	_ = agent_service.sweep_pending_starts(&env.graph.agents)
	testing.expect_value(t, pending_launches(env, d.coordinator), 1) // only the first run
	testing.expect_value(t, pending_instance(env, d.coordinator).run_count, 1)
}

@(private = "file")
Refusing :: struct {reason: string}

@(private = "file")
refusing_admission :: proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {
	return {ok = false, reason = (^Refusing)(ctx).reason}
}

@(test)
test_message_wake_over_the_limit_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env, ok := pending_env(t, "c94-over-limit")
	defer pending_env_close(env)
	if !ok do return
	d, dok := pending_drained_coordinator(t, env)
	if !dok do return
	kicks := pending_kicks(env)
	refusing := Refusing{}
	rb.with_admission_check(&env.graph.remote_bridges, refusing_admission, &refusing)
	cases := [][2]string{{rb.ADMISSION_LIMIT_REACHED, "remote_limit_reached"}, {rb.ADMISSION_PAUSED, "remote_paused"}}
	for c in cases {
		refusing.reason = c[0]
		res := pending_message(env, d, "over the limit")
		testing.expectf(t, res.status == 409 && strings.contains(res.body, c[1]), "%s: message wake refused: %d %s", c[0], res.status, res.body)
		for reason in ([]agent_service.Start_Reason{.Event_Wake, .Coordinator_Wake, .Chain_Message}) {
			_, _, started, err := agent_service.start(&env.graph.agents, internal_auth(env), d.coordinator, {if_live = .Refuse, reason = reason})
			testing.expectf(t, !started && err.code == .Conflict && strings.contains(err.details_json, c[1]), "%v %s: refused, got %v %s", reason, c[0], err.code, err.details_json)
		}
		testing.expect_value(t, pending_event_wake(env, d.coordinator), eventinbox.Notice_Dispatch.Rejected)
	}
	testing.expect_value(t, pending_of(env, d.coordinator), "")
	testing.expect_value(t, pending_kicks(env), kicks)
	testing.expect_value(t, pending_record(env).state, domain.Remote_Bridge_State.Sleeping)
}
