// Remote-bridge lifecycle glue (C1.3): closures that connect the remote_bridge
// service to the bridge service, the vault directory and the runtime registry, which
// it must not import.
package app

import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent_service "odin_test:hub/service/agent"
import bridge_service "odin_test:hub/service/bridge"
import project_service "odin_test:hub/service/project"
import provider_credential_service "odin_test:hub/service/provider_credential"
import remote_bridge_service "odin_test:hub/service/remote_bridge"
import taskv2 "odin_test:hub/service/taskv2"
import vault_directory_service "odin_test:hub/service/vault_directory"
import http "odin_test:hub/transport/http"

// remote_bridge_family_revoked is the bridge service's family-revoked hook.
remote_bridge_family_revoked :: proc(ctx: rawptr, bridge_id, family_id: string) {
	graph := (^App_Graph)(ctx)
	if graph == nil do return
	if err := remote_bridge_service.on_family_revoked(&graph.remote_bridges, bridge_id, family_id); err.code != .None {
		fmt.eprintfln("hub: remote bridge %s: needs_reenroll not recorded after a revoked token family: %s", bridge_id, err.message)
	}
}

@(private = "file")
rb_revoke_tokens :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error {
	graph := (^App_Graph)(ctx)
	return bridge_service.revoke_bridge_tokens(&graph.bridges, bridge_id)
}

@(private = "file")
rb_retire_identity :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error {
	graph := (^App_Graph)(ctx)
	_, err := vault_directory_service.retire_bridge_identities(&graph.vault_directory, string(owner), bridge_id, .All)
	return err
}

// remote_bridge_disable switches the owner's remote bridge off (C1.3): Worker destroy
// (best effort, audited), record -> disabled, token families revoked, vault identity
// retired (hub half deleted). The bridges row is kept. Then (C6.1) the sealed Claude
// credential is deleted (audited with the actor): turning the bridge off removes it.
// The Settings route is POST /api/v1/remote-bridge/disable.
remote_bridge_disable :: proc(graph: ^App_Graph, owner: domain.User_ID, actor_id: string) -> domain.Domain_Error {
	deps := remote_bridge_service.Disable_Deps{ctx = graph, revoke_tokens = rb_revoke_tokens, retire_identity = rb_retire_identity}
	if err := remote_bridge_service.disable(&graph.remote_bridges, owner, &graph.remote_worker, deps, actor_id); err.code != .None do return err
	_, derr := provider_credential_service.delete_credential(&graph.provider_credentials, owner, provider_credential_service.PROVIDER_CLAUDE, strings.concatenate({"user:", actor_id}, context.temp_allocator))
	return derr
}

// remote_bridge_disable_seam is remote_bridge_disable for the HTTP handlers, which
// must not import the app.
remote_bridge_disable_seam :: proc(ctx: rawptr, owner: domain.User_ID, actor_id: string) -> domain.Domain_Error {
	return remote_bridge_disable((^App_Graph)(ctx), owner, actor_id)
}

// reaper_reconcile_remote_bridges converges every active remote-bridge record with
// liveness: once at startup and on every reaper sweep (a backstop for any hook a
// crash or race skipped, in both directions).
reaper_reconcile_remote_bridges :: proc(graph: ^App_Graph) {
	moved, err := remote_bridge_service.reconcile_all(&graph.remote_bridges)
	if err.code != .None {
		fmt.eprintfln("hub: remote bridge reconcile failed: %s", err.message)
	} else if moved > 0 {
		fmt.eprintfln("hub: remote bridge reconcile: %d record(s) moved", moved)
	}
}

