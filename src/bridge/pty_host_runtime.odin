package main

// BR-2: bridge spawns/controls agents via ham-pty-host instead of tmux.
//
// This is the high-level runtime layer that sits on top of the wire client
// (pty_host_client.odin) and the pre-spawn materializer (BR-1,
// bootstrap_prespawn.odin). It:
//
//   * lazily starts the per-machine ham-pty-host daemon (one per bridge, keyed on
//     the bridge's local endpoint socket dir),
//   * builds a Spawn request from a provider profile (argv + cwd=run_dir + the
//     HEIMDALL_* env from BR-1 + the resolved startup-detection JSON),
//   * maps the bridge's lifecycle ops onto the daemon control plane:
//       launch/relaunch -> host.spawn (or host.restart when already registered)
//       stop            -> host.close
//   * is gated behind a runtime flag (bridge_config.pty_host_runtime) so the tmux
//     path stays the default until DEL-1 flips it — this is the A/B switch.
//
// Event subscription (ChildExited -> status, StartupReady/Blocked/ScreenChanged)
// is layered on in BR-3; BR-2 wires the control plane + a ChildExited-to-status
// mapping helper the subscriber will call.

import local_socket "odin_test:lib/local_socket"
import agent_runtime "odin_test:lib/agent_runtime"
import contracts "odin_test:contracts"
import "base:runtime"
import "core:crypto"
import crypto_hash "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// Retry/backoff for a spawn that races daemon startup (AC-5 parity with the tmux
// launch path): the daemon may not be accepting connections the instant after we
// start it, so a spawn retries a few times with a short backoff.
PTY_HOST_SPAWN_MAX_ATTEMPTS :: 5
PTY_HOST_SPAWN_BASE_BACKOFF_MS :: 100

// Default VT geometry for a freshly spawned agent pane.
PTY_HOST_DEFAULT_ROWS :: 25
PTY_HOST_DEFAULT_COLS :: 80

// ---- runtime flag -------------------------------------------------------

// bridge_pty_host_runtime_enabled reports whether the bridge should drive agents
// DEL-1: ham-pty-host is now the ONLY agent-launch runtime — the tmux/ham-wrapper
// agent-launch path has been removed. This always returns true; the config flag
// and env override are retained as no-op compatibility shims (a "0"/"false" no
// longer re-enables the deleted tmux path). Kept as a proc so the remaining
// per-command call sites and tests compile unchanged.
bridge_pty_host_runtime_enabled :: proc() -> bool {
	return true
}

bridge_pty_host_truthy :: proc(v: string) -> bool {
	switch strings.to_lower(strings.trim_space(v)) {
	case "1", "true", "yes", "on":
		return true
	}
	return false
}

// ---- daemon lazy-start --------------------------------------------------

pty_host_daemon_started: bool
pty_host_daemon_socket:  string
pty_host_daemon_lock:    sync.Mutex

// REQ-BR-4: the daemon process THIS bridge started, kept so it can be reaped and, if
// it is still alive when its socket stops answering, retired before a replacement is
// started. Dropping the handle is how a wedged daemon (listener dead, process alive)
// came to run alongside its replacement: two daemons, the old one still holding the
// event connection and every run it had spawned. Guarded by pty_host_daemon_lock.
pty_host_daemon_process:     os.Process
pty_host_daemon_has_process: bool

// How long a retiring daemon gets after SIGTERM before SIGKILL, and after SIGKILL
// before we give up waiting on it.
PTY_HOST_DAEMON_TERM_GRACE :: 3 * time.Second
PTY_HOST_DAEMON_KILL_GRACE :: 2 * time.Second

// REQ-BR-3: bumped every time ensure_daemon starts a daemon process. The event watcher
// records it when it dials and re-dials when it moves, so it can never stay attached to
// a daemon the bridge has replaced. Read/written atomically.
pty_host_daemon_generation: u64

// pty_host_daemon_epoch is bumped whenever ensure_daemon starts OR adopts a daemon
// (the first successful ping of one this process had not yet bound to), i.e. every
// time the daemon behind the socket may have changed. The ACP runtime probe
// (acp_runtime_probe.odin) re-checks piped-spawn support when it moves: an adopted
// daemon can be an older build without it, and a daemon that was not reachable when
// the hub connection opened can come up later. Read/written atomically.
pty_host_daemon_epoch: u64

// Pty_Host_Daemon_Identity identifies the daemon currently BOUND to the socket path,
// whoever started it: a daemon binds by unlink + bind, which creates a new socket
// inode with a fresh ctime. Comparing inode AND ctime (not inode alone) matters because
// a filesystem may hand the unlinked inode number straight back to the new socket.
Pty_Host_Daemon_Identity :: struct {
	dev:        u64,
	ino:        u64,
	ctime_sec:  i64,
	ctime_nsec: i64,
}

// bridge_pty_host_daemon_identity stats the socket path. ok=false when nothing is there.
bridge_pty_host_daemon_identity :: proc(socket: string) -> (Pty_Host_Daemon_Identity, bool) {
	return bridge_os_socket_file_identity(strings.trim_prefix(socket, "unix:"))
}

// bridge_pty_host_daemon_process_running reports whether the daemon process this
// bridge started is still running, without blocking. An exited one is reaped (it is
// our child; left alone it would stay a zombie) and forgotten, as is one we cannot
// wait on at all.
bridge_pty_host_daemon_process_running :: proc(p: ^os.Process, has: ^bool) -> bool {
	if !has^ do return false
	_, err := os.process_wait(p^, 0)
	if err == os.General_Error.Timeout do return true
	// nil: it exited and was reaped just now. Anything else (ECHILD): not ours to wait
	// on. Either way process_wait has already closed the handle — closing it again
	// could close an unrelated fd that reused the number.
	has^ = false
	return false
}

// bridge_pty_host_retire_daemon_process makes sure the daemon process this bridge
// started is gone before another is started (REQ-BR-4). An exited one is just reaped.
// A live one is a daemon whose socket stopped answering — never leave it running beside
// a replacement: SIGTERM, wait, SIGKILL, wait. Returns false only if it survived both,
// in which case the caller must not start another. Caller holds pty_host_daemon_lock.
bridge_pty_host_retire_daemon_process :: proc(p: ^os.Process, has: ^bool, term_grace := PTY_HOST_DAEMON_TERM_GRACE, kill_grace := PTY_HOST_DAEMON_KILL_GRACE) -> bool {
	if !bridge_pty_host_daemon_process_running(p, has) do return true
	fmt.eprintln("bridge pty-host: the daemon this bridge started (pid", p.pid, ") is ALIVE but not answering on its socket; terminating it before starting a replacement so two daemons never run at once")
	blog_error(.pty_host_unreachable, blog_sym(.stage, .ready))
	_ = os.process_terminate(p^)
	if _, err := os.process_wait(p^, term_grace); err == nil {
		has^ = false
		return true
	}
	fmt.eprintln("bridge pty-host: daemon pid", p.pid, "ignored SIGTERM; sending SIGKILL")
	_ = os.process_kill(p^)
	if _, err := os.process_wait(p^, kill_grace); err == nil {
		has^ = false
		return true
	}
	fmt.eprintln("bridge pty-host: daemon pid", p.pid, "survived SIGKILL; NOT starting a replacement")
	return false
}

// The delivery path receives only an instance id, so retain the provider and
// profile chosen while assembling that instance's spawn request. This store
// uses the process heap explicitly: the strings outlive the request allocator
// (which is a per-test tracking allocator in the test suite).
Pty_Host_Instance_Provider :: struct { provider, profile: string }
pty_host_instance_provider_lock: sync.Mutex
pty_host_instance_providers:     map[string]Pty_Host_Instance_Provider

bridge_pty_host_track_instance_provider :: proc(instance, provider: string, profile := "") {
	if strings.trim_space(instance) == "" do return
	heap := runtime.heap_allocator()
	sync.mutex_lock(&pty_host_instance_provider_lock)
	defer sync.mutex_unlock(&pty_host_instance_provider_lock)
	if pty_host_instance_providers == nil {
		pty_host_instance_providers = make(map[string]Pty_Host_Instance_Provider, allocator = heap)
	}
	bridge_pty_host_untrack_instance_provider_locked(instance)
	pty_host_instance_providers[strings.clone(instance, heap)] = {strings.clone(provider, heap), strings.clone(profile, heap)}
}

