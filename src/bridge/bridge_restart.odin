package main

// Owner-requested restart of this bridge and its PTY host (REQ-BRR-1..6).
//
// The Hub (POST /api/v1/bridges/{id}/restart, owner-checked, audit-logged and
// joined while in flight there) sends bridge_restart with the user's seal (kind
// bridge_restart, target = this bridge). This reuses the update machinery:
//   1. close launch admission (bridge_auto_update_reserve_forced), so no agent
//      starts a new PTY host meanwhile;
//   2. stop the PTY host and every agent it hosts with
//      bridge_update_stop_pty_host_reporting: each agent the stop verifiably ended
//      is reported to the Hub as stopped (F5 outbox), and comes back on its next
//      wake or start, exactly as after a bridge update;
//   3. hand off to a detached `ham-bridge service restart --service <name>`. It
//      runs in a session of its own, and the units let it outlive this process
//      (systemd KillMode=process, launchd AbandonProcessGroup), so the service
//      manager restarts the bridge; the new process starts a fresh PTY host
//      before its first dial (bridge_hub_pre_dial_daemon), and its hello ends the
//      restart on the Hub.
// If the service manager never replaces this process, a watchdog reopens launch
// admission and reports the failure, so the bridge is not left half-stopped.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import bridgesvc "odin_test:lib/bridgesvc"
import ws "odin_test:lib/ws"

BRIDGE_RESTART_WATCHDOG :: 90 * time.Second
// A launch being prepared holds admission for a moment; wait that long at most.
BRIDGE_RESTART_RESERVE_WAIT :: 10 * time.Second

// Seams of the restart; a zero field means the real implementation.
Bridge_Restart_Hooks :: struct {
	target:   proc() -> (service: string, reason: string), // the service to restart, or why it cannot be
	agents:   proc() -> int,                                // running agents on the PTY host
	reserve:  proc() -> bool,                               // close launch admission
	release:  proc(),                                       // reopen it
	stop:     proc() -> (ok: bool, detail: string),         // stop the PTY host and its agents
	spawn:    proc(argv: []string) -> bool,                 // start the detached service restart
	progress: proc(conn: ^ws.Connection, command_id, stage: string, percent: int, message: string),
	watchdog: proc(command_id: string),                     // arm the not-replaced fallback
}

// Set while a restart is under way in this process; a second frame joins it.
bridge_restart_in_progress: bool

// Human copy (shown in Settings as is).
BRIDGE_RESTART_MSG_STOPPING :: "Stopping %d running agent(s) and the terminal host…"
BRIDGE_RESTART_MSG_RESTARTING :: "Restarting the bridge service…"
BRIDGE_RESTART_MSG_BUSY :: "An agent is starting on this bridge. Try again in a moment."
BRIDGE_RESTART_MSG_STOP_FAILED :: "Couldn't stop the terminal host, so nothing was restarted. Try again, or restart the bridge on its machine."
BRIDGE_RESTART_MSG_SPAWN_FAILED :: "The terminal host was stopped, but the bridge service couldn't be restarted. Restart it on its machine with: ham-bridge service restart"
BRIDGE_RESTART_MSG_NOT_REPLACED :: "The bridge didn't restart. Restart it on its machine with: ham-bridge service restart"

bridge_restart_hooks :: proc(h: Bridge_Restart_Hooks) -> Bridge_Restart_Hooks {
	out := h
	if out.target == nil do out.target = bridge_restart_target
	if out.agents == nil do out.agents = bridge_auto_update_host_agent_count
	if out.reserve == nil do out.reserve = bridge_restart_reserve
	if out.release == nil do out.release = bridge_auto_update_release_admission
	if out.stop == nil do out.stop = bridge_auto_update_stop_host
	if out.spawn == nil do out.spawn = bridge_os_spawn_new_session
	if out.progress == nil do out.progress = bridge_restart_send_progress
	if out.watchdog == nil do out.watchdog = bridge_restart_arm_watchdog
	return out
}