// reaper_monitor_remote_bridges runs the cloud bridge monitor and idle stop (C5.2)
// after reconcile_all, every reaper sweep: Worker status reads (also the keepalive for
// the Worker's hub-silence backstop), metering, stops of containers nobody wants, then
// idle and max-uptime drains. The service paces the reads.
reaper_monitor_remote_bridges :: proc(graph: ^App_Graph) {
	if _, err := remote_bridge_service.monitor_all(&graph.remote_bridges, &graph.remote_worker); err.code != .None {
		fmt.eprintfln("hub: remote bridge monitor failed: %s", err.message)
	}
	if n, err := remote_bridge_service.idle_all(&graph.remote_bridges, &graph.remote_worker); err.code != .None {
		fmt.eprintfln("hub: remote bridge idle sweep failed: %s", err.message)
	} else if n > 0 {
		fmt.eprintfln("hub: remote bridge idle sweep: %d drained", n)
	}
	// C5.3: the monthly hour limit (rollover, drains when enabled) and the usage alert.
	if n, err := remote_bridge_service.limits_all(&graph.remote_bridges, &graph.remote_worker); err.code != .None {
		fmt.eprintfln("hub: remote bridge limit sweep failed: %s", err.message)
	} else if n > 0 {
		fmt.eprintfln("hub: remote bridge limit sweep: %d drained", n)
	}
}

// reaper_monitor_tick_remote_bridges is the monitor alone, between full sweeps (its
// prompt reads every 10 s); idle drains stay on the full sweep.
reaper_monitor_tick_remote_bridges :: proc(graph: ^App_Graph) {
	if _, err := remote_bridge_service.monitor_all(&graph.remote_bridges, &graph.remote_worker); err.code != .None {
		fmt.eprintfln("hub: remote bridge monitor failed: %s", err.message)
	}
}

// remote_bridge_live is the lifecycle service's liveness source (the runtime registry).
remote_bridge_live :: proc(ctx: rawptr, bridge_id: string) -> bool {
	graph := (^App_Graph)(ctx)
	return project_service.bridge_runtime_registry_has_live(&graph.bridge_runtime_registry, bridge_id)
}

// remote_bridge_placement_changed re-evaluates placement after a lifecycle transition
// (C1.4): a bridge that went to needs_reenroll/disabled shows its reason and card, one
// that came back to sleeping lets its tasks wait for it again.
remote_bridge_placement_changed :: proc(ctx: rawptr) {
	graph := (^App_Graph)(ctx)
	if graph == nil do return
	taskv2.on_bridge_placement_changed(&graph.task_engine)
	// C4.2a: a record back to sleeping with no last_error and no hold (the end of a
	// drain) restarts the bridge for its pending starts (shared rules §2).
	agent_service.pending_start_restart_sleeping(&graph.agents)
}

// remote_bridge_catalogue_request asks a live, unreported remote connection for its
// catalogue again once its last request is past the bound (C4.2a; the agent
// service's seam, since it must not import the transport).
remote_bridge_catalogue_request :: proc(ctx: rawptr, bridge_id: string) -> bool {
	return http.remote_connect_discover_again((^http.Bridge_Handlers)(ctx), bridge_id)
}

// reaper_sweep_pending_starts settles pending starts (C4.2a, every reaper pass): it
// clears the ones that can no longer start (with their card), restarts a bridge back
// from a drain, and launches on a reported bridge whose report hook was missed.
reaper_sweep_pending_starts :: proc(graph: ^App_Graph) {
	if n := agent_service.sweep_pending_starts(&graph.agents); n > 0 {
		fmt.eprintfln("hub: pending-start sweep: %d cleared", n)
	}
}

// reaper_sweep_sleep_wakes wakes the instances whose `agent sleep --until` has
// passed (C9 9.1, agent_service.sweep_sleep_wakes), every reaper sweep and once at
// startup (the durable column survives a restart; no timer is re-armed).
reaper_sweep_sleep_wakes :: proc(graph: ^App_Graph) {
	if n := agent_service.sweep_sleep_wakes(&graph.agents); n > 0 {
		fmt.eprintfln("hub: sleep wake sweep: %d woken", n)
	}
}