bridge_pty_host_untrack_instance_provider :: proc(instance: string) {
	sync.mutex_lock(&pty_host_instance_provider_lock)
	defer sync.mutex_unlock(&pty_host_instance_provider_lock)
	bridge_pty_host_untrack_instance_provider_locked(instance)
}

bridge_pty_host_untrack_instance_provider_locked :: proc(instance: string) {
	heap := runtime.heap_allocator()
	if pty_host_instance_providers == nil do return
	key, value, exists := map_entry_lookup(instance)
	if !exists do return
	delete_key(&pty_host_instance_providers, key)
	delete(key, heap); delete(value.provider, heap); delete(value.profile, heap)
}

@(private = "file")
map_entry_lookup :: proc(instance: string) -> (key: string, value: Pty_Host_Instance_Provider, ok: bool) {
	for k, v in pty_host_instance_providers do if k == instance do return k, v, true
	return "", {}, false
}

// bridge_pty_host_instance_profile returns the provider and profile an instance
// was spawned with (temp-allocated; "" when untracked).
bridge_pty_host_instance_profile :: proc(instance: string) -> (provider, profile: string) {
	sync.mutex_lock(&pty_host_instance_provider_lock)
	defer sync.mutex_unlock(&pty_host_instance_provider_lock)
	if pty_host_instance_providers == nil do return "", ""
	v, exists := pty_host_instance_providers[instance]
	if !exists do return "", ""
	return strings.clone(v.provider, context.temp_allocator), strings.clone(v.profile, context.temp_allocator)
}

// Bracketed paste is PTY delivery data (provider descriptor, then profile).
bridge_pty_host_instance_wants_bracketed_paste :: proc(instance: string) -> bool {
	return pty_runtime_delivery(instance).paste_mode == .Bracketed
}

// bridge_pty_host_bin resolves the ham-pty-host binary: the HEIMDALL_HAM_PTY_HOST_BIN
// env override (set by the flake app to the matching build) wins, else PATH.
// Always an owned allocation, so the caller can free it on every path (the env value
// used to leak on each daemon start, and the literal fallback could not be freed).
bridge_pty_host_bin :: proc() -> string {
	v := os.get_env_alloc("HEIMDALL_HAM_PTY_HOST_BIN", context.allocator)
	if strings.trim_space(v) != "" do return v
	delete(v)
	if found := bridge_runtime_find_on_path("ham-pty-host"); found != "" do return found
	return strings.clone("ham-pty-host")
}

// bridge_pty_host_ensure_daemon starts the daemon once (idempotent) and returns
// its socket path. The daemon is spawned detached (its own process) listening on
// pty_host_socket_path(); we then poll a Ping until it answers or the deadline
// passes. Safe to call on every launch.
//
// BR-2a: the socket path is BRIDGE-UNIQUE (see pty_host_socket_path). A daemon
// already answering on it therefore belongs to THIS bridge — a prior instance of
// the same bridge identity (e.g. across a bridge restart), never another bridge's
// daemon. Adopting it is correct-by-identity: we never cross-wire two bridges to
// one daemon, and each bridge owns exactly one daemon serving its own agent set.
//
// F1 (iss_18f2559e88918ab5): the `ham-bridge enroll` process never hosts anything.
// Its short Hub session (vault-key delivery, atomic commit) runs the same hub loop,
// whose Hub_Connect ACP probe, hello roster and heartbeat stats all come here; it used
// to exec a ham-pty-host resolved from PATH (enroll is not given the configured
// binary) and leave it running after the process exited. In that process every caller
// gets "no host": no daemon is started, adopted, pinged or retired.
bridge_pty_host_ensure_daemon :: proc() -> (string, bool) {
	if bridge_hub_is_enroll_only_runtime() do return "", false
	sync.mutex_lock(&pty_host_daemon_lock)
	defer sync.mutex_unlock(&pty_host_daemon_lock)

	if pty_host_daemon_socket == "" {
		pty_host_daemon_socket = pty_host_socket_path()
	}
	socket := pty_host_daemon_socket
	// Under ODIN_TEST never ping, retire or spawn a daemon at a path outside the
	// test scratch root (a live bridge's socket); see pty_host_test_socket_allowed.
	if !pty_host_test_socket_allowed(socket) do return "", false
	breaker_key := strings.concatenate({"pty-host:", socket})
	defer delete(breaker_key)
	if !bridge_dependency_breaker_allow(breaker_key) do return "", false

	// Uid-separated remote mode (C3.4): ham-pty-host runs as box, started by the uid
	// helper; the bridge holds no process handle for it and only connects.
	if bridge_remote_uid_active() {
		up := bridge_remote_uid_pty_ensure(socket)
		if up && !pty_host_daemon_started {
			sync.atomic_add(&pty_host_daemon_epoch, 1)
			sync.atomic_add(&pty_host_daemon_generation, 1)
		}
		pty_host_daemon_started = pty_host_daemon_started || up
		bridge_dependency_breaker_record(breaker_key, up)
		return (socket if up else ""), up
	}

	// Already up on this bridge's own socket (this process started it, or a prior
	// instance of THIS bridge left it running across a restart)?
	answered :: proc(breaker_key: string) {
		if !pty_host_daemon_started do sync.atomic_add(&pty_host_daemon_epoch, 1)
		pty_host_daemon_started = true
		sync.atomic_store(&pty_host_daemon_silent, false)
		bridge_dependency_breaker_record(breaker_key, true)
	}
	status := bridge_pty_host_ping_status(socket)
	if status == .Pong {
		answered(breaker_key)
		return socket, true
	}
	if status == .Down do sync.atomic_store(&pty_host_daemon_silent, false)
	// F5: a daemon that accepts the connection but does not answer in time (stopped,
	// deadlocked, starved) may still be alive and still hold its children. It is
	// reported unavailable — so the Hub connection, the hosted gate (pty_host_unreachable)
	// and every caller go on — and is neither retired nor replaced: SIGKILLing a stopped
	// daemon would take down every run it hosts, and a replacement could not take the
	// socket anyway (the daemon's flock, tools/pty_host/src/daemon.rs claim_socket).
	// The breaker turns repeated calls into fast refusals until a half-open ping.
	if status == .Silent do return bridge_pty_host_daemon_silent(socket, breaker_key)

	// REQ-BR-4: never start a second daemon while the one we started is still alive.
	// Retiring it takes down every run it hosts, so first make sure it is really not
	// answering rather than momentarily busy: a few more pings over ~1.5s.
	if bridge_pty_host_daemon_process_running(&pty_host_daemon_process, &pty_host_daemon_has_process) {
		for _ in 0..<3 {
			time.sleep(500 * time.Millisecond)
			switch bridge_pty_host_ping_status(socket) {
			case .Pong:
				answered(breaker_key)
				return socket, true
			case .Silent:
				return bridge_pty_host_daemon_silent(socket, breaker_key)
			case .Down:
			}
		}
	}
	if !bridge_pty_host_retire_daemon_process(&pty_host_daemon_process, &pty_host_daemon_has_process) {
		bridge_dependency_breaker_record(breaker_key, false)
		return "", false
	}

	// Ensure the socket's parent dir exists, then spawn the daemon detached.
	if !bridge_unix_socket_prepare_parent(socket) {
		fmt.eprintln("bridge pty-host: cannot prepare socket directory", socket)
		blog_error(.pty_host_spawn_failed, blog_sym(.stage, .socket_dir))
		return "", false
	}
	bin := bridge_pty_host_bin()
	defer delete(bin)
	cmd := []string{bin, "daemon", "--socket", socket}
	// env = nil => the daemon inherits the bridge's environment. The per-agent
	// HEIMDALL_* env is delivered in each Spawn request, not the daemon's env.
	proc_handle, err := bridge_os_start_daemon(cmd)
	if err != nil {
		fmt.eprintln("bridge pty-host: failed to start daemon:", bin, err)
		blog_error(.pty_host_spawn_failed, blog_sym(.stage, .exec))
		bridge_dependency_breaker_record(breaker_key, false)
		return "", false
	}
	// The daemon outlives this call, but the handle is KEPT (REQ-BR-4): it is how the
	// next ensure_daemon reaps it once it exits, and retires it if it wedges.
	pty_host_daemon_process = proc_handle
	pty_host_daemon_has_process = true
	sync.atomic_add(&pty_host_daemon_generation, 1)

	// Poll until the daemon accepts + answers Ping.
	deadline := time.time_add(time.now(), 5 * time.Second)
	for time.now()._nsec < deadline._nsec {
		if bridge_pty_host_ping(socket) {
			sync.atomic_add(&pty_host_daemon_epoch, 1)
			pty_host_daemon_started = true
			sync.atomic_store(&pty_host_daemon_silent, false)
			bridge_dependency_breaker_record(breaker_key, true)
			return socket, true
		}
		time.sleep(50 * time.Millisecond)
	}
	fmt.eprintln("bridge pty-host: daemon did not become ready on", socket)
	blog_error(.pty_host_unreachable, blog_sym(.stage, .ready))
	bridge_dependency_breaker_record(breaker_key, false)
	return "", false
}

