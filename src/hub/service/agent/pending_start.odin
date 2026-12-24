package agent

// Pending starts (C4.2a, plan docs/plans/c4-placement-increments.md rev 3 §3.3;
// shared rules docs/plans/cloud-shared-rules.md §2-§3).
//
// A start the owner asks for (User_Start, Instance_Create, Chain_Create) on a remote
// bridge that is not live and reported does not launch: start_begin admits it,
// answers what ensure_started would answer (start_preview, no side effect, inside the
// caller's unit of work) and records agent_instances.pending_start_reason. The
// instance row keeps its stopped state. After the commit the caller kicks the bridge
// (pending_start_kick -> ensure_started). The launch happens when the bridge has
// connected AND applied its first provider_discovery_report of that connection
// (launch_pending_starts, called by the report hook), through start_begin with a CAS
// that takes the pending start only while it is still set.
//
// C9 9.4: a wake for new input (User_Message, Chain_Message, Coordinator_Wake,
// Event_Wake) of an instance whose cloud bridge drained waits the same way. The
// drained bridge answers the previous-exit check (agent_liveness: Exited,
// container_stopped); an automatic wake never clears the owner's stop.
//
//   start answer             start_begin
//   Refused, Off, Reenroll,  synchronous refusal, nothing recorded
//   Not_Configured,
//   Start_Failed
//   Starting, Draining,      pending start recorded; the route answers 202
//   Ready (not reported)
//
// Retry mode by principal: an owner UI action (the owner's browser session) clears
// user_stop first and kicks with .Now; every other principal (ham-ctl, MCP, tokens)
// uses .Never_After_Failure and never clears a hold.
//
// The sweep (sweep_pending_starts, reaper) clears what can no longer start, with a
// card on the instance, and is the restart after a drain; pending_start_restart_sleeping
// (on_changed and the disconnect path) is the restart alone. Neither kicks a failed
// start again: only the owner's Retry or Start does.

import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import placement "odin_test:hub/service/placement"
import project_service "odin_test:hub/service/project"
import remote_bridge_service "odin_test:hub/service/remote_bridge"
import events "odin_test:hub/service/events"
import platform "odin_test:hub/platform"
import jsonx "odin_test:lib/jsonx"

PENDING_START_REMOTE :: "remote_start"
// A connected remote bridge that has not reported its catalogue this long after its
// hello is treated as a launch failure.
REMOTE_CATALOGUE_REPORT_BOUND_MS :: 60_000
// The sweep never clears a pending start for a failed bridge start this soon after it
// was recorded: the owner's .Now kick runs after start_begin's commit, and a reaper
// pass in between must not take the old failure for this start's.
PENDING_START_GRACE_MS :: 15_000

Remote_Start_Decision :: enum u8 {
	Not_Remote, // not a remote bridge, or not a start that may wait: today's rules
	Launch_Now, // a connected, reported remote bridge: launch as usual
	Pending,    // record a pending start
}

// start_reason_may_wait: the starts that may wait for a remote bridge: the owner's
// own starts, and (C9 9.4) the wakes of an instance whose cloud bridge drained (a
// message to it, a coordinator wake, an event wake). Restart, failover,
// reconfiguration, lease wakes and matcher launches keep requiring a live bridge.
start_reason_may_wait :: proc(reason: Start_Reason) -> bool {
	return start_reason_owner_start(reason) || start_reason_message_wake(reason)
}

// start_reason_owner_start: the owner's own start. Only these skip start_begin's
// previous-exit check on a remote bridge that is not live (start_remote_not_live);
// a wake needs the Exited answer of a drained cloud bridge (agent_liveness,
// container_stopped).
start_reason_owner_start :: proc(reason: Start_Reason) -> bool {
	return reason == .User_Start || reason == .Instance_Create || reason == .Chain_Create
}

