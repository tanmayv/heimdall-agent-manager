package http

// Remote bridge connect: the catalogue report (C4.2a, plan docs/plans/
// c4-placement-increments.md rev 3 §3.3).
//
// A bridge sends provider_discovery_report only in reply to a hub provider_discover;
// on connect it sends only provider_profiles_report. So for a kind=remote bridge the
// hub asks for the report once per connection, right after bridge_ready (request id
// rb-connect-<generation>). A not-ready answer (the bridge has no provider catalogue
// yet: a failed command_result) is asked again every 5 s until 60 s after the hello.
// Local bridges are unchanged.
//
// When the report arrives, on_bridge_catalogue_reported applies it, marks the
// connection's catalogue_seen (reset by every new connection), launches the bridge's
// pending starts (agent.launch_pending_starts, each taken with a CAS) and re-runs
// placement. Nothing launches at the hello: only after the report.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:thread"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent_service "odin_test:hub/service/agent"
import project_service "odin_test:hub/service/project"
import provider_service "odin_test:hub/service/provider"
import taskv2 "odin_test:hub/service/taskv2"

REMOTE_CONNECT_DISCOVER_PREFIX :: "rb-connect-"
REMOTE_CONNECT_DISCOVER_RETRY_MS :: 5_000
REMOTE_CONNECT_DISCOVER_BOUND_MS :: 60_000

// Remote_Discover_Schedule runs attempt `attempt` of the connect discovery after the
// retry delay (production: a short-lived thread). Tests replace it to run it at once.
Remote_Discover_Schedule :: proc(h: ^Bridge_Handlers, bridge_id: string, generation, attempt: int)

// bridge_remote_connect_discover asks a remote bridge for its catalogue report, once
// per connection, after bridge_ready. A local bridge: nothing (false).
bridge_remote_connect_discover :: proc(h: ^Bridge_Handlers, bridge: domain.Bridge, generation: int) -> bool {
	if h == nil || bridge.kind != "remote" do return false
	return remote_connect_discover_send(h, bridge.bridge_id, generation, 0)
}

// remote_connect_discover_request_id: rb-connect-<generation>[-<attempt>] (temp).
remote_connect_discover_request_id :: proc(generation, attempt: int) -> string {
	if attempt == 0 do return fmt.tprintf("%s%d", REMOTE_CONNECT_DISCOVER_PREFIX, generation)
	return fmt.tprintf("%s%d-%d", REMOTE_CONNECT_DISCOVER_PREFIX, generation, attempt)
}

// remote_connect_discover_parse reads the generation and attempt from a request id.
remote_connect_discover_parse :: proc(id: string) -> (generation, attempt: int, ok: bool) {
	if !strings.has_prefix(id, REMOTE_CONNECT_DISCOVER_PREFIX) do return 0, 0, false
	rest := id[len(REMOTE_CONNECT_DISCOVER_PREFIX):]
	gen_text, attempt_text := rest, ""
	if dash := strings.index_byte(rest, '-'); dash >= 0 {
		gen_text, attempt_text = rest[:dash], rest[dash + 1:]
	}
	g, gok := strconv.parse_int(gen_text, 10)
	if !gok || g <= 0 do return 0, 0, false
	a := 0
	if attempt_text != "" {
		parsed, aok := strconv.parse_int(attempt_text, 10)
		if !aok || parsed < 0 do return 0, 0, false
		a = parsed
	}
	return g, a, true
}

// remote_connect_discover_send sends the discovery for this connection, unless the
// connection is gone, already reported, or (a retry) past the bound.
remote_connect_discover_send :: proc(h: ^Bridge_Handlers, bridge_id: string, generation, attempt: int) -> bool {
	if h == nil || h.agents == nil do return false
	current, seen, asked_at := project_service.bridge_runtime_registry_catalogue_state(h.bridge_runtime_registry, bridge_id)
	if current != generation || seen do return false
	// Retries of a not-ready answer stop 60 s after the last fresh request.
	if attempt > 0 && project_service.bridge_runtime_wall_ms() - asked_at > REMOTE_CONNECT_DISCOVER_BOUND_MS do return false
	id := remote_connect_discover_request_id(generation, attempt)
	body := provider_discover_command_json(id, nil, "")
	defer delete(body)
	sent, err := project_service.bridge_command_send_runtime(h.agents.bridge_command_sink, project_service.Runtime_Command{bridge_id = bridge_id, command_id = id, body_json = body})
	if !sent do fmt.eprintfln("hub: remote bridge %s: catalogue request not sent: %s", bridge_id, err.message)
	return sent
}

