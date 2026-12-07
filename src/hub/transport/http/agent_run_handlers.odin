package http

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import bridge_service "odin_test:hub/service/bridge"
import bridge_runtime_service "odin_test:hub/service/bridge_runtime"
import delivery "odin_test:hub/service/delivery"
import events "odin_test:hub/service/events"
import project_service "odin_test:hub/service/project"

// Cross-bridge agent runs: the Hub's STATELESS relay (design art_18eee3f2f229fe9b,
// §2.3 B, Phase 3; wire in contracts/agent_run_wire.odin).
//
// An agent on bridge A runs a command on bridge B. Bridge A calls these routes with
// the agent's instance token; the Hub checks that the caller is an agent and that
// its owner owns bridge B (a READ), forwards one agent_run_* command over B's WS and
// returns B's answer. Nothing about the run is stored here: no shell_sessions row,
// no cache, no SQLite write. The run id names its bridge (run_<hex16>_<rand12>), so
// no lookup is ever needed, and B scopes every run to the agent_instance_id the Hub
// puts in the command, which comes from the token and never from the body.
//
//   POST   /api/v1/bridges/{bridge_id}/agent-runs                    start (sealed enc_spec)
//   GET    /api/v1/bridges/{bridge_id}/agent-runs/{run_id}/status    status
//   GET    /api/v1/bridges/{bridge_id}/agent-runs/{run_id}/log       ?tail&threshold&offset&limit&grep
//   DELETE /api/v1/bridges/{bridge_id}/agent-runs/{run_id}           kill
//   POST   /api/v1/bridges/{bridge_id}/agent-runs/{run_id}/background notify on exit
//
// When a relayed run ends, B sends agent_run_exited on its WS (agent_run_exited_apply):
// the Hub resolves the agent's HOST bridge (inst.bridge_id, never B), pushes a
// fire-and-forget agent_run_wait_wake there for a parked foreground wait and, when
// the run notifies on exit, routes a durable shell_run notice through the delivery
// pipeline (HEIM_DELIVER), which retries while that bridge is offline. A user-stopped
// agent is never started for it: the notice is marked quiet and waits in its inbox.
// The Hub then answers agent_run_exited_ack; until it does, the target keeps the
// report on disk and re-sends it, so a notice that could not be written (or a report
// lost to a crash or a dropped socket) is retried rather than lost.

AGENT_RUN_RELAY_START_TIMEOUT_MS   :: 30_000
AGENT_RUN_RELAY_READ_TIMEOUT_MS    :: 15_000
AGENT_RUN_RELAY_CONTROL_TIMEOUT_MS :: 10_000
AGENT_RUN_LABEL_MAX :: 200
AGENT_RUN_GREP_MAX  :: 256
AGENT_RUN_TAIL_MAX  :: 10_000
// The durable notice must outlive a bridge that is offline for a while.
AGENT_RUN_NOTICE_LIFETIME :: delivery.LIFETIME_FLOW

// ---- seams (tests replace them; production goes through the live registry) --------

// agent_run_relay_send forwards one command and waits for the target's reply (heap,
// runtime.default_allocator, owned by the caller).
agent_run_relay_send := proc(h: ^Bridge_Handlers, command: project_service.Runtime_Command, timeout_ms: int) -> (string, bool, domain.Domain_Error) {
	return bridge_runtime_service.send_runtime_command_wait(h.bridge_runtime_registry, command, timeout_ms)
}

// agent_run_wake_send pushes the fire-and-forget wake to the agent's host bridge.
agent_run_wake_send := proc(h: ^Bridge_Handlers, command: project_service.Runtime_Command) -> bool {
	if h.bridge_runtime_registry == nil do return false
	sent, _ := bridge_runtime_service.send_runtime_command(h.bridge_runtime_registry, command)
	return sent
}

// agent_run_notice_route writes the durable notice (delivery row + event_outbox, one
// transaction). Returns the delivery id.
agent_run_notice_route := proc(h: ^Bridge_Handlers, input: delivery.Route_Input) -> (string, domain.Domain_Error) {
	if h.delivery == nil || h.uow_factory == nil do return "", domain.domain_error(.Internal_Error, "delivery pipeline is not configured")
	uow, began, err := iface.unit_of_work_begin(h.uow_factory)
	if !began do return "", err
	// A re-sent report (its ack was lost) must not tell the agent twice while the
	// first notice is still on its way: run ids are unique, so the ref names it.
	repo := &uow.repos.pipeline_deliveries
	if open, found, open_err := repo.open_by_ref(repo.ctx, input.ref); open_err.code == .None && found {
		open := open
		defer domain.pipeline_delivery_destroy(&open)
		same := open.kind == input.kind && open.agent_instance_id == input.agent_instance_id
		id := strings.clone(open.delivery_id, context.temp_allocator)
		iface.unit_of_work_rollback(&uow)
		if same do return id, {}
		return "", domain.domain_error(.Conflict, "another delivery already uses this run id")
	}
	id, route_err := delivery.route(h.delivery, &uow, input)
	if route_err.code != .None {
		iface.unit_of_work_rollback(&uow)
		return "", route_err
	}
	if committed, commit_err := iface.unit_of_work_commit(&uow); !committed do return "", commit_err
	return id, {}
}