// start_reason_message_wake (C9 9.4): a wake for new input to an instance that slept
// with its cloud bridge. A failed bridge start clears the pending start with its
// card (pending_start_fail) and the owner retries; nothing retries on its own.
start_reason_message_wake :: proc(reason: Start_Reason) -> bool {
	#partial switch reason {
	case .User_Message, .Chain_Message, .Coordinator_Wake, .Event_Wake:
		return true
	}
	return false
}

// start_reason_clears_user_stop: a pending start by the owner (their start, a new
// instance or chain, their own message) supersedes their earlier stop. An automatic
// wake (Coordinator_Wake, Event_Wake) never does: it is refused (user_stopped).
start_reason_clears_user_stop :: proc(reason: Start_Reason) -> bool {
	#partial switch reason {
	case .User_Start, .Instance_Create, .Chain_Create, .User_Message, .Chain_Message:
		return true
	}
	return false
}

// start_reason_new_work: the starts that do not wait for a remote bridge but begin
// new work on it, so a record-named remote bridge admits them first (shared rules §3:
// start_begin consults admission whatever the bridge's state, connected included).
// Over the monthly limit or under a pause they are refused with the admission reason.
// Not gated, because they continue work that was already admitted: Lease_Wake (the
// grant passed the grant re-read), Context_Rollover, Provider_Failover and
// Reconfiguration (a live agent relaunched), Remote_Pending_Start (admitted when the
// pending start was recorded). The waiting starts (start_reason_may_wait, which since
// C9 9.4 include the message wakes User_Message, Chain_Message, Coordinator_Wake and
// Event_Wake) are admitted in start_remote_decide's own branch.
start_reason_new_work :: proc(reason: Start_Reason) -> bool {
	#partial switch reason {
	case .User_Restart, .Coordinator_Dispatch, .Bridge_Wake:
		return true
	}
	return false
}

// remote_start_admission refuses a new-work start on a record-named remote bridge
// that admission does not admit (C5: monthly limit, pause, hold, plan).
@(private = "file")
remote_start_admission :: proc(service: ^Agent_Service, bridge: domain.Bridge) -> domain.Domain_Error {
	_, named, rerr := iface.remote_bridge_find_by_bridge(service.remote_bridges.repo, bridge.bridge_id)
	if rerr.code != .None do return rerr // fail closed
	if !named do return {}
	adm, aerr := remote_bridge_service.admission(service.remote_bridges, bridge.owner_user_id)
	if aerr.code != .None do return aerr
	if !adm.ok do return placement.choice_error(placement.admission_refusal(adm.reason))
	return {}
}

// remote_bridge_reported: the bridge has a live connection that applied its catalogue
// report.
remote_bridge_reported :: proc(service: ^Agent_Service, bridge: domain.Bridge) -> bool {
	if !pending_bridge_live(service, bridge) do return false
	_, seen, _ := project_service.bridge_runtime_registry_catalogue_state(service.bridge_runtime_registry, bridge.bridge_id)
	return seen
}

// pending_bridge_live: connected now (placement's predicate).
@(private = "file")
pending_bridge_live :: proc(service: ^Agent_Service, bridge: domain.Bridge) -> bool {
	ps := agent_placement(service)
	return placement.bridge_live(&ps, bridge)
}

// start_remote_not_live: a start that may wait, on a remote bridge with no live
// connection (start_begin then never refuses on an unconfirmable old process).
start_remote_not_live :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, reason: Start_Reason) -> bool {
	if !start_reason_owner_start(reason) || service.remote_bridges == nil do return false
	bridge, found, _ := iface.bridge_get_bridge(service.bridges, inst.bridge_id)
	if !found do return false
	defer domain.bridge_destroy(&bridge)
	return bridge.kind == "remote" && !pending_bridge_live(service, bridge)
}

