package http

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import bridge_service "odin_test:hub/service/bridge"
import delivery "odin_test:hub/service/delivery"
import events "odin_test:hub/service/events"
import project_service "odin_test:hub/service/project"
import user_service "odin_test:hub/service/user"
import jsonx "odin_test:lib/jsonx"

// Phase 3 cross-bridge agent runs on the Hub (agent_run_handlers.odin): the relay is
// stateless (no row, no write), agent-only and owner-checked; an exit report wakes the
// CALLER's bridge (inst.bridge_id) and routes a durable shell_run notice that is quiet
// for a user-stopped agent and is written even while the caller's bridge is offline.
// Real SQLite schema, auth, bridge and agent services; only the WS sends are faked.

@(private = "file")
_ar_mu: sync.Mutex // the relay seams are package globals

@(private = "file")
AR_Sent :: struct {
	bridge_id, body: string,
}

@(private = "file")
_ar_sent: [dynamic]AR_Sent

@(private = "file")
_ar_wakes: [dynamic]AR_Sent

@(private = "file")
_ar_relay_offline, _ar_wake_offline: bool

@(private = "file")
_ar_prev_relay: type_of(agent_run_relay_send)

@(private = "file")
_ar_prev_wake: type_of(agent_run_wake_send)

@(private = "file")
_ar_refusal: string // when set, the target answers with this error object

@(private = "file")
AR_Fixture :: struct {
	base:                         ^MQ_HTTP_Base,
	caller, target, alien:      string,
	pd_impl:                      sqlite.Pipeline_Delivery_Repo_SQLite,
	ob_impl:                      sqlite.Event_Outbox_Repo_SQLite,
	repos:                        iface.Repositories,
	factory_impl:                 sqlite.SQLite_Unit_Of_Work_Factory,
	factory:                      iface.Unit_Of_Work_Factory,
	h:                            Bridge_Handlers,
}

@(private = "file")
_ar_fake_relay :: proc(h: ^Bridge_Handlers, command: project_service.Runtime_Command, timeout_ms: int) -> (string, bool, domain.Domain_Error) {
	append(&_ar_sent, AR_Sent{strings.clone(command.bridge_id), strings.clone(command.body_json)})
	if _ar_relay_offline do return "", false, domain.domain_error(.Bridge_Offline, "bridge is offline")
	run_id := jsonx.extract_string(command.body_json, "run_id", allocator = context.temp_allocator)
	reply := fmt.tprintf(`{{"type":"agent_run_result","command_id":"%s","ok":true,"data":{{"run_id":"%s","status":"running","bridge_id":"%s"}}}}`, command.command_id, run_id, command.bridge_id)
	if _ar_refusal != "" do reply = fmt.tprintf(`{{"type":"agent_run_result","command_id":"%s","ok":false,"error":%s}}`, command.command_id, _ar_refusal)
	return strings.clone(reply, runtime.default_allocator()), true, {}
}

@(private = "file")
_ar_fake_wake :: proc(h: ^Bridge_Handlers, command: project_service.Runtime_Command) -> bool {
	if _ar_wake_offline do return false
	append(&_ar_wakes, AR_Sent{strings.clone(command.bridge_id), strings.clone(command.body_json)})
	return true
}

@(private = "file")
_ar_enroll :: proc(t: ^testing.T, f: ^AR_Fixture, owner, key, fingerprint: string) -> string {
	enrolled, ok, err := bridge_service.enroll_bridge_from_device_grant(&f.base.br_svc, {owner_user_id = owner, bridge_public_key = key, bridge_key_fingerprint = fingerprint, machine_hostname = "ar-test"})
	testing.expect(t, ok, err.message)
	return strings.clone(enrolled.bridge.bridge_id)
}

