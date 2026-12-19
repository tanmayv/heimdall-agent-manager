package main

// The shared browser on the hosted-process core (hosted_process.odin, REQ-HP-5,
// docs/hosted-processes.md "Shared browser").
//
// Chromium runs under ham-pty-host as a piped child (no TTY) keyed browser/<profile-hash>, so a
// bridge restart finds it in the daemon's roster instead of guessing from a port. The browser has no
// Hub run: it is the bridge's own, launched when a session needs it (browser_ensure). So the adapter
// has no Hub intents, its adopt and exit callbacks only keep the books (a session notices a dead
// browser on its own CDP connection), and its health is the CDP identity check, where a timeout is
// Unknown and never Absent. unknown_grace is 0: the core never forces a browser restart.
//
// Never killed while in use: nothing here closes a live browser. A launch that finds a live entry
// under the key waits for it to go and otherwise refuses (browser_hosted_launch); a browser another
// (older) bridge launched outside the daemon is reused where it runs by its CDP identity
// (browser_ensure) and moves under the daemon only when it next launches. The only paths that close
// a browser on purpose are browser_ensure's, and they ask browser_shared_users first.

import "base:runtime"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import httpc "odin_test:lib/httpc"

BROWSER_HOSTED_KIND :: "browser"
BROWSER_HOSTED_KEY_PREFIX :: "browser/"
// A live entry whose debugging port no longer answers is a browser that is closing (mode settling) or
// still starting. A launch gives it this long to exit before refusing: it is never closed for a launch.
BROWSER_HOSTED_EXIT_WAIT :: 5 * time.Second
// How long a launch waits for the hosted gate (the first reconcile pass) before giving up.
BROWSER_HOSTED_GATE_WAIT :: HOSTED_GATE_TIMEOUT + 5 * time.Second
// Where the adapter remembers which port each hosted browser debugs on, for its health probe.
BROWSER_HOSTED_ENDPOINTS_MAX :: 8
// The environment a headed browser needs from the bridge's own (the daemon's may be older).
@(rodata)
BROWSER_HOSTED_ENV_PASS := [?]string{"DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"}

// browser_hosted_key is the daemon key of a profile's browser: stable across bridges and restarts,
// and short whatever the profile path is. Temp.
browser_hosted_key :: proc(profile: string) -> string {
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, profile, digest[:])
	encoded, _ := hex.encode(digest[:8], context.temp_allocator)
	return strings.concatenate({BROWSER_HOSTED_KEY_PREFIX, string(encoded)}, context.temp_allocator)
}

Browser_Hosted :: struct {
	data_dir: string,
}

browser_hosted_adapter :: proc(ctx: ^Browser_Hosted) -> Hosted_Adapter {
	return {
		kind = BROWSER_HOSTED_KIND, data = ctx,
		hub_intents = browser_hosted_intents, on_adopt = browser_hosted_adopt, on_exited = browser_hosted_exited,
		health = browser_hosted_health, unknown_grace = 0,
	}
}

// The Hub never asks for a browser: no intents. A spawning record nobody confirms is forgotten, and a
// running record whose process is gone is reported (to this adapter's books) as exited.
@(private = "file")
browser_hosted_intents :: proc(_: ^Hosted_Adapter, _: []Hosted_Roster_Entry) -> []Hosted_Intent { return nil }

@(private = "file")
browser_hosted_adopt :: proc(_: ^Hosted_Adapter, key: string, generation: int, pid: i32) -> bool {
	if !strings.has_prefix(key, BROWSER_HOSTED_KEY_PREFIX) do return false
	browser_hosted_set_live(key, pid)
	return true
}