// start_remote_decide is start_begin's remote branch. It has no side effect besides
// clearing the owner's user_stop hold for an owner UI action (clear, then admit).
start_remote_decide :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, bridge: domain.Bridge, reason: Start_Reason) -> (Remote_Start_Decision, remote_bridge_service.Start_Retry, domain.Domain_Error) {
	if bridge.kind != "remote" || service.remote_bridges == nil do return .Not_Remote, .Never_After_Failure, {}
	if !start_reason_may_wait(reason) {
		if start_reason_new_work(reason) {
			if aerr := remote_start_admission(service, bridge); aerr.code != .None do return .Not_Remote, .Never_After_Failure, aerr
		}
		return .Not_Remote, .Never_After_Failure, {}
	}
	rec, named, rerr := iface.remote_bridge_find_by_bridge(service.remote_bridges.repo, bridge.bridge_id)
	if rerr.code != .None do return .Not_Remote, .Never_After_Failure, rerr
	if !named do return .Not_Remote, .Never_After_Failure, {}
	owner := bridge.owner_user_id
	owner_ui := contracts.is_interactive_browser_auth(auth)
	retry := remote_bridge_service.Start_Retry.Now if owner_ui else .Never_After_Failure
	if owner_ui {
		if _, cerr := remote_bridge_service.clear_hold(service.remote_bridges, owner, .User_Stop); cerr.code != .None do return .Not_Remote, retry, cerr
	}
	// Admission gates every new placement on a remote bridge, connected included.
	adm, aerr := remote_bridge_service.admission(service.remote_bridges, owner)
	if aerr.code != .None do return .Not_Remote, retry, aerr
	if !adm.ok do return .Not_Remote, retry, placement.choice_error(placement.admission_refusal(adm.reason))
	if rec.state == .Connected && remote_bridge_reported(service, bridge) do return .Launch_Now, retry, {}
	// Connected but not reported yet (or its record lags the socket): wait for the report.
	if rec.state == .Connected && pending_bridge_live(service, bridge) do return .Pending, retry, {}
	st, serr := remote_bridge_service.start_preview(service.remote_bridges, owner, service.remote_worker, retry)
	if serr.code != .None do return .Not_Remote, retry, serr
	if refusal, refused := pending_start_refusal(st); refused do return .Not_Remote, retry, refusal
	return .Pending, retry, {}
}

// pending_start_refusal maps a start answer that is not a wait to its refusal (the
// HTTP status of today's start refusal: Conflict, with reason and card action).
pending_start_refusal :: proc(st: remote_bridge_service.Start_Status) -> (domain.Domain_Error, bool) {
	choice, refused := pending_start_refusal_choice(st)
	if !refused do return {}, false
	return placement.choice_error(choice), true
}

pending_start_refusal_choice :: proc(st: remote_bridge_service.Start_Status) -> (placement.Choice, bool) {
	switch st.kind {
	case .Refused:        return placement.admission_refusal(st.failure), true
	case .Off:            return placement.remote_status_refusal("off"), true
	case .Reenroll:       return placement.remote_status_refusal("reenroll"), true
	case .Not_Configured: return placement.remote_status_refusal("not_configured"), true
	case .Start_Failed:   return placement.remote_status_refusal("start_failed"), true
	case .Draining, .Ready, .Starting:
	}
	return {}, false
}