@(private = "file")
_agent_run_command_seq: u64 // atomic

@(private = "file")
_agent_run_command_id :: proc(prefix: string) -> string {
	n := sync.atomic_add(&_agent_run_command_seq, 1)
	return fmt.tprintf("%s%x_%x", prefix, time.to_unix_nanoseconds(time.now()), n)
}

// ---- REST relay --------------------------------------------------------------------

// _agent_run_caller authenticates an AGENT and checks its owner owns the target bridge.
// Only reads happen here (token verification, the bridge row).
@(private = "file")
_agent_run_caller :: proc(h: ^Bridge_Handlers, req: Request) -> (auth: contracts.Auth_Context, bridge_id: string, ok: bool, resp: Response) {
	a, authed, refusal := require_auth_any(h.auth, req)
	if !authed do return {}, "", false, refusal
	if a.kind != .Instance_Token || strings.trim_space(a.agent_instance_id) == "" {
		return {}, "", false, respond_error(domain.domain_error(.Forbidden, "agent runs are started and controlled by agents (instance token required)"), req.request_id)
	}
	id := path_part(req.path, 4)
	if id == "" do return {}, "", false, respond_error(domain.domain_error(.Validation_Failed, "bridge_id is required"), req.request_id)
	bridge, found, err := bridge_service.get_bridge(h.bridges, a, id)
	if !found do return {}, "", false, respond_error(err, req.request_id)
	domain.bridge_destroy(&bridge)
	return a, id, true, {}
}

// _agent_run_path_run_id reads {run_id} and checks it names {bridge_id}: a run of
// another bridge does not exist on this one, whatever the caller asks.
@(private = "file")
_agent_run_path_run_id :: proc(req: Request, bridge_id: string) -> (string, bool, Response) {
	run_id := path_part(req.path, 6)
	if !contracts.agent_run_id_routes_to(run_id, bridge_id) {
		return "", false, respond_error(domain.domain_error(.Not_Found, "no agent run with that id on this bridge"), req.request_id)
	}
	return run_id, true, {}
}

// agent_run_relay forwards one command (agent_instance_id and command_id are set
// here) and turns the target's agent_run_result into the HTTP answer.
agent_run_relay :: proc(h: ^Bridge_Handlers, req: Request, auth: contracts.Auth_Context, bridge_id: string, cmd: contracts.Agent_Run_Command, timeout_ms: int) -> Response {
	cmd := cmd
	cmd.command_id = _agent_run_command_id("cmd_ar_")
	cmd.agent_instance_id = auth.agent_instance_id
	body, merr := json.marshal(cmd, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "could not encode the agent run command"), req.request_id)
	reply, received, relay_err := agent_run_relay_send(h, project_service.Runtime_Command{bridge_id = bridge_id, command_id = cmd.command_id, body_json = string(body)}, timeout_ms)
	if !received do return respond_error(relay_err, req.request_id)
	defer delete(reply, runtime.default_allocator())
	if accepted, refusal := project_service.bridge_reply_refusal(reply, bridge_id); !accepted do return respond_error(refusal, req.request_id)
	result: struct {
		type:       string,
		command_id: string,
		ok:         bool,
		data:       json.Value,
	}
	if json.unmarshal_string(reply, &result, allocator = context.temp_allocator) != nil || result.type != contracts.AGENT_RUN_RESULT_FRAME || !result.ok || result.data == nil {
		return respond_error(domain.domain_error(.Internal_Error, "the bridge answered the agent run command with something unreadable"), req.request_id)
	}
	data, derr := json.marshal(result.data, allocator = context.temp_allocator)
	if derr != nil do return respond_error(domain.domain_error(.Internal_Error, "could not encode the agent run"), req.request_id)
	return respond_success(string(data), req.request_id, auth_ctx_server_time(req))
}