// _ar_open: caller bridge (the fixture's), a target bridge of the same owner, a bridge
// of another owner, and agent inst_ar living on the caller bridge.
@(private = "file")
_ar_open :: proc(t: ^testing.T, f: ^AR_Fixture, stopped_by := "") {
	sync.mutex_lock(&_ar_mu)
	_ar_sent = make([dynamic]AR_Sent)
	_ar_wakes = make([dynamic]AR_Sent)
	_ar_relay_offline, _ar_wake_offline, _ar_refusal = false, false, ""
	_ar_prev_relay, _ar_prev_wake = agent_run_relay_send, agent_run_wake_send
	agent_run_relay_send = _ar_fake_relay
	agent_run_wake_send = _ar_fake_wake

	f.base = mq_http_base_open(t)
	f.caller = f.base.bridge_id
	f.target = _ar_enroll(t, f, f.base.owner_user_id, "04ccdd", "cccc dddd eeee ffff")
	other, ok, _ := user_service.ensure_user_from_auth(&f.base.us_svc, "mallory", "", "", true)
	testing.expect(t, ok, "second owner")
	f.alien = _ar_enroll(t, f, string(other.user_id), "04eeff", "eeee ffff 0000 1111")
	// The delivery pipeline needs a capable caller bridge.
	testing.expect(t, sqlite.exec(&f.base.conn, fmt.tprintf(`UPDATE bridges SET capabilities_json='{{"features":["event_pipeline_v1"]}}' WHERE bridge_id='%s';`, f.caller)))
	inst := domain.Agent_Instance{
		agent_instance_id = "inst_ar", owner_user_id = domain.User_ID(f.base.owner_user_id),
		bridge_id = f.caller, runtime_status = "running", launch_epoch = "epoch", stopped_by = stopped_by,
	}
	_, saved, err := iface.agent_save_instance(&f.base.ag_repo, inst)
	testing.expect(t, saved, err.message)

	f.repos = iface.Repositories{
		pipeline_deliveries = sqlite.new_pipeline_delivery_repository(&f.pd_impl, &f.base.conn),
		event_outbox = sqlite.new_event_outbox_repository(&f.ob_impl, &f.base.conn),
	}
	f.factory = sqlite.new_unit_of_work_factory(&f.factory_impl, &f.base.conn, &f.repos)
	f.h = Bridge_Handlers{
		auth = &f.base.auth_svc, bridges = &f.base.br_svc, agents = &f.base.ag_svc, uow_factory = &f.factory,
		delivery = delivery.new_service(&f.factory, &f.base.br_repo, nil, nil, &f.base.clock, &f.base.ids, {}),
	}
}

@(private = "file")
_ar_close :: proc(f: ^AR_Fixture) {
	agent_run_relay_send, agent_run_wake_send = _ar_prev_relay, _ar_prev_wake
	mq_http_base_close(f.base)
	sync.mutex_unlock(&_ar_mu)
}

@(private = "file")
_ar_run_id :: proc(bridge_id: string) -> string {
	return fmt.tprintf("run_%s_0123456789ab", contracts.agent_run_bridge_hex(bridge_id, context.temp_allocator))
}

// _ar_req: an agent's request (bridge credential + instance token), as the caller bridge sends it.
@(private = "file")
_ar_req :: proc(f: ^AR_Fixture, method, path: string, body := "", query := "", token := "hit_inst_ar~epoch") -> Request {
	headers := make([]contracts.HTTP_Header, 2, context.temp_allocator)
	headers[0] = {name = "Authorization", value = fmt.tprintf("Bearer %s", f.base.bridge_token)}
	headers[1] = {name = "X-Heimdall-Instance-Token", value = token}
	return Request{method = method, path = path, query = query, body = body, request_id = "req_ar", remote_addr = "127.0.0.1:4444", headers = headers}
}

@(private = "file")
_ar_count :: proc(f: ^AR_Fixture, query: string) -> int {
	n, _ := sqlite.scalar_count(&f.base.conn, query)
	return n
}

@(private = "file")
_ar_arena :: proc() -> virtual.Arena { a: virtual.Arena; _ = virtual.arena_init_growing(&a); return a }