// start_pending_ticket records the pending start (idempotent: a second start while
// pending is the same answer and starts nothing new). An automatic wake of an
// instance its owner stopped records nothing (C9 9.4: the user stop stays sticky).
start_pending_ticket :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, retry: remote_bridge_service.Start_Retry, reason: Start_Reason) -> (Start_Ticket, domain.Domain_Error) {
	if inst.stopped_by != "" && !start_reason_clears_user_stop(reason) {
		return {}, domain.domain_error(.Conflict, "the owner stopped this instance", `{"code":"user_stopped"}`)
	}
	existing, gerr := iface.agent_pending_start_get(service.agents, inst.agent_instance_id)
	if gerr.code != .None do return {}, gerr
	kick := false
	if existing == "" {
		changed, serr := iface.agent_pending_start_set(service.agents, inst.agent_instance_id, PENDING_START_REMOTE, platform.clock_now(service.clock))
		if serr.code != .None do return {}, serr
		kick = changed
	}
	// The owner's own start may kick again: ensure_started is idempotent while a start
	// is in flight, and .Now retries a start that failed since the first request.
	if retry == .Now do kick = true
	// The start supersedes an earlier stop by its owner, as a launch does
	// (start_begin clears stopped_by); otherwise the launcher's CAS would refuse it.
	// The card of an earlier pending start that was cleared ("could not start", ...)
	// no longer applies: this start is pending now (the instance, and a coordinator's
	// chain, show the wait instead of the old failure).
	next := inst
	old_card := pending_start_card_of(inst)
	if old_card {
		next.runtime_status, next.startup_status = "stopped", "stopped"
		next.last_error_json = ""
		next.status_message = ""
	}
	// C9 9.4: recorded while the instance's cloud container is stopped. Keep that
	// evidence on the row (stopped, container_stopped): the launch runs after the
	// bridge connected again, when the bridge record no longer says so, and a new
	// container cannot answer for this generation's process.
	contained := inst.run_count > 0 && cloud_container_stopped(service, inst.bridge_id) &&
		!(inst.status_message == CONTAINER_STOPPED_STATUS && inst.stopped_at != "")
	if contained {
		next.runtime_status, next.startup_status, next.activity_status = "stopped", "stopped", "idle"
		next.status_message = CONTAINER_STOPPED_STATUS
		next.stopped_at = platform.clock_now(service.clock)
	}
	if inst.stopped_by != "" || old_card || contained {
		next.stopped_by = ""
		next.updated_at = platform.clock_now(service.clock)
		if _, saved, serr := iface.agent_save_instance(service.agents, next); !saved {
			if serr.code == .None do serr = domain.domain_error(.Conflict, "instance changed before start", `{"code":"start_raced"}`)
			return {}, serr
		}
	}
	t := start_ticket_for_row(service, next, "", false, false)
	t.pending_start = PENDING_START_REMOTE
	t.pending_kick = kick
	t.pending_retry = retry
	return t, {}
}

// pending_start_card_of: the instance shows a card pending_start_fail raised (a
// failed status whose typed error names a remote_* reason).
pending_start_card_of :: proc(inst: domain.Agent_Instance) -> bool {
	if inst.runtime_status != "failed" do return false
	werr, found := instance_last_error(inst)
	return found && strings.has_prefix(werr.cause, "remote_")
}

// pending_start_kick runs after the caller's commit, never inside a unit of work: it
// starts the owner's remote bridge for a pending start this call recorded. A bridge
// that is live needs no start (the report launches it). An answer that is no longer a
// wait (the record changed since start_begin) clears the pending start with its card.
pending_start_kick :: proc(service: ^Agent_Service, t: Start_Ticket) {
	if t.pending_start == "" || service.remote_bridges == nil do return
	bridge, found, _ := iface.bridge_get_bridge(service.bridges, t.instance.bridge_id)
	if !found do return
	defer domain.bridge_destroy(&bridge)
	// Live but unreported: nothing to start. If the last catalogue request is past the
	// bound, ask again (the bound then runs from this request).
	if pending_bridge_live(service, bridge) {
		if service.catalogue_request != nil do _ = service.catalogue_request(service.catalogue_request_ctx, bridge.bridge_id)
		return
	}
	if !t.pending_kick do return
	st, err := remote_bridge_service.ensure_started(service.remote_bridges, t.instance.owner_user_id, service.remote_worker, t.pending_retry)
	if err.code != .None {
		fmt.eprintfln("hub: pending start %s: remote bridge start not requested: %s", t.instance.agent_instance_id, err.message)
		return
	}
	if choice, refused := pending_start_refusal_choice(st); refused {
		if cleared, _ := iface.agent_pending_start_clear(service.agents, t.instance.agent_instance_id); cleared {
			pending_start_fail(service, t.instance.agent_instance_id, choice.reason, choice.message)
		}
	}
}