// bridge_restart_target_for decides whether this bridge can restart itself:
// only on Linux (systemd) and macOS (launchd), only when it runs under its own
// registered, safely named service (the rendered unit sets
// HEIMDALL_BRIDGE_SERVICE_NAME). A foreground bridge has no manager to restart it.
bridge_restart_target_for :: proc(host: bridgesvc.Host, env_service: string, registered: proc(host: bridgesvc.Host, name: string) -> bool) -> (service: string, reason: string) {
	#partial switch host.os {
	case .Linux, .Darwin:
	case .Termux:
		return "", "Restarting from Settings isn't supported on Android (Termux) bridges yet."
	case:
		return "", "Restarting from Settings isn't supported on this platform yet."
	}
	name := strings.trim_suffix(strings.trim_space(env_service), ".service")
	if name == "" || !bridge_service_name_safe(name) || !registered(host, name) {
		return "", "This bridge isn't running as a background service, so it can't restart itself."
	}
	l := bridgesvc.layout_for(host, name)
	if l.backend != .Systemd && l.backend != .Launchd {
		return "", "Restarting from Settings isn't supported for this service manager yet."
	}
	return name, ""
}

bridge_restart_target :: proc() -> (service: string, reason: string) {
	env, _ := os.lookup_env("HEIMDALL_BRIDGE_SERVICE_NAME", context.temp_allocator)
	return bridge_restart_target_for(bridge_service_host(), env, bridge_service_registered)
}

// bridge_restart_feature is the feature this bridge advertises (hello).
bridge_restart_feature :: proc() -> string {
	_, reason := bridge_restart_target()
	return contracts.BRIDGE_FEATURE_RESTART_V1 if reason == "" else contracts.BRIDGE_FEATURE_RESTART_UNAVAILABLE_V1
}

// A launch in preparation holds admission briefly; wait for it rather than fail.
bridge_restart_reserve :: proc() -> bool {
	deadline := time.tick_add(time.tick_now(), BRIDGE_RESTART_RESERVE_WAIT)
	for {
		if bridge_auto_update_reserve_forced() do return true
		if time.tick_diff(time.tick_now(), deadline) <= 0 do return false
		time.sleep(250 * time.Millisecond)
	}
}

bridge_restart_send_progress :: proc(conn: ^ws.Connection, command_id, stage: string, percent: int, message: string) {
	fmt.eprintfln("bridge restart: %s", message)
	_ = bridge_update_send_progress(conn, command_id, stage, percent, message)
}

bridge_restart_reply :: proc(conn: ^ws.Connection, command_id, result: string) {
	if command_id != "" do bridge_runtime_cache_command(command_id, result)
	if conn != nil && command_id != "" do _ = bridge_hub_send(conn, result)
}

bridge_hub_handle_restart_command :: proc(conn: ^ws.Connection, text: string) {
	bridge_hub_handle_restart_command_with(conn, text, {})
}