// ---- spawn gate ----------------------------------------------------------

// Every request that starts a child on the daemon (Spawn, Restart, pipe Spawn)
// passes this gate, so a stale daemon being retired (pty_host_stale.odin) can
// never be handed a new child between its last idle check and its stop. The
// gate closes only while no spawn is in flight and only for the swap; a spawn
// arriving meanwhile waits for the replacement daemon (same socket path) instead
// of failing.
PTY_HOST_SPAWN_GATE_WAIT :: 15 * time.Second
pty_host_spawn_gate_wait := PTY_HOST_SPAWN_GATE_WAIT // tests shorten it
PTY_HOST_SPAWN_GATE_REFUSAL :: "the PTY host is being replaced; retry shortly"

pty_host_spawn_gate_mutex:  sync.Mutex
pty_host_spawn_gate_cond:   sync.Cond
pty_host_spawn_gate_closed: bool
pty_host_spawn_in_flight:   int

pty_host_spawn_enter :: proc(wait: Maybe(time.Duration) = nil) -> bool {
	wait := wait.? or_else pty_host_spawn_gate_wait
	sync.mutex_lock(&pty_host_spawn_gate_mutex)
	defer sync.mutex_unlock(&pty_host_spawn_gate_mutex)
	deadline := time.time_add(time.now(), wait)
	for pty_host_spawn_gate_closed {
		remaining := time.diff(time.now(), deadline)
		if remaining <= 0 do return false
		_ = sync.cond_wait_with_timeout(&pty_host_spawn_gate_cond, &pty_host_spawn_gate_mutex, remaining)
	}
	pty_host_spawn_in_flight += 1
	return true
}

pty_host_spawn_leave :: proc() {
	sync.mutex_lock(&pty_host_spawn_gate_mutex)
	pty_host_spawn_in_flight -= 1
	sync.mutex_unlock(&pty_host_spawn_gate_mutex)
}

// pty_host_spawn_gate_close closes the gate; false (nothing changed) while a spawn
// is in flight or another swap holds it.
pty_host_spawn_gate_close :: proc() -> bool {
	sync.mutex_lock(&pty_host_spawn_gate_mutex)
	defer sync.mutex_unlock(&pty_host_spawn_gate_mutex)
	if pty_host_spawn_gate_closed || pty_host_spawn_in_flight > 0 do return false
	pty_host_spawn_gate_closed = true
	return true
}

pty_host_spawn_gate_open :: proc() {
	sync.mutex_lock(&pty_host_spawn_gate_mutex)
	pty_host_spawn_gate_closed = false
	sync.cond_broadcast(&pty_host_spawn_gate_cond)
	sync.mutex_unlock(&pty_host_spawn_gate_mutex)
}

// bridge_pty_host_ping sends a Ping and expects a Pong. Used both for readiness
// polling and liveness checks. Bounded by PTY_HOST_PING_TIMEOUT_MS (F5).
bridge_pty_host_ping :: proc(socket: string) -> bool {
	return bridge_pty_host_ping_status(socket) == .Pong
}

Pty_Host_Ping_Status :: enum {
	Pong,   // the daemon answered
	Down,   // nothing accepted the connection, it was closed, or the answer was not a Pong
	Silent, // the connection was accepted but no answer came within PTY_HOST_PING_TIMEOUT_MS
}

// pty_host_ping_timeout_ms is PTY_HOST_PING_TIMEOUT_MS; tests shorten it.
pty_host_ping_timeout_ms := PTY_HOST_PING_TIMEOUT_MS

bridge_pty_host_ping_status :: proc(socket: string) -> Pty_Host_Ping_Status {
	req := pty_host_encode_ping()
	defer delete(req)
	reply, status := pty_host_request_deadline_status(socket, req, pty_host_ping_timeout_ms)
	if status == .Timed_Out do return .Silent
	if status != .Ok do return .Down
	defer pty_host_reply_delete(reply)
	return .Pong if reply.kind == .Pong else .Down
}

// pty_host_daemon_silent: ensure_daemon's last ping found the daemon silent (accepting,
// not answering); its next ping that is answered or refused clears it. A breaker refusal
// in between leaves it set. The silent spell is logged once, when it starts. Atomic.
pty_host_daemon_silent: bool

// bridge_pty_host_daemon_known_silent lets a caller with a short deadline of its own skip
// a daemon round trip that cannot succeed: between the hub WS upgrade and the hello the
// Hub waits only 3 s (bridge_handlers.odin read_ws_text_blocking), less than a ping
// deadline plus a roster read on a silent daemon.
bridge_pty_host_daemon_known_silent :: proc() -> bool {
	return sync.atomic_load(&pty_host_daemon_silent)
}

// bridge_pty_host_daemon_silent is ensure_daemon's answer for a daemon that accepts
// connections but does not answer: unavailable, with a breaker failure, and nothing
// retired or started. Caller holds pty_host_daemon_lock.
bridge_pty_host_daemon_silent :: proc(socket, breaker_key: string) -> (string, bool) {
	if _, first := sync.atomic_compare_exchange_strong(&pty_host_daemon_silent, false, true); first {
		fmt.eprintln("bridge pty-host: the daemon on", socket, "accepts connections but did not answer a ping within", pty_host_ping_timeout_ms, "ms (stopped or wedged); reporting it unreachable, not replacing it")
		blog_error(.pty_host_unreachable, blog_sym(.stage, .ready))
	}
	bridge_dependency_breaker_record(breaker_key, false)
	return "", false
}

// ---- spawn-request assembly ---------------------------------------------

// bridge_pty_host_build_spawn assembles the daemon Spawn request for an instance:
// the provider argv, cwd=run_dir, the BR-1 HEIMDALL_* env (as (k,v) pairs), and
// the resolved provider startup-detection JSON (stored verbatim; HOST-2 parses).
// Returns ok=false when the provider has no runnable command. Caller owns the
// returned request's heap slices (free with bridge_pty_host_spawn_request_delete).
//
// pp is the resolved provider profile (REQ-PROF-4), nil for the default profile:
// its binary replaces the discovered path, its args follow the model flag, and its
// env layer goes before env (so the HEIMDALL_* variables always win).
bridge_pty_host_build_spawn :: proc(instance_id, run_dir, provider, model, agent_token: string, env: []string, display_name := "", timeout_seconds: u64 = 0, permission_mode := "", pp: ^Provider_Profile = nil) -> (Pty_Host_Spawn_Request, bool) {
	if strings.trim_space(provider) == "" || strings.trim_space(model) == "" do return {}, false
	if !bridge_provider_launch_allowed(provider, pp) do return {}, false
	if pp != nil {
		if !profile_has_model(pp,provider,model) do return {},false
	} else if !bridge_provider_catalog_has_model(provider,model) { return {},false }
	profile, profile_ok := bridge_provider_catalog_profile(provider)
	if !profile_ok do return {}, false
	resolved_path: string
	path_ok: bool
	if pp != nil && pp.config.binary_path != "" {
		// A bare-name override resolves on the profile's PATH, like every probe.
		profile_env, env_ok := profile_child_env(pp)
		if !env_ok do return {}, false
		resolved_path, path_ok = bridge_provider_resolve_binary(bridge_provider_descriptor(provider), pp, profile_env)
	} else {
		resolved_path, path_ok = bridge_provider_resolve_path(provider)
	}
	if !path_ok do return {}, false
	defer delete(resolved_path)
	profile.command = []string{resolved_path}
	full_env := env
	if pp != nil {
		profile.extra_args = profile_tokenize_args(pp.config.launch_args)
		plan := profile_env_plan(pp)
		layered := make([dynamic]string, context.temp_allocator)
		for kv in plan.set do append(&layered, strings.concatenate({kv[0], "=", kv[1]}, context.temp_allocator))
		// A fallback (e.g. SSH_CONNECTION for a private sign-in) fills only what
		// neither this env nor the bridge's own environment sets.
		if len(plan.fallback) > 0 {
			base, _ := os.environ(context.temp_allocator)
			for kv in plan.fallback {
				if profile_env_value(env, kv[0]) == "" && profile_env_value(base, kv[0]) == "" {
					append(&layered, strings.concatenate({kv[0], "=", kv[1]}, context.temp_allocator))
				}
			}
		}
		append(&layered, ..env)
		full_env = layered[:]
	} else {
		profile.extra_args = bridge_pty_host_default_profile_args(provider)
	}
	profile.extension_expected = bridge_provider_launch_extension_expected(profile,pp.profile_id if pp != nil else "")
	bridge_startup_set_expectation(instance_id, agent_token, profile.extension_expected)
	req, ok := bridge_pty_host_build_spawn_for_profile(instance_id, run_dir, profile, model, agent_token, full_env, display_name, timeout_seconds, permission_mode)
	// Delivery key data resolves per profile (CONTRACT-17).
	if ok && pp != nil do bridge_pty_host_track_instance_provider(instance_id, provider, pp.profile_id)
	return req, ok
}