// launch_pending_starts launches every pending start on bridge_id once the bridge is
// connected and has reported its catalogue (the report hook and the sweep call it).
// Each is taken with a CAS first, so a cleared one is never launched and two callers
// never launch the same one. Returns how many launched.
launch_pending_starts :: proc(service: ^Agent_Service, bridge_id: string) -> int {
	if service == nil || service.agents == nil || bridge_id == "" do return 0
	bridge, found, _ := iface.bridge_get_bridge(service.bridges, bridge_id)
	if !found do return 0
	defer domain.bridge_destroy(&bridge)
	if !remote_bridge_reported(service, bridge) do return 0
	// A draining bridge takes no new launch: its pending starts wait for the restart.
	if service.remote_bridges != nil {
		rec, named, rerr := iface.remote_bridge_find_by_bridge(service.remote_bridges.repo, bridge_id)
		if rerr.code != .None || !named || rec.state != .Connected do return 0
	}
	rows, err := iface.agent_pending_start_list(service.agents, bridge_id)
	if err.code != .None do return 0
	launched := 0
	for row in rows {
		if pending_start_launch_one(service, bridge, row) do launched += 1
	}
	return launched
}

@(private = "file")
pending_start_launch_one :: proc(service: ^Agent_Service, bridge: domain.Bridge, row: iface.Agent_Pending_Start) -> bool {
	inst, found, _ := iface.agent_get_instance(service.agents, row.agent_instance_id)
	if !found {
		_, _ = iface.agent_pending_start_clear(service.agents, row.agent_instance_id)
		return false
	}
	defer domain.agent_instance_destroy(&inst)
	taken, terr := iface.agent_pending_start_take(service.agents, inst.agent_instance_id)
	if terr.code != .None || !taken do return false
	if service.fixture_pending_launch != nil do service.fixture_pending_launch(service, inst.agent_instance_id)
	// Checked against the live catalogue the bridge just reported.
	if inst.provider_group_id == "" {
		ps := agent_placement(service)
		if _, launchable, _ := agent_launchable(&ps, inst.agent_id, bridge.bridge_id, inst.provider, inst.model, inst.provider_profile); !launchable {
			pending_start_fail(service, inst.agent_instance_id, placement.REASON_REMOTE_CATALOGUE_MISMATCH,
				strings.concatenate({"Your cloud bridge cannot run this agent: ", inst.provider, "/", inst.model, " not available"}, context.temp_allocator))
			return false
		}
	}
	auth := contracts.Auth_Context{kind = .Internal_User, user_id = string(inst.owner_user_id)}
	started, _, ok, err := start(service, auth, inst.agent_instance_id, {if_live = .Refuse, reason = .Remote_Pending_Start})
	if !ok {
		pending_start_fail(service, inst.agent_instance_id, placement.REASON_REMOTE_LAUNCH_FAILED, err.message if err.message != "" else "The agent could not start on your cloud bridge.")
		return false
	}
	pending_start_publish(service, started)
	domain.agent_instance_destroy(&started)
	return true
}

// pending_start_fail raises the instance card for a pending start that was cleared:
// the instance shows failed with a typed, recoverable last error (the same place
// today's start errors appear; a coordinator's shows on its chain). Recoverable: no
// automatic re-wake; the owner retries or starts it again.
pending_start_fail :: proc(service: ^Agent_Service, instance_id, reason, message: string) {
	inst, found, _ := iface.agent_get_instance(service.agents, instance_id)
	if !found do return
	pending_start_fail_row(service, inst, reason, message, guarded = false)
}