// A browser exit has nobody to tell: its sessions see their CDP connection drop and end with
// browser_exited. The record of that run goes (hosted_exited / the pass drop it); a newer one stays.
@(private = "file")
browser_hosted_exited :: proc(a: ^Hosted_Adapter, key: string, generation: int, exit: Hosted_Exit) -> (bool, int) {
	if !strings.has_prefix(key, BROWSER_HOSTED_KEY_PREFIX) do return false, 0
	generation := generation
	if generation < 0 {
		r, found := hosted_ledger_get((^Browser_Hosted)(a.data).data_dir, BROWSER_HOSTED_KIND, key)
		if !found do return false, 0
		generation = r.generation
	}
	fmt.eprintfln("bridge browser: the shared browser exited (%s, generation %d%s)", key, generation, ", while the bridge was away" if exit.lost else "")
	browser_hosted_set_live(key, 0)
	return true, generation
}

@(private = "file")
browser_hosted_health :: proc(_: ^Hosted_Adapter, key: string) -> Hosted_Health {
	profile, port, known := browser_hosted_endpoint(key)
	if !known do return .Unknown
	return browser_cdp_health(profile, port)
}

// browser_cdp_health is the browser's three-state readiness: its CDP identity verified is Alive, a
// refused port Dead, and a port that times out or answers as another browser Unknown.
browser_cdp_health :: proc(profile: string, port: u16, timeout_ms := 500) -> Hosted_Health {
	conn, identity := stream_cdp_verified(port, profile, timeout_ms)
	switch identity {
	case .Verified:
		httpc.websocket_close(&conn)
		return .Alive
	case .Absent:
		return .Dead
	case .Unknown, .Foreign:
	}
	return .Unknown
}

// ── What this bridge process knows of its browsers ──────────────────────────

@(private = "file")
browser_hosted_mu: sync.Mutex
@(private = "file")
browser_hosted_endpoints: map[string]Browser_Hosted_Endpoint // key -> endpoint; heap, bounded

@(private = "file")
Browser_Hosted_Endpoint :: struct {
	profile: string, // heap; "" until a launch named it
	port:    u16,
	pid:     i32, // the hosted browser's pid while it is believed alive (launched or adopted), else 0
}

@(private = "file")
browser_hosted_entry_locked :: proc(key: string) -> ^Browser_Hosted_Endpoint {
	heap := runtime.default_allocator()
	if browser_hosted_endpoints == nil do browser_hosted_endpoints = make(map[string]Browser_Hosted_Endpoint, allocator = heap)
	if e, found := &browser_hosted_endpoints[key]; found do return e
	if len(browser_hosted_endpoints) >= BROWSER_HOSTED_ENDPOINTS_MAX do return nil
	browser_hosted_endpoints[strings.clone(key, heap)] = {}
	return &browser_hosted_endpoints[key]
}

// browser_hosted_remember records where a profile's browser debugs, for the adapter's health probe.
browser_hosted_remember :: proc(profile: string, port: u16) {
	key := browser_hosted_key(profile)
	sync.mutex_guard(&browser_hosted_mu)
	e := browser_hosted_entry_locked(key)
	if e == nil do return
	if e.profile != profile {
		delete(e.profile, runtime.default_allocator())
		e.profile = strings.clone(profile, runtime.default_allocator())
	}
	e.port = port
}

@(private = "file")
browser_hosted_set_live :: proc(key: string, pid: i32) {
	sync.mutex_guard(&browser_hosted_mu)
	if e := browser_hosted_entry_locked(key); e != nil do e.pid = pid
}

// browser_hosted_live_pid: the pid of the hosted browser under key while this bridge process believes it
// alive (it launched or adopted it, and saw no exit since).
browser_hosted_live_pid :: proc(key: string) -> (i32, bool) {
	sync.mutex_guard(&browser_hosted_mu)
	e, found := browser_hosted_endpoints[key]
	return e.pid, found && e.pid > 0
}