// POST /api/v1/bridges/{bridge_id}/agent-runs
agent_run_start_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, bridge_id, ok, resp := _agent_run_caller(h, req)
	if !ok do return resp
	body: contracts.Agent_Run_Start_Body
	if json.unmarshal_string(req.body, &body, allocator = context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "agent run start body must be a JSON object"), req.request_id)
	}
	if !contracts.agent_run_id_routes_to(body.run_id, bridge_id) {
		return respond_error(domain.domain_error(.Validation_Failed, "run_id must be run_<bridge hex>_<12 hex> naming this bridge"), req.request_id)
	}
	// cmd and cwd travel only sealed; the Hub never sees them in clear.
	if !domain.is_vault_armored(body.enc_spec) do return respond_error(domain.domain_error(.Validation_Failed, "enc_spec (a sealed run spec) is required"), req.request_id)
	if len(body.label) > AGENT_RUN_LABEL_MAX do return respond_error(domain.domain_error(.Validation_Failed, "label is too long"), req.request_id)
	if body.run_timeout_ms < 0 do return respond_error(domain.domain_error(.Validation_Failed, "run_timeout_ms must not be negative"), req.request_id)
	relayed := agent_run_relay(h, req, auth, bridge_id, contracts.Agent_Run_Command{
		type = contracts.AGENT_RUN_START_COMMAND, run_id = body.run_id, enc_spec = body.enc_spec,
		label = body.label, background = body.background, run_timeout_ms = body.run_timeout_ms,
	}, AGENT_RUN_RELAY_START_TIMEOUT_MS)
	if relayed.status == 200 {
		// Display only: the target never reports a relayed run, so the Hub does. The
		// sealed cmd is unknown here; the plaintext label is all the row can show.
		summary, truncated := contracts.agent_run_event_summary(body.label)
		agent_run_event_publish(h, auth.user_id, contracts.Agent_Run_Event_Wire{
			type = contracts.AGENT_RUN_EVENT_FRAME, phase = contracts.AGENT_RUN_EVENT_STARTED, run_id = body.run_id,
			agent_instance_id = auth.agent_instance_id, bridge_id = bridge_id, status = "running",
			summary = summary, summary_truncated = truncated,
			started_unix_ms = time.to_unix_nanoseconds(time.now()) / 1_000_000, remote = true,
		})
	}
	return relayed
}

// GET /api/v1/bridges/{bridge_id}/agent-runs/{run_id}/status
agent_run_status_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, bridge_id, ok, resp := _agent_run_caller(h, req)
	if !ok do return resp
	run_id, valid, bad := _agent_run_path_run_id(req, bridge_id)
	if !valid do return bad
	return agent_run_relay(h, req, auth, bridge_id, contracts.Agent_Run_Command{type = contracts.AGENT_RUN_STATUS_COMMAND, run_id = run_id}, AGENT_RUN_RELAY_READ_TIMEOUT_MS)
}

// GET /api/v1/bridges/{bridge_id}/agent-runs/{run_id}/log
agent_run_log_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, bridge_id, ok, resp := _agent_run_caller(h, req)
	if !ok do return resp
	run_id, valid, bad := _agent_run_path_run_id(req, bridge_id)
	if !valid do return bad
	cmd := contracts.Agent_Run_Command{
		type = contracts.AGENT_RUN_LOG_COMMAND, run_id = run_id,
		tail = clamp(query_int(req.query, "tail", 0), 0, AGENT_RUN_TAIL_MAX),
		threshold = clamp(query_int(req.query, "threshold", 0), 0, AGENT_RUN_TAIL_MAX),
		offset = max(query_int(req.query, "offset", 0), 0),
		limit = clamp(query_int(req.query, "limit", 0), 0, AGENT_RUN_TAIL_MAX),
		grep = query_value(req.query, "grep"),
	}
	if len(cmd.grep) > AGENT_RUN_GREP_MAX do return respond_error(domain.domain_error(.Validation_Failed, "grep is too long"), req.request_id)
	return agent_run_relay(h, req, auth, bridge_id, cmd, AGENT_RUN_RELAY_READ_TIMEOUT_MS)
}

// DELETE /api/v1/bridges/{bridge_id}/agent-runs/{run_id}
agent_run_kill_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, bridge_id, ok, resp := _agent_run_caller(h, req)
	if !ok do return resp
	run_id, valid, bad := _agent_run_path_run_id(req, bridge_id)
	if !valid do return bad
	return agent_run_relay(h, req, auth, bridge_id, contracts.Agent_Run_Command{type = contracts.AGENT_RUN_KILL_COMMAND, run_id = run_id}, AGENT_RUN_RELAY_CONTROL_TIMEOUT_MS)
}