// Args of a launch without a provider profile: for the Codex_Plugin extension
// kind, the overrides that load this bridge's own extension instead of the
// shared newest release (provider_extension_codex_own.odin). Other kinds get none.
bridge_pty_host_default_profile_args :: proc(provider: string) -> []string {
	if bridge_extension_kind(provider) != .Codex_Plugin do return nil
	return bridge_codex_own_launch_args()
}

// Assemble the launch from the already resolved, immutable catalog profile.
bridge_pty_host_build_spawn_for_profile :: proc(instance_id, run_dir: string, profile: Bridge_Provider_Profile, model, agent_token: string, env: []string, display_name := "", timeout_seconds: u64 = 0, permission_mode := "") -> (Pty_Host_Spawn_Request, bool) {
	agent_argv := bridge_runtime_agent_argv_for_profile(profile, model, agent_token, instance_id, permission_mode)
	if len(agent_argv) == 0 do return {}, false

	cloned_argv := make([]string, len(agent_argv))
	for a, i in agent_argv { cloned_argv[i] = strings.clone(a) }
	delete(agent_argv)
	// REQ-SBX-2: a registered sandbox launch runs the provider CLI inside a box
	// through the host wrapper; pty-host still owns the terminal.
	wrapped, sandbox := bridge_sandbox_spawn_argv(instance_id, cloned_argv, env)
	switch sandbox {
	case .Host:
	case .Wrapped:
		for a in cloned_argv do delete(a)
		delete(cloned_argv)
		cloned_argv = wrapped
	case .Refused:
		// Fail closed: a sandbox launch never falls back to running on the host.
		for a in cloned_argv do delete(a)
		delete(cloned_argv)
		return {}, false
	}

	detect_json := bridge_runtime_startup_detection_arg(profile.startup_detection, profile.name)
	// The optional environment key fences StartupInput and StartupLaunch; existing
	// clients and Spawn codecs remain wire-compatible.
	env_pairs := bridge_pty_host_env_pairs(env)
	spawn_env := make([dynamic][2]string, len(env_pairs), len(env_pairs) + 1)
	copy(spawn_env[:], env_pairs)
	delete(env_pairs)
	append(&spawn_env, [2]string{strings.clone("HEIMDALL_STARTUP_KEY"), bridge_local_hash_token(agent_token)})
	// C3.3 remote mode: the owner's sealed Claude credential, refetched for THIS launch
	// (If-None-Match) and set in this agent's env only. No-op on a local bridge.
	// The other Claude credential variable is dropped from the pairs and from what
	// ham-pty-host inherits.
	cred_other := bridge_remote_provider_credential_into_spawn(&spawn_env, profile.name)
	// The agent never inherits this bridge's own secrets or [bridge].agent_env_deny.
	removals := bridge_agent_env_removals(bridge_agent_env_inherited(), spawn_env[:], bridge_remote_credential_deny(bridge_config.agent_env_deny, cred_other))
	append(&spawn_env, ..removals)
	delete(removals)
	req := Pty_Host_Spawn_Request{
		instance         = strings.clone(instance_id),
		argv             = cloned_argv,
		cwd              = strings.clone(run_dir),
		has_cwd          = true,
		env              = spawn_env[:],
		detect           = detect_json,
		has_detect       = strings.trim_space(detect_json) != "",
		display_name     = strings.clone(display_name),
		has_display_name = strings.trim_space(display_name) != "",
		has_timeout_seconds = timeout_seconds > 0,
		timeout_seconds     = timeout_seconds,
		rows                = PTY_HOST_DEFAULT_ROWS,
		cols                = PTY_HOST_DEFAULT_COLS,
	}
	bridge_pty_host_track_instance_provider(instance_id, profile.name)
	return req, true
}

// bridge_pty_host_env_pairs converts BR-1's "KEY=VALUE" env slice into the
// (key,value) pairs the Spawn codec wants. Entries without '=' are skipped. In
// uid-separated remote mode HOME/USER/LOGNAME are box's (remote_uid_agent_env_pair).
bridge_pty_host_env_pairs :: proc(env: []string) -> [][2]string {
	out := make([dynamic][2]string)
	for e in env {
		if eq := strings.index_byte(e, '='); eq > 0 {
			append(&out, [2]string{strings.clone(e[:eq]), strings.clone(remote_uid_agent_env_pair(e[:eq], e[eq + 1:]))})
		}
	}
	return out[:]
}

bridge_pty_host_spawn_request_delete :: proc(req: Pty_Host_Spawn_Request) {
	if req.instance != "" do delete(req.instance)
	for a in req.argv do delete(a)
	if req.argv != nil do delete(req.argv)
	if req.cwd != "" do delete(req.cwd)
	// Values are wiped before they are freed: a launch env can carry a credential (C3.3).
	for kv in req.env {
		if len(kv[1]) > 0 do crypto.zero_explicit(raw_data(kv[1]), len(kv[1]))
		delete(kv[0]); delete(kv[1])
	}
	if req.env != nil do delete(req.env)
	if req.detect != "" do delete(req.detect)
	if req.display_name != "" do delete(req.display_name)
	if req.kind != "" do delete(req.kind)
	if req.tee_path != "" do delete(req.tee_path)
}

// ---- control-plane ops --------------------------------------------------

// bridge_pty_host_spawn spawns (or restarts) an instance on the daemon with
// AC-5-style retry/backoff. If the instance is already registered the daemon
// returns an Error; the caller should use bridge_pty_host_restart for a known
// relaunch. Returns (pid, true) on Spawned.
bridge_pty_host_spawn :: proc(socket: string, req: Pty_Host_Spawn_Request) -> (i32, bool) {
	pid, ok, err_msg := bridge_pty_host_spawn_detailed(socket, req)
	delete(err_msg)
	return pid, ok
}

// bridge_pty_host_spawn_detailed is bridge_pty_host_spawn that also says WHY a spawn
// failed: the daemon's own Error message when it refused, or a fixed description when
// it never answered. err_msg is "" on success; the caller owns it either way.
bridge_pty_host_spawn_detailed :: proc(socket: string, req: Pty_Host_Spawn_Request) -> (pid: i32, ok: bool, err_msg: string) {
	if !pty_host_spawn_enter() do return 0, false, strings.clone(PTY_HOST_SPAWN_GATE_REFUSAL)
	defer pty_host_spawn_leave()
	frame := pty_host_encode_spawn(bridge_scope_spawn_request(req))
	defer delete(frame)
	for attempt in 1..=PTY_HOST_SPAWN_MAX_ATTEMPTS {
		reply, rok := pty_host_request(socket, frame)
		if rok {
			defer pty_host_reply_delete(reply)
			if reply.kind == .Spawned do return reply.pid, true, ""
			if reply.kind == .Error {
				fmt.eprintln("bridge pty-host spawn error:", reply.message)
				return 0, false, strings.clone(reply.message)
			}
		}
		if attempt < PTY_HOST_SPAWN_MAX_ATTEMPTS do bridge_pty_host_backoff(attempt)
	}
	return 0, false, strings.clone("the pty-host daemon did not answer the spawn request")
}