// browser_hosted_forget_all drops what this process knows, as a fresh bridge process has it. Tests.
browser_hosted_forget_all :: proc() {
	sync.mutex_guard(&browser_hosted_mu)
	heap := runtime.default_allocator()
	for key, e in browser_hosted_endpoints {
		delete(key, heap)
		delete(e.profile, heap)
	}
	delete(browser_hosted_endpoints)
	browser_hosted_endpoints = nil
}

@(private = "file")
browser_hosted_endpoint :: proc(key: string) -> (profile: string, port: u16, found: bool) {
	sync.mutex_guard(&browser_hosted_mu)
	e, has := browser_hosted_endpoints[key]
	if !has || e.profile == "" do return
	return strings.clone(e.profile, context.temp_allocator), e.port, true
}

// ── Launch ──────────────────────────────────────────────────────────────────

// browser_hosted_argv wraps Chromium so its stdout goes nowhere: the daemon keeps a piped child's
// stdout as an acknowledged log that stalls the child once full, and nobody reads the browser's.
// `exec` keeps the pid. Stderr stays piped (the daemon keeps a bounded tail). Temp.
browser_hosted_argv :: proc(args: []string) -> []string {
	when ODIN_OS == .Windows {
		return args
	} else {
		out := make([dynamic]string, context.temp_allocator)
		append(&out, "/bin/sh", "-c", `exec "$0" "$@" >/dev/null`)
		append(&out, ..args)
		return out[:]
	}
}

@(private = "file")
browser_hosted_child_env :: proc() -> [][2]string {
	out := make([dynamic][2]string, context.temp_allocator)
	for name in BROWSER_HOSTED_ENV_PASS {
		if value := os.get_env(name, context.temp_allocator); value != "" do append(&out, [2]string{name, value})
	}
	return out[:]
}

// browser_hosted_digest names what a browser generation runs: its profile. Temp.
@(private = "file")
browser_hosted_digest :: proc(profile: string) -> string {
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, profile, digest[:])
	encoded, _ := hex.encode(digest[:], context.temp_allocator)
	return string(encoded)
}

@(private = "file")
browser_hosted_roster_entry :: proc(roster: []Hosted_Roster_Entry, key: string) -> (Hosted_Roster_Entry, bool) {
	for e in roster do if e.key == key do return e, true
	return {}, false
}

Browser_Hosted_Launch :: struct {
	generation: int, // -1: the next one after the ledger's
	gate_wait:  time.Duration,
	exit_wait:  time.Duration,
	no_kick:    bool, // the gate asks for no pass (tests that run the pass themselves)
}

BROWSER_HOSTED_LAUNCH_DEFAULT :: Browser_Hosted_Launch{-1, BROWSER_HOSTED_GATE_WAIT, BROWSER_HOSTED_EXIT_WAIT, false}