// POST /api/v1/bridges/{bridge_id}/agent-runs/{run_id}/background
// A foreground caller left (hang-up, wait ceiling) while the run is live: from now on
// its end is delivered as a durable notice (design §2.4 case 6).
agent_run_background_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, bridge_id, ok, resp := _agent_run_caller(h, req)
	if !ok do return resp
	run_id, valid, bad := _agent_run_path_run_id(req, bridge_id)
	if !valid do return bad
	return agent_run_relay(h, req, auth, bridge_id, contracts.Agent_Run_Command{type = contracts.AGENT_RUN_BACKGROUND_COMMAND, run_id = run_id}, AGENT_RUN_RELAY_CONTROL_TIMEOUT_MS)
}

// ---- agent_run_exited (bridge -> Hub WS) -------------------------------------------

Agent_Run_Exited_Outcome :: enum {
	Applied, // wake pushed (when the host bridge is connected) and, if asked, notice routed
	Ignored, // nothing to do: the agent no longer exists
	Invalid, // malformed, or the frame names a run/agent this bridge may not speak for
	Failed,  // the durable notice could not be written: no ack, so the target re-sends
}

// agent_run_exited_apply handles one exit report. bridge_id is the sending socket's
// bridge and owner its owner ("" = look it up): a bridge may only report runs whose id
// names IT, for agents of ITS owner. run_id is the report's run id (for the ack; ""
// when the frame could not be read).
agent_run_exited_apply :: proc(h: ^Bridge_Handlers, bridge_id, owner, text: string) -> (outcome: Agent_Run_Exited_Outcome, run_id: string) {
	ev: contracts.Agent_Run_Exited_Wire
	if json.unmarshal_string(text, &ev, allocator = context.temp_allocator) != nil do return .Invalid, ""
	run_id = ev.run_id
	return _agent_run_exited_apply(h, bridge_id, owner, ev), run_id
}

// agent_run_exited_ack_frame is the ack for a handled report (heap; "" for none).
// Applied, Ignored and Invalid are final answers; Failed is not acked, so the target
// re-sends it.
agent_run_exited_ack_frame :: proc(outcome: Agent_Run_Exited_Outcome, run_id: string) -> string {
	if outcome == .Failed do return ""
	if _, valid := contracts.agent_run_id_bridge_hex(run_id); !valid do return ""
	frame, err := json.marshal(contracts.Agent_Run_Exited_Ack_Wire{
		type = contracts.AGENT_RUN_EXITED_ACK_COMMAND, command_id = _agent_run_command_id("cmd_ara_"), run_id = run_id,
	})
	if err != nil do return ""
	return string(frame)
}