@(test)
agent_run_relay_forwards_start_status_log_kill_background_without_writes :: proc(t: ^testing.T) {
	arena := _ar_arena(); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena); context.temp_allocator = context.allocator
	f: AR_Fixture; _ar_open(t, &f); defer _ar_close(&f)
	run := _ar_run_id(f.target)
	base := fmt.tprintf("/api/v1/bridges/%s/agent-runs", f.target)
	// Warm the auth path once so the write counter only sees the relay.
	_ = agent_run_status_handler(&f.h, _ar_req(&f, "GET", fmt.tprintf("%s/%s/status", base, run)))
	clear(&_ar_sent)
	before := _ar_count(&f, "SELECT total_changes();")

	start := fmt.tprintf(`{{"run_id":"%s","enc_spec":"vault:v2:0123456789abcdef:e1:AQID","label":"build","background":true,"run_timeout_ms":60000}}`, run)
	r := agent_run_start_handler(&f.h, _ar_req(&f, "POST", base, start))
	testing.expect_value(t, r.status, 200)
	testing.expect(t, strings.contains(r.body, run), r.body)
	r = agent_run_status_handler(&f.h, _ar_req(&f, "GET", fmt.tprintf("%s/%s/status", base, run)))
	testing.expect_value(t, r.status, 200)
	r = agent_run_log_handler(&f.h, _ar_req(&f, "GET", fmt.tprintf("%s/%s/log", base, run), query = "tail=999999&grep=error&threshold=200"))
	testing.expect_value(t, r.status, 200)
	r = agent_run_kill_handler(&f.h, _ar_req(&f, "DELETE", fmt.tprintf("%s/%s", base, run)))
	testing.expect_value(t, r.status, 200)
	r = agent_run_background_handler(&f.h, _ar_req(&f, "POST", fmt.tprintf("%s/%s/background", base, run)))
	testing.expect_value(t, r.status, 200)

	types := []string{contracts.AGENT_RUN_START_COMMAND, contracts.AGENT_RUN_STATUS_COMMAND, contracts.AGENT_RUN_LOG_COMMAND, contracts.AGENT_RUN_KILL_COMMAND, contracts.AGENT_RUN_BACKGROUND_COMMAND}
	if testing.expect_value(t, len(_ar_sent), len(types)) {
		for want, i in types {
			sent := _ar_sent[i]
			testing.expect_value(t, sent.bridge_id, f.target)
			testing.expect(t, strings.contains(sent.body, fmt.tprintf(`"type":"%s"`, want)), sent.body)
			// The agent is always the authenticated caller, never a body field.
			testing.expect(t, strings.contains(sent.body, `"agent_instance_id":"inst_ar"`), sent.body)
			testing.expect(t, strings.contains(sent.body, fmt.tprintf(`"run_id":"%s"`, run)), sent.body)
		}
		testing.expect(t, strings.contains(_ar_sent[0].body, `"enc_spec":"vault:v2:`) && strings.contains(_ar_sent[0].body, `"run_timeout_ms":60000`), _ar_sent[0].body)
		testing.expect(t, strings.contains(_ar_sent[2].body, `"tail":10000`) && strings.contains(_ar_sent[2].body, `"grep":"error"`), _ar_sent[2].body)
	}
	// Stateless: no shell_sessions row and no SQLite write at all.
	testing.expect_value(t, _ar_count(&f, "SELECT count(*) FROM shell_sessions;"), 0)
	testing.expect_value(t, _ar_count(&f, "SELECT total_changes();"), before)
}