// bridge_hub_handle_restart_command_with runs one bridge_restart frame. Returns
// whether the detached service restart was started.
bridge_hub_handle_restart_command_with :: proc(conn: ^ws.Connection, text: string, h: Bridge_Restart_Hooks) -> bool {
	hooks := bridge_restart_hooks(h)
	command_id := extract_json_string(text, "command_id", "")
	defer delete(command_id)
	if cached, ok := bridge_runtime_cached_command(command_id); ok {
		if conn != nil do _ = bridge_hub_send(conn, cached)
		return false
	}
	// Restarting interrupts every session on this machine: it needs the user's
	// seal (kind bridge_restart, target = this bridge, params {"restart": true}),
	// so a Hub cannot do it alone.
	params, cause, why := bridge_sealed_op_from_frame(text, contracts.BRIDGE_RESTART_SEAL_KIND, bridge_config.daemon_id)
	if confirmed, has := sealed_bool(params, "restart"); params == nil || !has || !confirmed {
		if why == "" do cause, why = "invalid_vault_key", SEALED_MALFORMED
		fmt.println("bridge restart refused:", why)
		refused := bridge_command_failed_json(command_id, bridge_cause_wire_error(cause, why))
		defer delete(refused)
		bridge_restart_reply(conn, command_id, refused)
		return false
	}
	service, reason := hooks.target()
	if reason != "" {
		hooks.progress(conn, command_id, contracts.BRIDGE_RESTART_STATUS_FAILED, 0, reason)
		refused := bridge_command_failed_json(command_id, bridge_cause_wire_error("restart_unavailable", reason))
		defer delete(refused)
		bridge_restart_reply(conn, command_id, refused)
		return false
	}
	// One restart at a time: a second frame (another command id) joins this one.
	if _, swapped := sync.atomic_compare_exchange_strong(&bridge_restart_in_progress, false, true); !swapped {
		joined := bridge_command_result_json(command_id, "accepted", "restarting")
		defer delete(joined)
		bridge_restart_reply(conn, command_id, joined)
		return false
	}
	accepted := bridge_command_result_json(command_id, "accepted", "")
	defer delete(accepted)
	if conn != nil && command_id != "" do _ = bridge_hub_send(conn, accepted)

	fail :: proc(conn: ^ws.Connection, command_id, message: string, hooks: Bridge_Restart_Hooks, release: bool) {
		if release do hooks.release()
		sync.atomic_store(&bridge_restart_in_progress, false)
		hooks.progress(conn, command_id, contracts.BRIDGE_RESTART_STATUS_FAILED, 0, message)
		final := bridge_command_failed_json(command_id, bridge_cause_wire_error("restart_failed", message))
		defer delete(final)
		bridge_restart_reply(conn, command_id, final)
	}
	if !hooks.reserve() {
		fail(conn, command_id, BRIDGE_RESTART_MSG_BUSY, hooks, false)
		return false
	}
	hooks.progress(conn, command_id, contracts.BRIDGE_RESTART_STATUS_RESTARTING, 20, fmt.tprintf(BRIDGE_RESTART_MSG_STOPPING, hooks.agents()))
	if stopped, detail := hooks.stop(); !stopped {
		fmt.println("bridge restart: PTY host stop failed:", detail)
		fail(conn, command_id, BRIDGE_RESTART_MSG_STOP_FAILED, hooks, true)
		return false
	}
	hooks.progress(conn, command_id, contracts.BRIDGE_RESTART_STATUS_RESTARTING, 70, BRIDGE_RESTART_MSG_RESTARTING)
	exe, _ := bridge_self_exe_path(context.temp_allocator)
	if exe == "" || !hooks.spawn({exe, "service", "restart", "--service", service}) {
		fail(conn, command_id, BRIDGE_RESTART_MSG_SPAWN_FAILED, hooks, true)
		return false
	}
	hooks.watchdog(command_id)
	final := bridge_command_result_json(command_id, "succeeded", "restarting")
	defer delete(final)
	bridge_restart_reply(conn, command_id, final)
	return true
}

// The watchdog's command id (heap-owned) and its one thread.
@(private = "file")
bridge_restart_watchdog_command: string

// bridge_restart_arm_watchdog: once the service manager replaces this process the
// watchdog dies with it. Still running after BRIDGE_RESTART_WATCHDOG means the
// restart did not happen: reopen launch admission and report it through the
// runtime loop's queue (the command's connection may be gone).
bridge_restart_arm_watchdog :: proc(command_id: string) {
	context.allocator = runtime.heap_allocator()
	delete(bridge_restart_watchdog_command)
	bridge_restart_watchdog_command = strings.clone(command_id)
	thread.run(proc() {
		time.sleep(BRIDGE_RESTART_WATCHDOG)
		bridge_restart_not_replaced(bridge_restart_watchdog_command)
	})
}

bridge_restart_not_replaced :: proc(command_id: string) {
	if !sync.atomic_load(&bridge_restart_in_progress) do return
	bridge_auto_update_release_admission()
	sync.atomic_store(&bridge_restart_in_progress, false)
	fmt.eprintfln("bridge restart: %s", BRIDGE_RESTART_MSG_NOT_REPLACED)
	context.allocator = runtime.heap_allocator() // the queue frees it on the heap
	bridge_proxy_enqueue(bridge_update_progress_json(command_id, bridge_config.daemon_id, contracts.BRIDGE_RESTART_STATUS_FAILED, 0, BRIDGE_RESTART_MSG_NOT_REPLACED))
}