// remote_bridge_ensure_started is the start-on-demand entry point for MCP routing
// (C7b) and task leases (C4): it answers the owner's remote bridge status and, for a
// sleeping one, kicks one Worker start on a background thread (C7a). It never waits.
// retry picks what a failed start means to the caller (shared rules §3): the default
// After_Backoff for MCP routing, Never_After_Failure for automatic paths, Now for an
// owner's UI action.
remote_bridge_ensure_started :: proc(graph: ^App_Graph, owner: domain.User_ID, retry := remote_bridge_service.Start_Retry.After_Backoff) -> (remote_bridge_service.Start_Status, domain.Domain_Error) {
	return remote_bridge_service.ensure_started(&graph.remote_bridges, owner, &graph.remote_worker, retry)
}

// remote_bridge_busy_signals answers the idle stop's busy signals this app owns (C5.2,
// plan §3.3) for a remote bridge: a C4 pending start waiting for it. Open shell and
// pane streams are counted by the service itself; leases by its repository. A Claude
// login in progress (C6.3) and MCP requests (C7b) are not built yet: they add their
// signal here.
remote_bridge_busy_signals :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> bool {
	graph := (^App_Graph)(ctx)
	if graph == nil || graph.agents.agents == nil do return false
	rows, err := iface.agent_pending_start_list(graph.agents.agents, bridge_id)
	if err.code != .None do return true // fail busy: never stop on a failed read
	return len(rows) > 0
}

// remote_bridges_switch_command is `ham-hub remote-bridges pause|resume [--owner id] |
// status` (C5.4, hub host only; main.odin validates the arguments). Without --owner
// it is the operator-wide switch; with it, that account's pause. The running hub reads
// the switch every monitor sweep, drains and stops while paused, and re-runs
// placement after a resume.
remote_bridges_switch_command :: proc(graph: ^App_Graph, action, owner: string) -> (bool, string) {
	svc := &graph.remote_bridges
	actor := "operator"
	switch action {
	case "status":
		sw, err := iface.remote_bridge_switch_get(&graph.remote_bridge_repo)
		if err.code != .None do return false, err.message
		owners, oerr := iface.remote_bridge_paused_owners(&graph.remote_bridge_repo)
		if oerr.code != .None do return false, oerr.message
		forced := sw.env_forced || graph.config.remote_bridges_paused
		state := "paused for every account" if sw.paused || forced else "running"
		note := " (forced by HEIMDALL_REMOTE_BRIDGES_PAUSED)" if forced else ""
		return true, fmt.tprintf("cloud bridges: %s%s; %d account(s) paused; last change %s by %s", state, note, len(owners), sw.updated_at if sw.updated_at != "" else "never", sw.actor if sw.actor != "" else "-")
	case "pause":
		if owner != "" {
			r, err := remote_bridge_service.pause_owner(svc, domain.User_ID(owner), &graph.remote_worker, actor)
			if err.code != .None do return false, err.message
			if !r.newly_paused do return true, fmt.tprintf("the cloud bridge of %s was already paused", owner)
			return true, fmt.tprintf("the cloud bridge of %s is paused; the hub stops it within its next sweeps", owner)
		}
		if err := remote_bridge_service.set_hub_paused(svc, true, actor); err.code != .None do return false, err.message
		return true, "cloud bridges paused for every account; the hub drains and stops them within its next sweeps"
	case "resume":
		if owner != "" {
			cleared, err := remote_bridge_service.resume_owner(svc, domain.User_ID(owner), actor)
			if err.code != .None do return false, err.message
			if !cleared do return true, fmt.tprintf("the cloud bridge of %s was not paused", owner)
			return true, fmt.tprintf("the cloud bridge of %s is resumed (its owner's own Stop, if any, still applies)", owner)
		}
		if err := remote_bridge_service.set_hub_paused(svc, false, actor); err.code != .None do return false, err.message
		return true, "cloud bridges resumed; the hub re-runs placement at its next sweep"
	}
	return false, "usage: ham-hub remote-bridges pause|resume [--owner <user_id>] | remote-bridges status"
}