@(test)
agent_run_relay_refuses_non_agents_foreign_bridges_and_misrouted_runs :: proc(t: ^testing.T) {
	arena := _ar_arena(); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena); context.temp_allocator = context.allocator
	f: AR_Fixture; _ar_open(t, &f); defer _ar_close(&f)
	run := _ar_run_id(f.target)

	// A user session is not an agent.
	user := mq_http_req(f.base, fmt.tprintf("/api/v1/bridges/%s/agent-runs/%s/status", f.target, run), "")
	user.method = "GET"
	testing.expect_value(t, agent_run_status_handler(&f.h, user).status, 403)
	// A forged instance token.
	testing.expect_value(t, agent_run_status_handler(&f.h, _ar_req(&f, "GET", fmt.tprintf("/api/v1/bridges/%s/agent-runs/%s/status", f.target, run), token = "hit_inst_ar~forged")).status, 403)
	// Another owner's bridge does not exist for this agent.
	alien := _ar_run_id(f.alien)
	r := agent_run_status_handler(&f.h, _ar_req(&f, "GET", fmt.tprintf("/api/v1/bridges/%s/agent-runs/%s/status", f.alien, alien)))
	testing.expect(t, r.status == 403 || r.status == 404, r.body)
	// A run id naming another bridge is not on this one.
	r = agent_run_kill_handler(&f.h, _ar_req(&f, "DELETE", fmt.tprintf("/api/v1/bridges/%s/agent-runs/%s", f.target, _ar_run_id(f.caller))))
	testing.expect_value(t, r.status, 404)
	// Start needs a sealed spec and a run id for the target.
	base := fmt.tprintf("/api/v1/bridges/%s/agent-runs", f.target)
	r = agent_run_start_handler(&f.h, _ar_req(&f, "POST", base, fmt.tprintf(`{{"run_id":"%s","enc_spec":"echo hi"}}`, run)))
	testing.expect_value(t, r.status, 400)
	r = agent_run_start_handler(&f.h, _ar_req(&f, "POST", base, fmt.tprintf(`{{"run_id":"%s","enc_spec":"vault:v2:0123456789abcdef:e1:AQID"}}`, _ar_run_id(f.caller))))
	testing.expect_value(t, r.status, 400)
	testing.expect_value(t, len(_ar_sent), 0)

	// Offline target: a recoverable bridge_offline.
	_ar_relay_offline = true
	r = agent_run_status_handler(&f.h, _ar_req(&f, "GET", fmt.tprintf("%s/%s/status", base, run)))
	testing.expect_value(t, r.status, 409)
	testing.expect(t, strings.contains(r.body, "bridge_offline"), r.body)
	// The target's refusal keeps its code and cause.
	_ar_relay_offline = false
	_ar_refusal = `{"code":"conflict","cause":"stale_boot_id","message":"the bridge restarted"}`
	r = agent_run_start_handler(&f.h, _ar_req(&f, "POST", base, fmt.tprintf(`{{"run_id":"%s","enc_spec":"vault:v2:0123456789abcdef:e1:AQID"}}`, run)))
	testing.expect_value(t, r.status, 409)
	testing.expect(t, strings.contains(r.body, "stale_boot_id"), r.body)
	testing.expect_value(t, _ar_count(&f, "SELECT count(*) FROM shell_sessions;"), 0)
}

@(private = "file")
_ar_exited :: proc(run_id: string, notify: bool, status := "exited", agent := "inst_ar") -> string {
	return fmt.tprintf(`{{"type":"agent_run_exited","run_id":"%s","session_id":"%s","agent_instance_id":"%s","status":"%s","exit_code":3,"finished_unix_ms":1,"notify_on_exit":%v,"remote":true}}`, run_id, run_id, agent, status, notify)
}

@(private = "file")
_ar_apply :: proc(h: ^Bridge_Handlers, bridge_id, owner, text: string) -> Agent_Run_Exited_Outcome {
	outcome, _ := agent_run_exited_apply(h, bridge_id, owner, text)
	return outcome
}

@(private = "file")
_ar_notices :: proc(f: ^AR_Fixture, bridge_id: string, extra := "") -> int {
	return _ar_count(f, fmt.tprintf(`SELECT count(*) FROM event_outbox WHERE subject='dlv.%s.%s.notice' AND envelope_json LIKE '%%"line":"shell_run"%%' AND envelope_json LIKE '%%"run_status":"exited"%%' AND envelope_json LIKE '%%"exit_code":3%%' %s;`, f.base.owner_user_id, bridge_id, extra))
}