// pending_start_fail_row records the card on inst (as read by the caller). guarded:
// only while the row is still the generation the caller checked.
@(private = "file")
pending_start_fail_row :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, reason, message: string, guarded: bool) -> bool {
	inst := inst
	instance_id := inst.agent_instance_id
	run_count, epoch, revision := inst.run_count, inst.launch_epoch, inst.configuration_revision
	werr := contracts.wire_error(.Conflict, reason, message)
	werr.class = .recoverable
	inst.runtime_status = "failed"
	inst.startup_status = "failed"
	inst.status_message = reason
	inst.last_error_json = contracts.wire_error_json(werr, context.temp_allocator)
	inst.updated_at = platform.clock_now(service.clock)
	inst.stopped_at = inst.updated_at
	saved: domain.Agent_Instance
	ok: bool
	err: domain.Domain_Error
	if guarded {
		saved, ok, err = iface.agent_save_instance_guarded(service.agents, inst, run_count, epoch, revision)
	} else {
		saved, ok, err = iface.agent_save_instance(service.agents, inst)
	}
	if !ok {
		if err.code != .None do fmt.eprintfln("hub: pending start %s: card not recorded: %s", instance_id, err.message)
		return false
	}
	fmt.eprintfln("hub: pending start %s cleared: %s", instance_id, reason)
	pending_start_publish(service, saved)
	return true
}

// The launch commands start_ticket_for_row names: cmd_launch_<id>_<instance id>.
LAUNCH_COMMAND_PREFIX :: "cmd_launch_"
// A bridge's failure text is shown on the card; longer text is cut.
REMOTE_LAUNCH_MESSAGE_MAX :: 512

// apply_remote_launch_command_result (E8-F3): a cloud bridge's failed answer to a
// launch the hub sent it raises the same card as a pending start that could not
// launch (pending_start_fail: failed, recoverable, the bridge's reason).
// Without it the instance stayed "launching": the async start() of a pending start
// returns once the command is sent, and a bridge cannot report "failed" for a launch
// that never spawned (apply_bridge_status_report needs a child's exit evidence).
//
// Applied only when all hold: a launch command (LAUNCH_COMMAND_PREFIX); the bridge
// answered ok=false with payload.result.runtime_status "failed" (the bridge's own
// "this launch failed", never a start it could not confirm in time); the bridge is
// kind=remote; the instance is on that bridge, still "launching", and holds no task
// (a task's launch failure stays the task engine's). The save is guarded on the
// generation read here, so a newer launch or status report wins.
apply_remote_launch_command_result :: proc(service: ^Agent_Service, bridge_id, command_id, result: string) -> bool {
	if service == nil || service.agents == nil || !strings.has_prefix(command_id, LAUNCH_COMMAND_PREFIX) do return false
	if jsonx.extract_bool(result, "ok", fallback = true, top_level_only = true) do return false
	payload, has_payload := jsonx.extract_raw_object(result, "payload", true, context.temp_allocator)
	if !has_payload || jsonx.extract_string(payload, "status", "", true, context.temp_allocator) != "failed" do return false
	outcome, has_outcome := jsonx.extract_raw_object(payload, "result", true, context.temp_allocator)
	if !has_outcome || jsonx.extract_string(outcome, "runtime_status", "", true, context.temp_allocator) != "failed" do return false
	at := strings.index(command_id, "_inst_")
	if at < 0 do return false
	instance_id := command_id[at + 1:]
	bridge, bridge_found, _ := iface.bridge_get_bridge(service.bridges, bridge_id)
	if !bridge_found do return false
	defer domain.bridge_destroy(&bridge)
	if bridge.kind != "remote" do return false
	inst, found, _ := iface.agent_get_instance(service.agents, instance_id)
	if !found do return false
	if inst.bridge_id != bridge_id || inst.runtime_status != "launching" || inst.current_task_id != "" do return false
	message := "The agent could not start on your cloud bridge."
	if failure, has_error := jsonx.extract_raw_object(result, "error", true, context.temp_allocator); has_error {
		text := strings.trim_space(jsonx.extract_string(failure, "message", "", true, context.temp_allocator))
		if len(text) > REMOTE_LAUNCH_MESSAGE_MAX {
			cut := REMOTE_LAUNCH_MESSAGE_MAX
			for cut > 0 && text[cut] & 0xC0 == 0x80 do cut -= 1 // never inside a UTF-8 sequence
			text = text[:cut]
		}
		if text != "" do message = text
	}
	return pending_start_fail_row(service, inst, placement.REASON_REMOTE_LAUNCH_FAILED, message, guarded = true)
}