// bridge_pty_host_restart re-spawns an instance from its remembered spec. Maps
// the bridge's relaunch/wake of an already-registered instance.
bridge_pty_host_restart :: proc(socket, instance: string) -> (i32, bool) {
	if !pty_host_spawn_enter() {
		fmt.eprintln("bridge pty-host restart refused:", PTY_HOST_SPAWN_GATE_REFUSAL)
		return 0, false
	}
	defer pty_host_spawn_leave()
	frame := pty_host_encode_restart(instance)
	defer delete(frame)
	reply, ok := pty_host_request(socket, frame)
	if !ok do return 0, false
	defer pty_host_reply_delete(reply)
	if reply.kind == .Restarted do return reply.pid, true
	if reply.kind == .Error do fmt.eprintln("bridge pty-host restart error:", reply.message)
	return 0, false
}

// bridge_pty_host_close SIGTERM->SIGKILL + unregisters an instance. Maps stop.
bridge_pty_host_close :: proc(socket, instance: string) -> bool {
	frame := pty_host_encode_close(instance)
	defer delete(frame)
	reply, ok := pty_host_request(socket, frame)
	if !ok do return false
	defer pty_host_reply_delete(reply)
	closed := reply.kind == .Closed
	if closed do bridge_pty_host_untrack_instance_provider(instance)
	return closed
}

// bridge_pty_host_list enumerates registered agents. Caller owns the reply.
// Read-only, so bounded (F5): a daemon that stops answering between ensure_daemon's
// ping and this list gives ok=false — the same "no complete roster, decide nothing"
// every caller already handles for a daemon that went away — instead of parking the
// caller (a reconcile pass, the exit sweep, a heartbeat) until it resumes.
bridge_pty_host_list :: proc(socket: string) -> (Pty_Host_Reply, bool) {
	frame := pty_host_encode_list()
	defer delete(frame)
	reply, ok := pty_host_request_deadline(socket, frame, PTY_HOST_QUERY_TIMEOUT_MS)
	if !ok do return {}, false
	if reply.kind != .Agent_List { pty_host_reply_delete(reply); return {}, false }
	return reply, true
}

// bridge_pty_host_is_registered reports whether instance appears in the daemon's
// current agent list (used to decide spawn vs restart on a relaunch).
bridge_pty_host_is_registered :: proc(socket, instance: string) -> bool {
	reply, ok := bridge_pty_host_list(socket)
	if !ok do return false
	defer pty_host_reply_delete(reply)
	for a in reply.agents do if a.instance_id == instance do return true
	return false
}

bridge_pty_host_backoff :: proc(attempt: int) {
	ms := PTY_HOST_SPAWN_BASE_BACKOFF_MS
	for _ in 1..<attempt do ms *= 2
	time.sleep(time.Duration(ms) * time.Millisecond)
}

// ---- message/prompt/nudge delivery (BR-3) -------------------------------
//
// In the tmux/wrapper model the ham-wrapper received a hub push and injected a
// one-line notice into the pane via tmux.send_text(pane, msg, enter=true) (type
// the text, then press Enter). In the wrapper-free model the bridge does the same
// thing directly against the daemon: host.input(instance, text) followed by
// two host.key(instance, Enter) calls. bridge_pty_host_deliver_line is that primitive; the
// hub-push handlers translate each notification into a single notice line exactly
// as the wrapper did, then call it.

bridge_pty_host_paste_wrap :: proc(text: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "\x1b[200~")
	for i in 0..<len(text) {
		c := text[i]
		if c == '\x1b' || c == '\r' || c == '\n' do continue
		strings.write_byte(&b, c)
	}
	strings.write_string(&b, "\x1b[201~")
	return strings.to_string(b)
}

// Types the line and submits it with the instance's PTY delivery key data
// (by default Enter twice, for TUIs that take the first Enter as a newline).
// No interrupt key and no idle gate: callers that must not type into a busy
// turn go through the runtime interface's queue (runtime_pty.odin).
bridge_pty_host_deliver_line :: proc(socket, instance, text: string) -> bool {
	return pty_runtime_execute(socket, instance, text, .Queue, pty_runtime_delivery(instance))
}

// bridge_pty_host_send_oneway writes a data-plane frame that expects no reply
// (Input/Key/Resize on an attached instance). Dials, sends, closes.
bridge_pty_host_send_oneway :: proc(socket: string, frame: []byte) -> bool {
	fd, ok := pty_host_dial(socket)
	if !ok do return false
	defer local_socket.close(fd)
	return pty_host_send_all(fd, frame)
}

// bridge_pty_host_deliver_raw_input delivers raw input bytes directly to the agent's
// PTY stdin via CtlMsg::Input to the ham-pty-host daemon socket.
bridge_pty_host_deliver_raw_input_socket_bytes :: proc(socket, instance: string, data: []byte) -> bool {
	// A runtime that owns its own input (ACP) maps keystrokes to turn input.
	// Shell sessions and PTY agents have no runtime hook: the bytes are typed.
	if rt := bridge_runtime_owner(instance); rt != nil && rt.raw_input != nil do return rt.raw_input(instance, data)
	if strings.trim_space(socket) == "" || strings.trim_space(instance) == "" do return false
	frame := pty_host_encode_input(instance, data)
	defer delete(frame)
	return bridge_pty_host_send_oneway(socket, frame)
}

bridge_pty_host_deliver_raw_input_socket_string :: proc(socket, instance, data: string) -> bool {
	return bridge_pty_host_deliver_raw_input_socket_bytes(socket, instance, transmute([]byte)data)
}

bridge_pty_host_deliver_raw_input_bytes :: proc(instance: string, data: []byte) -> bool {
	if strings.trim_space(instance) == "" do return false
	socket, ok := bridge_pty_host_ensure_daemon()
	if !ok do return false
	return bridge_pty_host_deliver_raw_input_socket_bytes(socket, instance, data)
}

bridge_pty_host_deliver_raw_input_string :: proc(instance, data: string) -> bool {
	return bridge_pty_host_deliver_raw_input_bytes(instance, transmute([]byte)data)
}

bridge_pty_host_deliver_raw_input :: proc{
	bridge_pty_host_deliver_raw_input_bytes,
	bridge_pty_host_deliver_raw_input_string,
	bridge_pty_host_deliver_raw_input_socket_bytes,
	bridge_pty_host_deliver_raw_input_socket_string,
}

// bridge_pty_host_deliver_resize delivers a window resize request directly to the
// agent's PTY and VT screen model via CtlMsg::Resize to the ham-pty-host daemon socket.
bridge_pty_host_deliver_resize_socket :: proc(socket, instance: string, rows, cols: u16) -> bool {
	if strings.trim_space(socket) == "" || strings.trim_space(instance) == "" || rows == 0 || cols == 0 do return false
	frame := pty_host_encode_resize(instance, rows, cols)
	defer delete(frame)
	return bridge_pty_host_send_oneway(socket, frame)
}

bridge_pty_host_deliver_resize_default :: proc(instance: string, rows, cols: u16) -> bool {
	if strings.trim_space(instance) == "" || rows == 0 || cols == 0 do return false
	socket, ok := bridge_pty_host_ensure_daemon()
	if !ok do return false
	return bridge_pty_host_deliver_resize_socket(socket, instance, rows, cols)
}

bridge_pty_host_deliver_resize :: proc{
	bridge_pty_host_deliver_resize_default,
	bridge_pty_host_deliver_resize_socket,
}

// bridge_pty_host_deliver_shell_input delivers raw input bytes directly to a shell's
// PTY stdin via CtlMsg::Input to the ham-pty-host daemon socket.
bridge_pty_host_deliver_shell_input_string :: proc(shell_id: string, data: string) -> bool {
	return bridge_pty_host_deliver_raw_input(shell_id, data)
}

bridge_pty_host_deliver_shell_input_bytes :: proc(shell_id: string, data: []byte) -> bool {
	return bridge_pty_host_deliver_raw_input(shell_id, data)
}

bridge_pty_host_deliver_shell_input_socket_string :: proc(socket, shell_id: string, data: string) -> bool {
	return bridge_pty_host_deliver_raw_input(socket, shell_id, data)
}

bridge_pty_host_deliver_shell_input_socket_bytes :: proc(socket, shell_id: string, data: []byte) -> bool {
	return bridge_pty_host_deliver_raw_input(socket, shell_id, data)
}

bridge_pty_host_deliver_shell_input :: proc{
	bridge_pty_host_deliver_shell_input_string,
	bridge_pty_host_deliver_shell_input_bytes,
	bridge_pty_host_deliver_shell_input_socket_string,
	bridge_pty_host_deliver_shell_input_socket_bytes,
}