@(test)
agent_run_exited_wakes_the_callers_bridge_and_routes_a_durable_notice :: proc(t: ^testing.T) {
	arena := _ar_arena(); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena); context.temp_allocator = context.allocator
	f: AR_Fixture; _ar_open(t, &f); defer _ar_close(&f)
	run := _ar_run_id(f.target)

	// The TARGET reports; the wake and the notice go to the agent's own bridge.
	testing.expect_value(t, _ar_apply(&f.h, f.target, "", _ar_exited(run, true)), Agent_Run_Exited_Outcome.Applied)
	if testing.expect_value(t, len(_ar_wakes), 1) {
		testing.expect_value(t, _ar_wakes[0].bridge_id, f.caller)
		testing.expect(t, strings.contains(_ar_wakes[0].body, `"type":"agent_run_wait_wake"`) && strings.contains(_ar_wakes[0].body, run), _ar_wakes[0].body)
		testing.expect(t, strings.contains(_ar_wakes[0].body, fmt.tprintf(`"target_bridge_id":"%s"`, f.target)), _ar_wakes[0].body)
	}
	testing.expect_value(t, _ar_notices(&f, f.caller, `AND envelope_json NOT LIKE '%"quiet"%'`), 1)
	testing.expect_value(t, _ar_count(&f, fmt.tprintf(`SELECT count(*) FROM pipeline_deliveries WHERE bridge_id='%s' AND agent_instance_id='inst_ar' AND kind='notice' AND ref='%s';`, f.caller, run)), 1)
	testing.expect_value(t, _ar_notices(&f, f.target), 0)

	// The caller's bridge is offline: no waiter to wake, but the notice is still
	// written durably (the pipeline retries it when the bridge reconnects).
	_ar_wake_offline = true
	run2 := fmt.tprintf("run_%s_0000000000ff", contracts.agent_run_bridge_hex(f.target, context.temp_allocator))
	testing.expect_value(t, _ar_apply(&f.h, f.target, f.base.owner_user_id, _ar_exited(run2, true)), Agent_Run_Exited_Outcome.Applied)
	testing.expect_value(t, _ar_notices(&f, f.caller), 2)

	// A foreground run the caller still waits on: wake only, no notice.
	_ar_wake_offline = false
	run3 := fmt.tprintf("run_%s_00000000aaaa", contracts.agent_run_bridge_hex(f.target, context.temp_allocator))
	testing.expect_value(t, _ar_apply(&f.h, f.target, "", _ar_exited(run3, false)), Agent_Run_Exited_Outcome.Applied)
	testing.expect_value(t, len(_ar_wakes), 2)
	testing.expect_value(t, _ar_notices(&f, f.caller), 2)
	testing.expect_value(t, _ar_count(&f, "SELECT count(*) FROM shell_sessions;"), 0)
}

@(test)
agent_run_exited_never_starts_a_user_stopped_agent :: proc(t: ^testing.T) {
	arena := _ar_arena(); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena); context.temp_allocator = context.allocator
	f: AR_Fixture; _ar_open(t, &f, stopped_by = "user"); defer _ar_close(&f)
	run := _ar_run_id(f.target)
	testing.expect_value(t, _ar_apply(&f.h, f.target, "", _ar_exited(run, true)), Agent_Run_Exited_Outcome.Applied)
	testing.expect_value(t, _ar_notices(&f, f.caller, `AND envelope_json LIKE '%"quiet":true%'`), 1)
}

@(test)
agent_run_exited_refuses_reports_a_bridge_may_not_make :: proc(t: ^testing.T) {
	arena := _ar_arena(); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena); context.temp_allocator = context.allocator
	f: AR_Fixture; _ar_open(t, &f); defer _ar_close(&f)
	run := _ar_run_id(f.target)
	// A run that names another bridge.
	testing.expect_value(t, _ar_apply(&f.h, f.caller, "", _ar_exited(run, true)), Agent_Run_Exited_Outcome.Invalid)
	// Another owner's bridge reporting for this owner's agent.
	testing.expect_value(t, _ar_apply(&f.h, f.alien, "", _ar_exited(_ar_run_id(f.alien), true)), Agent_Run_Exited_Outcome.Invalid)
	// Not an end state, unknown status, malformed.
	testing.expect_value(t, _ar_apply(&f.h, f.target, "", _ar_exited(run, true, status = "running")), Agent_Run_Exited_Outcome.Invalid)
	testing.expect_value(t, _ar_apply(&f.h, f.target, "", _ar_exited(run, true, status = "exploded")), Agent_Run_Exited_Outcome.Invalid)
	testing.expect_value(t, _ar_apply(&f.h, f.target, "", `{"type":"agent_run_exited"`), Agent_Run_Exited_Outcome.Invalid)
	// An agent that no longer exists: nothing to do.
	testing.expect_value(t, _ar_apply(&f.h, f.target, "", _ar_exited(run, true, agent = "inst_gone")), Agent_Run_Exited_Outcome.Ignored)
	testing.expect_value(t, len(_ar_wakes), 0)
	testing.expect_value(t, _ar_count(&f, "SELECT count(*) FROM event_outbox;"), 0)
}