@(private = "file")
pending_start_publish :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) {
	if service.event_bus == nil || inst.owner_user_id == "" do return
	events.publish_resource_changed(service.event_bus, string(inst.owner_user_id), "agent_instance", inst.agent_instance_id, "status_changed", "{}")
}

// stop_pending_start: a stop of an instance whose start is pending clears it (the
// launcher's CAS then finds nothing) and records the owner's stop. handled=false: no
// pending start, the caller stops as usual.
stop_pending_start :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, reason: Stop_Reason) -> (out: domain.Agent_Instance, handled: bool, err: domain.Domain_Error) {
	cleared, cerr := iface.agent_pending_start_clear(service.agents, inst.agent_instance_id)
	if cerr.code != .None do return {}, true, cerr
	if !cleared do return {}, false, {}
	next := inst
	next.runtime_status, next.startup_status = "stopped", "stopped"
	if stop_reason_is_user(reason) do next.stopped_by = STOPPED_BY_USER
	next.updated_at = platform.clock_now(service.clock)
	saved, ok, serr := iface.agent_save_instance(service.agents, next)
	if !ok do return {}, true, serr
	_, _ = iface.agent_set_stop_reason(service.agents, inst.agent_instance_id, string(reason))
	return domain.agent_instance_clone(saved), true, {}
}

// sweep_pending_starts (reaper, every pass) settles pending starts that cannot wait
// any longer, and restarts a bridge back from a drain. now_ms 0 = the wall clock.
//
//   record / connection                         pending start
//   none, disabled                              cleared, card (Enable)
//   needs_reenroll                              cleared, card
//   admission refuses (holds, limit, pause)     cleared, card
//   sleeping with last_error                    cleared, card (Retry); never re-kicked
//     (not within PENDING_START_GRACE_MS of being recorded: its kick may be due)
//   sleeping, no last_error (after a drain)     ensure_started(.Never_After_Failure)
//   starting, draining                          waits
//   connected, live, reported                   launched (heals a missed report hook)
//   connected, live, no report 60 s after    cleared, card
//     the last catalogue request (hello or re-request)
//   chain closed, instance gone                 cleared
sweep_pending_starts :: proc(service: ^Agent_Service, now_ms: i64 = 0) -> (cleared: int) {
	if service == nil || service.agents == nil || service.remote_bridges == nil do return 0
	rows, err := iface.agent_pending_start_list(service.agents, "")
	if err.code != .None do return 0
	now := now_ms if now_ms > 0 else project_service.bridge_runtime_wall_ms()
	launched_bridges := make(map[string]bool, 4, context.temp_allocator)
	for row in rows {
		reason, message := pending_start_sweep_one(service, row, now, &launched_bridges)
		if reason == "" do continue
		if ok, _ := iface.agent_pending_start_clear(service.agents, row.agent_instance_id); !ok do continue
		cleared += 1
		if message != "" do pending_start_fail(service, row.agent_instance_id, reason, message)
	}
	return cleared
}

