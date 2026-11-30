package main

// Every PTY-host child (shell session, agent, ACP agent) starts in its own systemd
// scope, so its memory is not charged to the bridge unit's cgroup and an OOM kill
// aimed at that cgroup cannot take the bridge down with it. `systemd-run --scope`
// execs the command in place: pid, process group, stdio and exit code are the
// command's own. Linux with a reachable user manager only; anywhere else the argv
// is spawned unchanged.

import "core:os"
import "core:sync"

// Set once a probe scope has started. A failed probe is retried at the next spawn.
bridge_scope_probe_ok: bool

// An env entry the child overrides with another value would send systemd-run to a
// different (or no) user manager, so such a child is not wrapped.
BRIDGE_SCOPE_BUS_ENV :: [?]string{"XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"}

// bridge_scope_env_matches: every bus variable req sets equals the bridge's own.
bridge_scope_env_matches :: proc(env: [][2]string) -> bool {
	for kv in env {
		for name in BRIDGE_SCOPE_BUS_ENV {
			if kv[0] == name && kv[1] != os.get_env(name, context.temp_allocator) do return false
		}
	}
	return true
}

// bridge_scope_argv prefixes argv with systemd-run's scope invocation. The slice is
// temp-allocated; its strings are borrowed.
bridge_scope_argv :: proc(systemd_run: string, argv: []string) -> []string {
	// --expand-environment=no: the command reaches exec verbatim ($VAR untouched).
	// OOMPolicy=continue: an OOM-killed child does not stop the rest of the scope.
	prefix := [?]string{systemd_run, "--user", "--scope", "--quiet", "--collect", "--expand-environment=no", "-p", "OOMPolicy=continue", "--"}
	out := make([]string, len(prefix) + len(argv), context.temp_allocator)
	copy(out, prefix[:])
	copy(out[len(prefix):], argv)
	return out
}

bridge_scope_probe :: proc(systemd_run: string) -> bool {
	if systemd_run == "" do return false
	if sync.atomic_load(&bridge_scope_probe_ok) do return true
	state, _, _, err := os.process_exec(os.Process_Desc{command = bridge_scope_argv(systemd_run, {"true"})}, context.temp_allocator)
	ok := err == nil && state.success
	if ok do sync.atomic_store(&bridge_scope_probe_ok, true)
	return ok
}

// bridge_scope_spawn_request is req with its argv wrapped when a scope is available,
// else req unchanged. The wrapped argv is temp-allocated: callers still own and free
// the original req.
bridge_scope_spawn_request :: proc(req: Pty_Host_Spawn_Request) -> Pty_Host_Spawn_Request {
	out := req
	when ODIN_OS == .Linux {
		if len(req.argv) == 0 || !bridge_scope_env_matches(req.env) do return out
		// Absolute: the child's PATH may differ from the bridge's.
		context.allocator = context.temp_allocator
		systemd_run := bridge_runtime_find_on_path("systemd-run")
		if bridge_scope_probe(systemd_run) do out.argv = bridge_scope_argv(systemd_run, req.argv)
	}
	return out
}