// F1: the target drops its on-disk report only on the Hub's ack, and the Hub never
// acks a report whose notice it could not write; a re-sent report is not a second notice.
@(test)
agent_run_exited_is_acked_only_once_handled_and_replays_do_not_duplicate :: proc(t: ^testing.T) {
	arena := _ar_arena(); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena); context.temp_allocator = context.allocator
	f: AR_Fixture; _ar_open(t, &f); defer _ar_close(&f)
	run := _ar_run_id(f.target)

	// The notice cannot be written (the pipeline refuses the caller's bridge): Failed,
	// no row, and no ack, so the target keeps the report and re-sends it.
	testing.expect(t, sqlite.exec(&f.base.conn, fmt.tprintf(`UPDATE bridges SET capabilities_json='' WHERE bridge_id='%s';`, f.caller)))
	outcome, run_id := agent_run_exited_apply(&f.h, f.target, "", _ar_exited(run, true))
	testing.expect_value(t, outcome, Agent_Run_Exited_Outcome.Failed)
	testing.expect_value(t, run_id, run)
	testing.expect_value(t, agent_run_exited_ack_frame(outcome, run_id), "")
	testing.expect_value(t, _ar_count(&f, "SELECT count(*) FROM pipeline_deliveries;"), 0)

	// The re-send after recovery is applied and acked.
	testing.expect(t, sqlite.exec(&f.base.conn, fmt.tprintf(`UPDATE bridges SET capabilities_json='{{"features":["event_pipeline_v1"]}}' WHERE bridge_id='%s';`, f.caller)))
	outcome, run_id = agent_run_exited_apply(&f.h, f.target, "", _ar_exited(run, true))
	testing.expect_value(t, outcome, Agent_Run_Exited_Outcome.Applied)
	ack := agent_run_exited_ack_frame(outcome, run_id)
	wire: contracts.Agent_Run_Exited_Ack_Wire
	testing.expect(t, json.unmarshal_string(ack, &wire, allocator = context.temp_allocator) == nil, ack)
	testing.expect(t, wire.type == contracts.AGENT_RUN_EXITED_ACK_COMMAND && wire.run_id == run && wire.command_id != "", ack)
	testing.expect_value(t, _ar_notices(&f, f.caller), 1)

	// Its ack was lost and the target re-sends: acked again, still one notice.
	outcome, _ = agent_run_exited_apply(&f.h, f.target, "", _ar_exited(run, true))
	testing.expect_value(t, outcome, Agent_Run_Exited_Outcome.Applied)
	testing.expect_value(t, _ar_notices(&f, f.caller), 1)
	testing.expect_value(t, _ar_count(&f, "SELECT count(*) FROM pipeline_deliveries;"), 1)

	// Final refusals are acked too (they would never be accepted); an unreadable frame cannot be.
	outcome, run_id = agent_run_exited_apply(&f.h, f.target, "", _ar_exited(run, true, status = "running"))
	testing.expect_value(t, outcome, Agent_Run_Exited_Outcome.Invalid)
	testing.expect(t, agent_run_exited_ack_frame(outcome, run_id) != "")
	outcome, run_id = agent_run_exited_apply(&f.h, f.target, "", _ar_exited(run, true, agent = "inst_gone"))
	testing.expect_value(t, outcome, Agent_Run_Exited_Outcome.Ignored)
	testing.expect(t, agent_run_exited_ack_frame(outcome, run_id) != "")
	outcome, run_id = agent_run_exited_apply(&f.h, f.target, "", `{"type":"agent_run_exited"`)
	testing.expect_value(t, agent_run_exited_ack_frame(outcome, run_id), "")
}

// ---- agent_run_event: display-only lifecycle rows (Phase 6) ---------------------------