// browser_hosted_launch starts a profile's browser under ham-pty-host through hosted_spawn. The caller
// (browser_ensure, under browser_launch_mu) has found nothing answering on the browser's port.
//
//   ""                    started (or, for the same generation asked again, already running): pid
//   pty_host_unreachable  no daemon: nothing was started; the caller may launch the browser itself
//   browser_running       a live process holds the key and did not exit: nothing was started or closed
//   bridge_reconciling    the first reconcile pass did not complete in time
//   browser_unavailable   the daemon's roster could not be read: nothing is launched blind
//   spawn_failed, storage_failed (hosted_spawn)
browser_hosted_launch :: proc(env: ^Hosted_Env, argv: []string, profile: string, opts := BROWSER_HOSTED_LAUNCH_DEFAULT) -> (pid: i32, code: string) {
	key := browser_hosted_key(profile)
	if _, reachable := env.daemon.identity(env.daemon.data); !reachable do return 0, "pty_host_unreachable"
	// The gate: nothing is launched before the first pass decided what the daemon still runs.
	kick: proc() = bridge_shell_session_reconcile_now
	if opts.no_kick do kick = nil
	gate_start := time.tick_now()
	for {
		gate := hosted_gate(kick = kick)
		if gate == "" do break
		if gate == "pty_host_unreachable" || time.tick_since(gate_start) >= opts.gate_wait do return 0, gate
		time.sleep(250 * time.Millisecond)
	}
	// A live entry is never closed for a launch: hosted_spawn would close anything it does not reuse.
	exit_start := time.tick_now()
	for {
		roster, listed := env.daemon.list(env.daemon.data)
		if !listed do return 0, "browser_unavailable"
		e, held := browser_hosted_roster_entry(roster, key)
		if !held || !e.alive do break
		if opts.generation >= 0 && e.has_meta && e.kind == BROWSER_HOSTED_KIND && e.generation == opts.generation {
			browser_hosted_set_live(key, e.pid) // the same launch asked again: it runs
			return e.pid, ""
		}
		if time.tick_since(exit_start) >= opts.exit_wait {
			fmt.eprintfln("bridge browser: the shared browser %s (pid %d) runs but does not answer on its debugging port; not launching another", key, e.pid)
			return e.pid, "browser_running"
		}
		time.sleep(250 * time.Millisecond)
	}
	generation := opts.generation
	if generation < 0 {
		r, had := hosted_ledger_get(env.data_dir, BROWSER_HOSTED_KIND, key)
		generation = r.generation + 1 if had else 0
	}
	ctx := Browser_Hosted{env.data_dir}
	adapter := browser_hosted_adapter(&ctx)
	req := Pty_Host_Spawn_Request {
		mode = .Pipe, instance = key, argv = argv, env = browser_hosted_child_env(),
		label = "shared browser", has_label = true,
	}
	spawned, _, spawn_code := hosted_spawn(env, &adapter, {key = key, generation = generation, spec_digest = browser_hosted_digest(profile), request = &req})
	if spawn_code == "" do browser_hosted_set_live(key, spawned)
	return spawned, spawn_code
}

// browser_hosted_data_dir is where the browser's hosted ledger lives: the bridge's data directory.
// Under ODIN_TEST a test that names no data directory gets none (ok=false), so it never writes into
// the user's real one (bridge_shell_data_dir's default): its browser launches directly, as before the
// hosted core. Caller deletes dir when ok.
browser_hosted_data_dir :: proc() -> (dir: string, ok: bool) {
	when ODIN_TEST {
		if strings.trim_space(bridge_config.data_dir) == "" do return "", false
	}
	return bridge_shell_data_dir(), true
}

// browser_hosted_child_exited is the daemon's ChildExited for a browser key (pty_host_runtime.odin).
browser_hosted_child_exited :: proc(key: string, code: i32) {
	data_dir, ok := browser_hosted_data_dir()
	if !ok do return
	defer delete(data_dir)
	ctx := Browser_Hosted{data_dir}
	adapter := browser_hosted_adapter(&ctx)
	_ = hosted_exited(data_dir, &adapter, key, {code = int(code), code_set = true})
}

// browser_hosted_alive answers from the daemon's complete roster whether a profile's browser runs
// under it. known=false when the roster cannot be read.
browser_hosted_alive :: proc(daemon: Hosted_Daemon, profile: string) -> (alive, known: bool) {
	if _, reachable := daemon.identity(daemon.data); !reachable do return false, false
	roster, listed := daemon.list(daemon.data)
	if !listed do return false, false
	e, held := browser_hosted_roster_entry(roster, browser_hosted_key(profile))
	return held && e.alive, true
}

// bridge_hosted_reconcile_browser runs the core's pass for the browser kind. Temp strings only.
bridge_hosted_reconcile_browser :: proc(data_dir: string) -> bool {
	ctx := Browser_Hosted{data_dir}
	adapter := browser_hosted_adapter(&ctx)
	env := Hosted_Env{data_dir, hosted_daemon_provider()}
	pass, ok := hosted_reconcile_pass(&env, &adapter)
	if ok && pass != {} do fmt.println("hosted: browser pass —", pass)
	return ok
}