// remote_connect_discover_again asks a live, unreported remote connection for its
// catalogue once more, when the last request is older than the 60 s bound (the bridge
// was not ready the whole time, or a request or reply was lost). The bound then runs
// from this request. Called when a pending start is recorded on such a connection
// (agent.Agent_Service.catalogue_request). False: not needed, or not sent.
remote_connect_discover_again :: proc(h: ^Bridge_Handlers, bridge_id: string) -> bool {
	if h == nil do return false
	generation, seen, asked_at := project_service.bridge_runtime_registry_catalogue_state(h.bridge_runtime_registry, bridge_id)
	if generation == 0 || seen do return false
	if project_service.bridge_runtime_wall_ms() - asked_at <= REMOTE_CONNECT_DISCOVER_BOUND_MS do return false
	if !project_service.bridge_runtime_registry_mark_catalogue_asked(h.bridge_runtime_registry, bridge_id, generation) do return false
	return remote_connect_discover_send(h, bridge_id, generation, 0)
}

// remote_connect_discover_frame handles this request's replies (true: it was one).
remote_connect_discover_frame :: proc(h: ^Bridge_Handlers, bridge_id, frame_type, command_id, text: string) -> (handled: bool, err: domain.Domain_Error) {
	generation, attempt, ok := remote_connect_discover_parse(command_id)
	if !ok do return false, {}
	switch frame_type {
	case "provider_discovery_report":
		return true, on_bridge_catalogue_reported(h, bridge_id, generation, text)
	case "command_result":
		// Not ready (no provider catalogue yet) or any other failure: ask again.
		if json_string(text, "status", context.temp_allocator) == "failed" do remote_connect_discover_schedule(h, bridge_id, generation, attempt + 1)
	}
	return true, {}
}

@(private = "file")
remote_connect_discover_schedule :: proc(h: ^Bridge_Handlers, bridge_id: string, generation, attempt: int) {
	if h.remote_discover_schedule != nil {
		h.remote_discover_schedule(h, bridge_id, generation, attempt)
		return
	}
	Retry_Job :: struct {
		h:          ^Bridge_Handlers,
		bridge_id:  string,
		generation: int,
		attempt:    int,
	}
	job := new(Retry_Job, runtime.heap_allocator())
	job^ = Retry_Job{h = h, bridge_id = strings.clone(bridge_id, runtime.heap_allocator()), generation = generation, attempt = attempt}
	// The Thread record must outlive the frame's scratch arena this runs in.
	context.allocator = runtime.heap_allocator()
	thread.run_with_data(rawptr(job), proc(data: rawptr) {
		job := (^Retry_Job)(data)
		time.sleep(REMOTE_CONNECT_DISCOVER_RETRY_MS * time.Millisecond)
		_ = remote_connect_discover_send(job.h, job.bridge_id, job.generation, job.attempt)
		free_all(context.temp_allocator)
		delete(job.bridge_id, runtime.heap_allocator())
		free(job, runtime.heap_allocator())
	})
}

// on_bridge_catalogue_reported is the report hook: apply the bridge's report, mark the
// connection's catalogue_seen, launch its pending starts, re-run placement. A report
// for an older connection is applied but launches nothing.
on_bridge_catalogue_reported :: proc(h: ^Bridge_Handlers, bridge_id: string, generation: int, text: string) -> domain.Domain_Error {
	if h.providers == nil do return {}
	report: Provider_Discovery_Report_Wire
	if decode_err := json.unmarshal_string(text, &report, json.DEFAULT_SPECIFICATION, context.temp_allocator); decode_err != nil {
		return domain.domain_error(.Validation_Failed, "invalid remote bridge discovery report")
	}
	statuses := make([]domain.Bridge_Provider_Status, len(report.providers), context.temp_allocator)
	for item, i in report.providers {
		statuses[i] = {
			bridge_id = bridge_id, provider = item.provider, profile_id = item.profile_id, binary_path = item.binary_path,
			version_text = item.version_text, state = item.state, checked_at = item.checked_at,
			extension_state = item.extension_state, extension_version = item.extension_version,
			extension_checked_at = item.extension_checked_at, acp_adapter_json = provider_acp_adapter_wire_json(item.acp_adapter),
		}
	}
	if err := provider_service.apply_discovery_report(h.providers, bridge_id, statuses); err.code != .None do return err
	if bridge, found, _ := iface.bridge_get_bridge(h.bridges.repo, bridge_id); found {
		publish_bridge_provider_status_changed(h.event_bus, string(bridge.owner_user_id), bridge_id, "")
		domain.bridge_destroy(&bridge)
	}
	provider_service.acp_auto_install(h.providers, bridge_id)
	if !project_service.bridge_runtime_registry_mark_catalogue_seen(h.bridge_runtime_registry, bridge_id, generation) do return {}
	if h.agents != nil do _ = agent_service.launch_pending_starts(h.agents, bridge_id)
	taskv2.on_bridge_placement_changed(h.task_engine)
	return {}
}