@(private = "file")
AR_Peer :: struct { listener, peer, socket: net.TCP_Socket }

@(private = "file")
_ar_peer_open :: proc(t: ^testing.T) -> (p: AR_Peer, ok: bool) {
	listener, lerr := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, lerr == nil) do return
	p.listener = listener
	endpoint, _ := net.bound_endpoint(listener)
	peer, derr := net.dial_tcp(endpoint)
	if !testing.expect(t, derr == nil) do return
	p.peer = peer
	socket, _, aerr := net.accept_tcp(listener)
	if !testing.expect(t, aerr == nil) do return
	p.socket = socket
	_ = net.set_option(peer, .Receive_Timeout, 200 * time.Millisecond)
	return p, true
}

@(private = "file")
_ar_peer_close :: proc(p: AR_Peer) {
	net.close(p.socket); net.close(p.peer); net.close(p.listener)
}

// _ar_peer_read returns everything the bus wrote to this user socket so far.
@(private = "file")
_ar_peer_read :: proc(p: AR_Peer) -> string {
	b := strings.builder_make(context.temp_allocator)
	buf: [4096]byte
	for {
		n, err := net.recv_tcp(p.peer, buf[:])
		if err != nil || n <= 0 do break
		strings.write_bytes(&b, buf[:n])
	}
	return strings.to_string(b)
}

@(private = "file")
_ar_event :: proc(run_id, bridge_id: string, phase := "started", status := "running", agent := "inst_ar", summary := "make test", extra := "") -> string {
	return fmt.tprintf(`{{"type":"agent_run_event","phase":"%s","run_id":"%s","agent_instance_id":"%s","bridge_id":"%s","status":"%s","summary":"%s","started_unix_ms":5%s}}`, phase, run_id, agent, bridge_id, status, summary, extra)
}