// bridge_pty_host_deliver_shell_resize delivers a window resize request directly to a
// shell's PTY and VT screen model via CtlMsg::Resize to the ham-pty-host daemon socket.
bridge_pty_host_deliver_shell_resize_default :: proc(shell_id: string, rows, cols: u16) -> bool {
	return bridge_pty_host_deliver_resize(shell_id, rows, cols)
}

bridge_pty_host_deliver_shell_resize_socket :: proc(socket, shell_id: string, rows, cols: u16) -> bool {
	return bridge_pty_host_deliver_resize(socket, shell_id, rows, cols)
}

bridge_pty_host_deliver_shell_resize :: proc{
	bridge_pty_host_deliver_shell_resize_default,
	bridge_pty_host_deliver_shell_resize_socket,
}


// bridge_pty_host_message_notice renders the agent_message notice text (pure, so
// it is unit-testable). Names the documented `ham-ctl chat read` verb (no `agent` prefix).
// The sender comes from the Hub, so it is folded to one short line of plain text.
bridge_pty_host_message_notice :: proc(sender: string, sender_display_name: string = "") -> string {
	ta := context.temp_allocator
	s := bridge_pty_notice_text(sender_display_name, PTY_NOTICE_NAME_MAX, ta)
	if s == "" do s = bridge_pty_notice_text(sender, PTY_NOTICE_NAME_MAX, ta)
	if s == "" do s = "user"
	return strings.concatenate({"New message from ", s, " \u2014 run '" + agent_runtime.CTL_SHIM_INVOCATION + " chat read' to view."})
}

// bridge_pty_host_unread_notice is the sender-neutral notice a PTY agent gets
// for its unread messages (coalesced queue notice, Send now). Static text.
bridge_pty_host_unread_notice :: proc() -> string {
	return "New messages \u2014 run '" + agent_runtime.CTL_SHIM_INVOCATION + " chat read' to view them."
}

// bridge_pty_host_task_nudge_notice renders the task-nudge notice text (pure).
bridge_pty_host_task_nudge_notice :: proc(task_id, target_role: string, task_title: string = "") -> string {
	ta := context.temp_allocator
	tid := bridge_pty_notice_text(task_id, PTY_NOTICE_NAME_MAX, ta)
	if tid == "" do tid = "unknown"
	role := bridge_pty_notice_text(target_role, PTY_NOTICE_NAME_MAX, ta)
	if role == "" do role = "participant"
	// A sealed title is opened first, so its plaintext is folded too.
	title := bridge_pty_notice_text(bridge_decrypt_embedded_vault_tokens(task_title, ta), PTY_NOTICE_TITLE_MAX, ta)
	if title != "" {
		return strings.concatenate({"Nudge: you have been nudged on \"", title, "\" (", tid, ") (", role, "). Run '" + agent_runtime.CTL_SHIM_INVOCATION + " task list' and complete your assignment."})
	}
	return strings.concatenate({"Nudge: you have been nudged on ", tid, " (", role, "). Run '" + agent_runtime.CTL_SHIM_INVOCATION + " task list' and complete your assignment."})
}

// bridge_shell_run_notice renders the line an agent sees when one of its BACKGROUND
// runs finishes or is killed (REQ-SHELL-5 §1).
//
// The SESSION ID leads, because it is the handle the agent was given when the run was
// backgrounded and it is what `shell log` takes — the notice is only useful if the
// agent can act on it without a lookup. Status and exit code follow when known.
//
// NO OUTPUT, not even a tail. Output lives on this host and is read on demand; pasting
// it into the agent's pane would both flood the pane and defeat the rule that output
// never travels with status. The closing instruction points at the command that fetches
// it, which is the whole of what the agent needs.
//
// Pure and testable, like bridge_pty_host_task_nudge_notice above. Caller owns the
// returned string.
bridge_shell_run_notice :: proc(session_id, status, exit_code: string) -> string {
	ta := context.temp_allocator
	sid := bridge_pty_notice_text(session_id, PTY_NOTICE_NAME_MAX, ta)
	if sid == "" do sid = "unknown"
	st := bridge_pty_notice_text(status, PTY_NOTICE_NAME_MAX, ta)
	if st == "" do st = "exited"
	code := bridge_pty_notice_text(exit_code, PTY_NOTICE_NAME_MAX, ta)
	if code != "" {
		return strings.concatenate({"Shell run ", sid, " ", st, " (exit ", code, "). Run '" + agent_runtime.CTL_SHIM_INVOCATION + " shell log ", sid, "' to read its output."})
	}
	return strings.concatenate({"Shell run ", sid, " ", st, ". Run '" + agent_runtime.CTL_SHIM_INVOCATION + " shell log ", sid, "' to read its output."})
}

// bridge_pty_host_deliver_message renders the same notice the wrapper produced for
// an agent_message push and delivers it. Plain delivery never presses an
// interrupt key (CONTRACT-05): interrupting is an explicit user mode.
bridge_pty_host_deliver_message :: proc(socket, instance, sender: string) -> bool {
	msg := bridge_pty_host_message_notice(sender)
	defer delete(msg)
	return bridge_pty_host_deliver_line(socket, instance, msg)
}

// bridge_pty_host_deliver_task_nudge delivers the task-nudge notice. MEM-6: when
// the hub supplies a human_message it is delivered as one plain line (context-rich line);
// otherwise we fall back to the legacy generated notice for backwards compat with
// older hubs that don't populate human_message. Notices never interrupt (CONTRACT-07).
bridge_pty_host_deliver_task_nudge :: proc(socket, instance, task_id, target_role: string, human_message: string = "", task_title: string = "") -> bool {
	msg := bridge_pty_host_task_nudge_line(task_id, target_role, human_message, task_title)
	defer delete(msg)
	return bridge_pty_host_deliver_line(socket, instance, msg)
}

// bridge_pty_host_task_nudge_line picks the line to deliver for a task nudge: the
// hub's human_message (folded to one plain line) when present, else the legacy generated notice
// (backwards compat with hubs that don't populate human_message). Pure/testable.
// Caller owns the returned string.
bridge_pty_host_task_nudge_line :: proc(task_id, target_role, human_message: string, task_title: string = "") -> string {
	// The Hub's human_message is typed into the terminal: one plain line, capped.
	opened := bridge_decrypt_embedded_vault_tokens(human_message, context.temp_allocator)
	if line := bridge_pty_notice_text(opened, PTY_NOTICE_LINE_MAX); line != "" do return line
	else do delete(line)
	return bridge_pty_host_task_nudge_notice(task_id, target_role, task_title)
}

// bridge_pty_host_deliver_notice delivers an arbitrary prefixed nudge/notice line
// (title-nudge, startup prompt) verbatim.
bridge_pty_host_deliver_notice :: proc(socket, instance, notice: string) -> bool {
	return bridge_pty_host_deliver_line(socket, instance, notice)
}

// bridge_pty_host_deliver_to_agent is the single entry the hub-push handlers call
// in the wrapper-free path: it ensures the daemon is up, then renders+delivers the
// notice for the given kind ("message" | "task_nudge"). Returns false if the daemon
// is unavailable or the delivery fails.
bridge_pty_host_deliver_to_agent :: proc(instance, kind, sender, task_id, target_role: string, human_message: string = "", task_title: string = "") -> bool {
	socket, ok := bridge_pty_host_ensure_daemon()
	if !ok do return false
	switch kind {
	case "message":
		return bridge_pty_host_deliver_message(socket, instance, sender)
	case "task_nudge":
		return bridge_pty_host_deliver_task_nudge(socket, instance, task_id, target_role, human_message, task_title)
	}
	return false
}

// ---- UI capture proxy (BR-4) --------------------------------------------