@(private = "file")
_agent_run_exited_apply :: proc(h: ^Bridge_Handlers, bridge_id, owner: string, ev: contracts.Agent_Run_Exited_Wire) -> Agent_Run_Exited_Outcome {
	if ev.type != contracts.AGENT_RUN_EXITED_FRAME || !contracts.agent_run_id_routes_to(ev.run_id, bridge_id) do return .Invalid
	if !contracts.agent_run_status_known(ev.status) || ev.status == "running" do return .Invalid
	if strings.trim_space(ev.agent_instance_id) == "" || len(ev.agent_instance_id) > 128 do return .Invalid

	owner := owner
	if owner == "" {
		if h.bridges == nil do return .Invalid
		bridge, found, _ := iface.bridge_get_bridge(h.bridges.repo, bridge_id)
		if !found do return .Invalid
		owner = strings.clone(string(bridge.owner_user_id), context.temp_allocator)
		domain.bridge_destroy(&bridge)
	}
	if h.agents == nil do return .Ignored
	inst, found, _ := iface.agent_get_instance(h.agents.agents, ev.agent_instance_id)
	if !found do return .Ignored
	defer domain.agent_instance_destroy(&inst)
	if string(inst.owner_user_id) != owner {
		fmt.eprintln("hub: bridge", bridge_id, "reported agent run", ev.run_id, "for an agent of another owner; refused")
		return .Invalid
	}
	host := inst.bridge_id // the CALLER's bridge, never the bridge the run ran on

	// 0. The owner's live UI row ends (display only; a re-sent report repeats it, which
	//    the UI absorbs).
	agent_run_event_publish(h, owner, contracts.Agent_Run_Event_Wire{
		type = contracts.AGENT_RUN_EVENT_FRAME, phase = contracts.AGENT_RUN_EVENT_EXITED, run_id = ev.run_id,
		agent_instance_id = ev.agent_instance_id, bridge_id = bridge_id, status = ev.status,
		finished_unix_ms = max(ev.finished_unix_ms, 0), exit_code = ev.exit_code, remote = true,
	})

	// 1. Wake a parked foreground wait. Fire-and-forget: the caller polls every 15s
	//    anyway, and a host that is offline has no waiter to wake.
	if host != "" {
		wake := contracts.Agent_Run_Wait_Wake_Wire{
			type = contracts.AGENT_RUN_WAIT_WAKE_COMMAND, command_id = _agent_run_command_id("cmd_arw_"),
			run_id = ev.run_id, agent_instance_id = ev.agent_instance_id, target_bridge_id = bridge_id,
			status = ev.status, exit_code = ev.exit_code,
		}
		if body, merr := json.marshal(wake, allocator = context.temp_allocator); merr == nil {
			_ = agent_run_wake_send(h, project_service.Runtime_Command{bridge_id = host, command_id = wake.command_id, body_json = string(body)})
		}
	}

	// 2. The durable notice, only when the agent asked to be told.
	if !ev.notify_on_exit do return .Applied
	if host == "" do return .Ignored // an agent with no bridge has nowhere to be told
	_, route_err := agent_run_notice_route(h, delivery.Route_Input{
		kind = domain.DELIVERY_KIND_NOTICE, owner_user_id = owner, bridge_id = host, agent_instance_id = ev.agent_instance_id,
		cause = "event", ref = ev.run_id, notice_line = contracts.DELIVERY_NOTICE_SHELL_RUN,
		notice_run_status = ev.status, notice_exit_code = ev.exit_code,
		// Stopped_By_User: never start an agent its user stopped; it reads the notice
		// from its inbox when it is next started.
		notice_quiet = inst.stopped_by != "",
		lifetime = AGENT_RUN_NOTICE_LIFETIME,
	})
	if route_err.code != .None {
		fmt.eprintln("hub: agent run", ev.run_id, "exit notice not routed:", route_err.message)
		return .Failed
	}
	return .Applied
}

// ---- agent_run_event (display only) ---------------------------------------------------
//
// Best-effort lifecycle rows for the owner's LiveToolActivity (contracts.AGENT_RUN_EVENT_FRAME).
// A bridge sends one for each LOCAL run start/exit; the Hub builds the relayed ones above.
// Either way the event goes straight to the in-memory User_Event_Bus: no SQLite write,
// no shell_sessions row, no outbox, no ack, nothing kept once the fan-out returns.

// agent_run_event_publish fans one validated event out to the owner's user sockets.
agent_run_event_publish :: proc(h: ^Bridge_Handlers, owner_user_id: string, ev: contracts.Agent_Run_Event_Wire) {
	if h == nil || h.event_bus == nil || owner_user_id == "" do return
	body, err := json.marshal(ev, allocator = context.temp_allocator)
	if err != nil do return
	events.publish_raw_to_user(h.event_bus, owner_user_id, string(body))
}

// agent_run_event_from_bridge handles a bridge's agent_run_event frame. bridge_id and
// owner come from the socket ("" owner = look it up). A bridge may speak only for runs
// whose id names it, of agents it hosts that belong to its owner, and never for a
// relayed run (the Hub reports those). Anything else is dropped without an answer.
// Returns whether the event was published (tests).
agent_run_event_from_bridge :: proc(h: ^Bridge_Handlers, bridge_id, owner, text: string) -> bool {
	ev: contracts.Agent_Run_Event_Wire
	if json.unmarshal_string(text, &ev, allocator = context.temp_allocator) != nil do return false
	if ev.remote || !contracts.agent_run_event_valid(ev, bridge_id) do return false
	if ev.bridge_id != bridge_id do return false
	owner := owner
	if owner == "" {
		if h.bridges == nil do return false
		bridge, found, _ := iface.bridge_get_bridge(h.bridges.repo, bridge_id)
		if !found do return false
		owner = strings.clone(string(bridge.owner_user_id), context.temp_allocator)
		domain.bridge_destroy(&bridge)
	}
	if h.agents == nil || h.event_bus == nil do return false
	inst, found, _ := iface.agent_get_instance(h.agents.agents, ev.agent_instance_id)
	if !found do return false
	defer domain.agent_instance_destroy(&inst)
	if string(inst.owner_user_id) != owner || inst.bridge_id != bridge_id do return false
	agent_run_event_publish(h, owner, ev)
	return true
}