@(test)
agent_run_events_fan_out_to_the_owner_only_with_no_writes :: proc(t: ^testing.T) {
	arena := _ar_arena(); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena); context.temp_allocator = context.allocator
	f: AR_Fixture; _ar_open(t, &f); defer _ar_close(&f)
	owner_peer, ok := _ar_peer_open(t); if !ok do return
	defer _ar_peer_close(owner_peer)
	alien_peer, ok2 := _ar_peer_open(t); if !ok2 do return
	defer _ar_peer_close(alien_peer)
	bus: events.User_Event_Bus
	defer events.user_ws_bus_destroy(&bus)
	owner_slot := events.user_ws_add(&bus, f.base.owner_user_id, owner_peer.socket)
	alien_slot := events.user_ws_add(&bus, "mallory", alien_peer.socket)
	if !testing.expect(t, owner_slot >= 0 && alien_slot >= 0) do return
	defer events.user_ws_remove(&bus, owner_slot)
	defer events.user_ws_remove(&bus, alien_slot)
	f.h.event_bus = &bus
	// Warm the auth path so the write counter only sees the event paths.
	_ = agent_run_status_handler(&f.h, _ar_req(&f, "GET", fmt.tprintf("/api/v1/bridges/%s/agent-runs/%s/status", f.target, _ar_run_id(f.target))))
	before := _ar_count(&f, "SELECT total_changes();")

	// 1. A local run on the agent's own bridge: started, then exited.
	local := _ar_run_id(f.caller)
	testing.expect(t, agent_run_event_from_bridge(&f.h, f.caller, "", _ar_event(local, f.caller)), "a local start is published")
	testing.expect(t, agent_run_event_from_bridge(&f.h, f.caller, f.base.owner_user_id,
		_ar_event(local, f.caller, phase = "exited", status = "exited", extra = `,"finished_unix_ms":9,"exit_code":0`)), "a local exit is published")
	testing.expect_value(t, bus.stream_seqs[owner_slot], u64(2))

	// 2. Frames a bridge may not send are dropped silently (no answer, no fan-out).
	refused := []struct { bridge, text, why: string }{
		{f.target, _ar_event(local, f.target), "a run id naming another bridge"},
		{f.target, _ar_event(_ar_run_id(f.target), f.target), "an agent the sending bridge does not host"},
		{f.alien, _ar_event(_ar_run_id(f.alien), f.alien), "an agent of another owner"},
		{f.caller, _ar_event(local, f.caller, extra = `,"remote":true`), "a relayed run (the Hub reports those)"},
		{f.caller, _ar_event(local, f.caller, status = "exited"), "a start that is not running"},
		{f.caller, _ar_event(local, f.caller, phase = "exited"), "an exit that is still running"},
		{f.caller, _ar_event(local, f.caller, phase = "output"), "an unknown phase"},
		{f.caller, _ar_event(local, f.caller, summary = strings.repeat("x", contracts.AGENT_RUN_EVENT_SUMMARY_MAX + 1, context.temp_allocator)), "an unbounded summary"},
		{f.caller, _ar_event(local, f.caller, agent = "inst_missing"), "an unknown agent"},
		{f.caller, `{"type":"agent_run_event"`, "malformed JSON"},
	}
	for r in refused do testing.expectf(t, !agent_run_event_from_bridge(&f.h, r.bridge, "", r.text), "refused: %s", r.why)
	testing.expect_value(t, bus.stream_seqs[owner_slot], u64(2))

	// 3. A relayed run: the Hub emits started on a successful relay and exited on the
	//    target's report, with the label only (the sealed cmd never appears).
	remote := _ar_run_id(f.target)
	base := fmt.tprintf("/api/v1/bridges/%s/agent-runs", f.target)
	r := agent_run_start_handler(&f.h, _ar_req(&f, "POST", base, fmt.tprintf(`{{"run_id":"%s","enc_spec":"vault:v2:0123456789abcdef:e1:AQID","label":"build"}}`, remote)))
	testing.expect_value(t, r.status, 200)
	testing.expect_value(t, _ar_apply(&f.h, f.target, "", _ar_exited(remote, false)), Agent_Run_Exited_Outcome.Applied)
	testing.expect_value(t, bus.stream_seqs[owner_slot], u64(4))
	// A refused relayed start shows nothing.
	_ar_refusal = `{"code":"conflict","cause":"stale_boot_id","message":"the bridge restarted"}`
	r = agent_run_start_handler(&f.h, _ar_req(&f, "POST", base, fmt.tprintf(`{{"run_id":"%s","enc_spec":"vault:v2:0123456789abcdef:e1:AQID"}}`, remote)))
	testing.expect_value(t, r.status, 409)
	testing.expect_value(t, bus.stream_seqs[owner_slot], u64(4))

	wire := _ar_peer_read(owner_peer)
	testing.expect_value(t, strings.count(wire, `"type":"agent_run_event"`), 4)
	testing.expect(t, strings.contains(wire, fmt.tprintf(`"run_id":"%s"`, local)) && strings.contains(wire, `"summary":"make test"`), wire)
	testing.expect(t, strings.contains(wire, fmt.tprintf(`"phase":"started","run_id":"%s"`, remote)) && strings.contains(wire, `"summary":"build"`) && strings.contains(wire, `"remote":true`), wire)
	testing.expect(t, strings.contains(wire, fmt.tprintf(`"phase":"exited","run_id":"%s"`, remote)) && strings.contains(wire, `"exit_code":3`), wire)
	testing.expect(t, !strings.contains(wire, "vault:v2") && !strings.contains(wire, "enc_spec"), "the sealed spec never reaches the UI")

	// Owner-scoped: the other user saw nothing. In memory only: no row was written.
	testing.expect_value(t, bus.stream_seqs[alien_slot], u64(0))
	testing.expect_value(t, len(_ar_peer_read(alien_peer)), 0)
	testing.expect_value(t, _ar_count(&f, "SELECT count(*) FROM shell_sessions;"), 0)
	testing.expect_value(t, _ar_count(&f, "SELECT total_changes();"), before)
}

// A bridge sends agent_run_event only to a Hub that advertises it in bridge_ready.
@(test)
agent_run_events_are_advertised_in_bridge_ready :: proc(t: ^testing.T) {
	payload := bridge_ready_payload("brg_a", 1, false)
	defer delete(payload)
	testing.expect(t, strings.contains(payload, `"` + contracts.BRIDGE_READY_AGENT_RUN_EVENTS + `":true`), payload)
}