// bridge_pty_host_capture_result serves a UI pane_capture_request by proxying
// host.capture(instance): it ensures the daemon, requests one Screen snapshot,
// joins the rendered lines into pane text (honoring the request's line_limit),
// and builds the pane_capture_result JSON in the SAME shape the wrapper produced.
// On any failure it returns a failed result with a stable error_code so the UI
// surfaces a clean message instead of hanging on a pending capture.
bridge_pty_host_capture_result :: proc(pending: Bridge_Pane_Capture_Pending) -> string {
	socket, ok := bridge_pty_host_ensure_daemon()
	if !ok {
		return bridge_pane_capture_result_json(pending, false, "host_unavailable", "The ham-pty-host daemon is not available.", "", 0, false)
	}
	frame := pty_host_encode_capture(pending.agent_instance_id)
	defer delete(frame)
	reply, rok := pty_host_request_deadline(socket, frame, PTY_HOST_QUERY_TIMEOUT_MS)
	if !rok || reply.kind != .Screen {
		if rok do pty_host_reply_delete(reply)
		return bridge_pane_capture_result_json(pending, false, "capture_failed", "No screen snapshot was returned for this agent.", "", 0, false)
	}
	defer pty_host_reply_delete(reply)
	output, line_count, truncated := bridge_pty_host_screen_to_output(reply.screen.lines, pending.line_limit)
	defer delete(output)
	return bridge_pane_capture_result_json(pending, true, "", "", output, line_count, truncated)
}

// bridge_pty_host_screen_to_output joins a captured screen's rendered lines into
// pane text, keeping only the LAST line_limit lines (the tail, matching the tmux
// capture semantics) and reporting the emitted line count + whether the screen was
// truncated to the tail. Caller owns the returned string.
bridge_pty_host_screen_to_output :: proc(lines: []string, line_limit: int) -> (output: string, line_count: int, truncated: bool) {
	start := 0
	trunc := false
	if line_limit > 0 && len(lines) > line_limit {
		start = len(lines) - line_limit
		trunc = true
	}
	tail := lines[start:]
	joined := strings.join(tail, "\n")
	if start > 0 && len(lines) > 0 && strings.has_prefix(lines[0], "\x1b[?1049h") {
		defer delete(joined)
		prefix := "\x1b[?1049h\x1b[?25l" if strings.has_prefix(lines[0], "\x1b[?1049h\x1b[?25l") else "\x1b[?1049h"
		return strings.concatenate({prefix, joined}), len(tail), trunc
	}
	return joined, len(tail), trunc
}

// bridge_pty_host_pane_hash computes the SHA256 hex string for pane content.
// Caller owns the returned string.
bridge_pty_host_pane_hash :: proc(s: string, allocator := context.allocator) -> string {
	buf: [32]byte
	crypto_hash.hash_string_to_buffer(.SHA256, s, buf[:])
	hex_bytes := hex.encode(buf[:], allocator)
	return string(hex_bytes)
}

// bridge_pty_host_evaluate_pane evaluates rendered screen lines against since_hash.
// If since_hash matches the computed SHA256 hash of the output tail, returns unchanged: true
// with empty output payload. If different or no since_hash, returns unchanged: false with
// output, line_count, and truncated flag. Caller owns the returned hash and output strings.
bridge_pty_host_evaluate_pane :: proc(lines: []string, line_limit: int, since_hash: string) -> (unchanged: bool, hash_val: string, output: string, line_count: int, truncated: bool) {
	out, count, trunc := bridge_pty_host_screen_to_output(lines, line_limit)
	h := bridge_pty_host_pane_hash(out)
	trimmed_since := strings.trim_space(since_hash)
	if trimmed_since != "" && (h == trimmed_since || strings.equal_fold(h, trimmed_since)) {
		delete(out)
		return true, h, "", 0, false
	}
	return false, h, out, count, trunc
}

// bridge_pty_host_get_pane proxies host.capture against the pty-host daemon,
// computes the screen output hash, and evaluates against since_hash (REQ-PANE-2).
// Returns (ok, unchanged, hash, output, line_count, truncated, cursor_row, cursor_col, err_msg).
// Caller owns returned hash and output strings when present.
bridge_pty_host_get_pane :: proc(instance_id: string, since_hash: string, line_limit: int, width: int) -> (ok: bool, unchanged: bool, hash: string, output: string, line_count: int, truncated: bool, cursor_row: int, cursor_col: int, err_msg: string) {
	_ = width
	trimmed_id := strings.trim_space(instance_id)
	if trimmed_id == "" {
		return false, false, "", "", 0, false, 0, 0, "missing agent_instance_id"
	}

	socket, ok_daemon := bridge_pty_host_ensure_daemon()
	if !ok_daemon {
		return false, false, "", "", 0, false, 0, 0, "The ham-pty-host daemon is not available."
	}

	frame := pty_host_encode_capture(trimmed_id)
	defer delete(frame)
	reply, rok := pty_host_request_deadline(socket, frame, PTY_HOST_QUERY_TIMEOUT_MS)
	if !rok || reply.kind != .Screen {
		if rok do pty_host_reply_delete(reply)
		return false, false, "", "", 0, false, 0, 0, "No screen snapshot was returned for this agent."
	}
	defer pty_host_reply_delete(reply)

	unchanged_val, h, out, count, trunc := bridge_pty_host_evaluate_pane(reply.screen.lines, line_limit, since_hash)
	return true, unchanged_val, h, out, count, trunc, int(reply.screen.cursor_row), int(reply.screen.cursor_col), ""
}

// ---- event->status mapping (consumed by the BR-3 subscriber) ------------

// bridge_pty_host_apply_child_exited maps a ChildExited event to the bridge's
// runtime status. The child is gone, so we drop the launch record and mark the
// instance stopped/idle; the stop-intent guard inside the status layer prevents a
// deliberately-stopped instance from being resurrected. Restart-reap (a superseded
// launch closing an older child) is handled at launch time via
// bridge_pty_host_reap_superseded, not here.
Bridge_Process_Exit :: struct { pid, code: i32, run_count: int }

bridge_pty_host_apply_child_exited :: proc(instance: string, code: i32, observe := bridge_instance_probe) {
	if strings.trim_space(instance) == "" do return
	if sync.atomic_load(&pty_host_stale_pending) do sync.atomic_store(&acp_probe_next_retry_ns, 1)
	bridge_pty_host_publish_agent_exit(instance, code, observe)

	// An agent run (agent_run.odin) is not a shell session: it has its own store and
	// its own exit path, and never appears in the shell session map.
	if strings.has_prefix(instance, AGENT_RUN_ID_PREFIX) {
		agent_run_on_child_exited(instance, code)
		return
	}
	// The shared browser (hosted_process_browser.odin) is not a shell session either.
	if strings.has_prefix(instance, BROWSER_HOSTED_KEY_PREFIX) {
		browser_hosted_child_exited(instance, code)
		return
	}

	// Emit shell_exited WS event for any T4-registered shell session matching this daemon shell_id.
	// An OWNED snapshot: session_id is read after the map lock is released and after
	// the finalize below has mutated the entry.
	//
	// The finalize is shared with the exit safety nets (shell_exit_sweep.odin): the
	// periodic sweep and a refused kill report through the very same path, and its
	// exit claim makes a late or duplicate ChildExited for an already-reported run a
	// no-op instead of a second shell_exited.
	if sess, ok := bridge_shell_session_snapshot_by_shell_id(&bridge_shell_session_map, instance); ok {
		defer bridge_shell_session_snapshot_destroy(&bridge_shell_session_map, sess)
		data_dir := bridge_shell_data_dir()
		defer delete(data_dir)
		_ = bridge_shell_session_finalize_exit(&bridge_shell_session_map, sess.session_id, int(code), true, data_dir)
	}
}

// A host event has an instance ID and code but no PID. Correlate it with the
// current tombstone before changing status and retain the proof, so pushing the
// status does not run a daemon RPC on the Bridge's Hub websocket loop.
bridge_pty_host_publish_agent_exit :: proc(instance: string, event_code: i32, observe: proc(id: string) -> Bridge_Instance_Probe_Result) {
	lifecycle := bridge_agent_lifecycle_enter(instance)
	defer bridge_agent_lifecycle_leave(lifecycle)
	snapshot, found := bridge_runtime_instance_snapshot(instance)
	if !found || snapshot.startup.pty_pid <= 0 || snapshot.startup.rec.run_count <= 0 do return
	proof := observe(instance)
	bridge_instance_probe_bind(&proof, snapshot.startup.pty_pid, snapshot.startup.rec.run_count, "")
	code, has_code := proof.exit_code.?
	if proof.state != "exited" || !has_code || code != event_code do return
	if !bridge_agent_publish_exit_bound(instance, proof.pid, code, proof.run_count) do return
	// The run's hosted ledger record is done with (hosted_process_agent.odin). Lifecycle lock, then
	// the kind lock: the order a launch takes them in.
	agent_hosted_forget(instance, proof.run_count)
}