// pending_start_sweep_one answers what to do with one pending start: reason "" keeps
// it; otherwise it is cleared, with a card when message is set.
@(private = "file")
pending_start_sweep_one :: proc(service: ^Agent_Service, row: iface.Agent_Pending_Start, now_ms: i64, launched: ^map[string]bool) -> (reason, message: string) {
	inst, found, _ := iface.agent_get_instance(service.agents, row.agent_instance_id)
	if !found do return "instance_gone", ""
	defer domain.agent_instance_destroy(&inst)
	if inst.chain_id != "" && service.taskchains != nil {
		chain, cfound, _ := iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(inst.chain_id))
		if !cfound || chain.status != .Active do return "chain_closed", ""
	}
	bridge, bfound, _ := iface.bridge_get_bridge(service.bridges, inst.bridge_id)
	if !bfound do return pending_start_choice(placement.remote_status_refusal("off"))
	defer domain.bridge_destroy(&bridge)
	rec, named, rerr := iface.remote_bridge_find_by_bridge(service.remote_bridges.repo, bridge.bridge_id)
	if rerr.code != .None do return "", ""
	if !named do return pending_start_choice(placement.remote_status_refusal("off"))
	#partial switch rec.state {
	case .Disabled:       return pending_start_choice(placement.remote_status_refusal("off"))
	case .Needs_Reenroll: return pending_start_choice(placement.remote_status_refusal("reenroll"))
	}
	adm, aerr := remote_bridge_service.admission(service.remote_bridges, inst.owner_user_id)
	if aerr.code != .None do return "", ""
	if !adm.ok do return pending_start_choice(placement.admission_refusal(adm.reason))
	#partial switch rec.state {
	case .Sleeping:
		if rec.last_error != "" {
			// A start recorded moments ago: its owner's kick (.Now) may not have run yet.
			if pending_start_recent(service, row.set_at) do return "", ""
			return pending_start_choice(placement.remote_status_refusal("start_failed"))
		}
		// The restart after a drain (shared rules §2); never re-kicks a failure.
		st, serr := remote_bridge_service.ensure_started(service.remote_bridges, inst.owner_user_id, service.remote_worker, .Never_After_Failure)
		if serr.code != .None do return "", ""
		if choice, refused := pending_start_refusal_choice(st); refused do return pending_start_choice(choice)
	case .Connected:
		if !pending_bridge_live(service, bridge) do return "", ""
		_, seen, asked_at := project_service.bridge_runtime_registry_catalogue_state(service.bridge_runtime_registry, bridge.bridge_id)
		if seen {
			if !launched[bridge.bridge_id] {
				launched[strings.clone(bridge.bridge_id, context.temp_allocator)] = true
				_ = launch_pending_starts(service, bridge.bridge_id)
			}
			return "", ""
		}
		if asked_at > 0 && now_ms - asked_at > REMOTE_CATALOGUE_REPORT_BOUND_MS {
			return placement.REASON_REMOTE_CATALOGUE_MISSING, "Your cloud bridge did not report its agents."
		}
	}
	return "", ""
}

// pending_start_recent: recorded less than PENDING_START_GRACE_MS ago (hub clock).
@(private = "file")
pending_start_recent :: proc(service: ^Agent_Service, set_at: string) -> bool {
	at, ok_at := platform.rfc3339_to_unix_ms(set_at)
	now, ok_now := platform.rfc3339_to_unix_ms(platform.clock_now(service.clock))
	return ok_at && ok_now && now - at < PENDING_START_GRACE_MS
}

@(private = "file")
pending_start_choice :: proc(c: placement.Choice) -> (string, string) {
	return c.reason, c.message
}

// pending_start_restart_sleeping is the restart after a drain on its own (the
// lifecycle on_changed hook and the disconnect path): for every owner with a pending
// start whose record is sleeping with no last_error, ensure_started(.Never_After_Failure).
// It never launches and never clears; it takes no lock the start path holds, so it may
// run inside a transition the start path made.
pending_start_restart_sleeping :: proc(service: ^Agent_Service) {
	if service == nil || service.agents == nil || service.remote_bridges == nil do return
	rows, err := iface.agent_pending_start_list(service.agents, "")
	if err.code != .None do return
	done := make(map[string]bool, 4, context.temp_allocator)
	for row in rows {
		owner := string(row.owner_user_id)
		if done[owner] do continue
		done[strings.clone(owner, context.temp_allocator)] = true
		rec, named, rerr := iface.remote_bridge_find_by_bridge(service.remote_bridges.repo, row.bridge_id)
		if rerr.code != .None || !named || rec.state != .Sleeping || rec.last_error != "" do continue
		_, _ = remote_bridge_service.ensure_started(service.remote_bridges, row.owner_user_id, service.remote_worker, .Never_After_Failure)
	}
}