// bridge_agent_publish_exit_bound publishes one child's exit, bound to the pid and run it was
// spawned (or adopted) as: the evidence the Hub requires for a terminal status. false when the
// instance's current run is another one, or this run's exit was already handed on. The caller holds
// the instance's lifecycle lock (the ChildExited path, or the hosted pass's claim).
bridge_agent_publish_exit_bound :: proc(instance: string, pid, code: i32, run_count: int) -> bool {
	if pid <= 0 || run_count <= 0 do return false
	snapshot, found := bridge_runtime_instance_snapshot(instance)
	if !found || snapshot.startup.pty_pid != pid || snapshot.startup.rec.run_count != run_count do return false
	launch_key := strings.clone(snapshot.startup.rec.token_hash, context.temp_allocator)
	if bridge_agent_launch_exit_reported(instance, launch_key) do return false
	fmt.println("bridge pty-host: child exited", instance, "pid", pid, "code", code)
	bridge_runtime_child_exited(instance)
	// A sandbox launch's child is the wrapper: report how its box ended (§5.10).
	bridge_sandbox_on_box_exit(instance)
	// bridge_log relay: an agent that dies within BLOG_EARLY_EXIT_WINDOW of its
	// launch (the launch record still has the tick) is almost always a provider
	// CLI problem — not logged in, bad model flag, missing binary — and is the
	// #1 "agent won't start" support question.
	if launch, has_launch := bridge_runtime_get_launch(instance); has_launch && launch.launched_at_ns != 0 {
		age := time.tick_now()._nsec - launch.launched_at_ns
		if age >= 0 && age < i64(BLOG_EARLY_EXIT_WINDOW) {
			blog_warn(.agent_exited_early, blog_sym(.provider, launch.provider_sym), blog_int(.exit_code, i64(code)), blog_int(.duration_ms, age / 1_000_000))
		}
	}
	bridge_runtime_remove_launch(instance)
	now := bridge_runtime_now_ms()
	published := false
	{
		sync.mutex_lock(&bridge_runtime_mutex)
		defer sync.mutex_unlock(&bridge_runtime_mutex)
		for &inst in bridge_runtime_instances {
			if inst.agent_instance_id != instance || inst.startup.pty_pid != pid || inst.startup.rec.run_count != run_count do continue
			inst.process_exit = {pid = pid, code = code, run_count = run_count}
			bridge_runtime_set_pty_process_alive_locked(instance, false)
			previous_op := bridge_runtime_transition_op_id
			bridge_runtime_transition_op_id = fmt.tprintf("pty_exit_%d_%d", run_count, pid)
			defer bridge_runtime_transition_op_id = previous_op
			terminal := "failed" if code != 0 && inst.stopped_intent_unix_ms == 0 else "stopped"
			bridge_runtime_set_status_locked(instance, terminal, "idle", now, true, .pty_child_exited)
			published = true
			break
		}
	}
	if !published do return false
	_ = bridge_agent_launch_mark_exit_reported(instance, launch_key)
	if bridge_agent_exit_observer != nil do bridge_agent_exit_observer(instance, run_count, false)
	return true
}

// bridge_agent_exit_observer sees every agent exit handed on (lost: recorded without an exit code).
// Tests count with it; nil in production.
bridge_agent_exit_observer: proc(instance: string, run_count: int, lost: bool)

// bridge_pty_host_apply_startup_ready maps a StartupReady event: the startup probe
// saw no blocked pattern. This proves the process launched but is NOT start-success
// (only the agent calling start-success flips to "running"), so we record a
// liveness signal exactly as the wrapper's "startup ready" did — keeping the
// instance "starting" until the agent acknowledges.
bridge_pty_host_apply_startup_ready :: proc(instance: string) {
	if strings.trim_space(instance) == "" do return
	bridge_runtime_note_wrapper_signal(instance, "idle")
}

// bridge_pty_host_apply_startup_blocked maps a StartupBlocked event to the distinct
// "blocked" runtime state (active-but-not-ready), mirroring the wrapper's
// wrapper.startup.report phase=startup_blocked path. reason_code/safe_diagnostic
// are logged for operators; the status layer projects "blocked" upstream.
// REQ-DET-3: a classified fault (kind != .None) is recorded first, so the
// blocked status frame already carries its structured error.
bridge_pty_host_apply_startup_blocked :: proc(instance, reason_code, safe_diagnostic: string, fault := contracts.Provider_Fault{}) {
	if strings.trim_space(instance) == "" do return
	fmt.println("bridge pty-host: startup blocked", instance, "reason=", reason_code, "detail=", safe_diagnostic)
	if fault.kind != .None do bridge_runtime_record_provider_fault(instance, fault)
	if blog_startup_reason_is_login(reason_code) || fault.kind == .Auth_Required {
		provider_sym := Blog_Sym.other
		if launch, has_launch := bridge_runtime_get_launch(instance); has_launch do provider_sym = launch.provider_sym
		blog_warn(.provider_not_logged_in, blog_sym(.provider, provider_sym))
	}
	bridge_runtime_set_status(instance, "blocked", "idle")
}

// bridge_pty_host_apply_fault_detected records a REQ-DET-3 provider fault the
// host classified after startup. A runtime fault (exit_code nil) leaves the
// status alone (the CLI stays up and waits for its reset) but pushes a status
// frame carrying the fault right away. An exit fault arrives just before its
// ChildExited, whose failed status then carries it.
bridge_pty_host_apply_fault_detected :: proc(instance: string, fault: contracts.Provider_Fault, exit_code: Maybe(i32) = nil) {
	if strings.trim_space(instance) == "" || fault.kind == .None do return
	code, exited := exit_code.?
	fmt.println("bridge pty-host: provider fault", instance, "kind=", contracts.provider_fault_kind_name(fault.kind),
		"scope=", contracts.provider_fault_scope_name(fault.scope), "phase=", contracts.provider_fault_phase_name(fault.phase),
		"reason=", fault.reason_code, "exit_code=", code if exited else 0)
	bridge_runtime_record_provider_fault(instance, fault)
}

// bridge_pty_host_apply_activity maps a classified burst to a hub activity report,
// tagged with the harness-agnostic "pane_diff" source (same rank the wrapper's pane
// detector used) so it ranks above a plain liveness ping but below a native agent
// extension. waiting_user is projected to idle by the hub.
bridge_pty_host_apply_activity :: proc(instance: string, sample: Bridge_Activity_Sample) {
	if snap, ok := bridge_runtime_instance_snapshot(instance); ok && contracts.runtime_transport_capabilities(snap.runtime_transport).owns_activity do return
	if strings.trim_space(instance) == "" do return
	bridge_runtime_note_agent_activity(instance, bridge_activity_status_string(sample.status), "pane_diff")
	if sample.status == .Active do bridge_runtime_emit(instance, .Turn_Output)
}

// bridge_pty_host_reap_superseded implements the restart-reap rule for the
// wrapper-free path: when a fresh launch supersedes a prior run of the same
// instance, close the old child on the daemon (SIGTERM->SIGKILL + unregister) so no
// orphaned agent lingers. This is the host analog of the wrapper's H7 token
// self-reap — with a real daemon we close directly instead of waiting for a
// liveness-ping timeout. Best-effort; safe if the instance is not registered.
bridge_pty_host_reap_superseded :: proc(socket, instance: string) {
	if strings.trim_space(instance) == "" do return
	if bridge_pty_host_is_registered(socket, instance) {
		if bridge_pty_host_close(socket, instance) do fmt.println("bridge pty-host: reaped superseded instance", instance)
	}
}

// Query actual successful spawn identity. A missing/mismatched/dead child returns
// pid=0; transport/protocol failures stay retryable and must not trigger replacement.
bridge_pty_host_startup_launch :: proc(socket, instance, launch_key: string) -> (pid: i32, ok: bool) {
	payload := make([dynamic]byte)
	defer delete(payload)
	append(&payload, PTY_HOST_T_STARTUP_LAUNCH)
	pty_host_put_str(&payload, instance)
	pty_host_put_str(&payload, launch_key)
	frame := pty_host_frame(payload[:])
	defer delete(frame)
	reply, received := pty_host_request(socket, frame)
	if !received do return 0, false
	defer pty_host_reply_delete(reply)
	if reply.kind != .Startup_Launch || reply.instance != instance || reply.startup_key != launch_key do return 0, false
	return reply.pid, reply.pid >= 0
}
