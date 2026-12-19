package main

// The service registry on this bridge (docs/app-runs.md): the Hub's snapshot of each run, and a
// loopback listener for each need of a process that runs on another machine.
//
// A process that needs a service on another machine gets a listener's address in NINJY_SVC_<NAME>_*
// instead of the service's own port. The address stays the same for the whole run: the listener is
// kept while the run has a live session here, and a restarted bridge opens it again on the same
// port, which the session records. Same-machine needs never get a listener.
//
// Listeners and snapshots of runs without a live session here are dropped by
// app_remote_listeners_prune, which the bridge's periodic sweep (shell_exit_sweep.odin) and every
// app_status run, after a grace that covers a start or restart in progress.
//
// A connection to a listener becomes a stream through the Hub to the service's bridge
// (app_streams.odin), for the generation of the service this bridge's snapshot holds.

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "base:runtime"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

APP_REGISTRY_MAX_SERVICES :: 256 // a manifest's processes; a larger snapshot is not one of ours

// ── Snapshots ───────────────────────────────────────────────────────────────

// App_Registry_Service is one service of a run as the Hub last said. Process heap.
App_Registry_Service :: struct {
	service, bridge_id, protocol: string,
	ready:                        bool,
	generation:                   i64,
}

@(private = "file")
App_Registry_Run :: struct {
	revision: i64,
	services: []App_Registry_Service, // empty when every service is gone
	received: time.Tick, // it may come before the run's first start here
}

@(private = "file")
registry_mutex: sync.Mutex
@(private = "file")
registry: map[string]App_Registry_Run // by run id; keys and values on the process heap

@(private = "file")
registry_run_free :: proc(r: App_Registry_Run) {
	heap := runtime.default_allocator()
	for s in r.services {
		delete(s.service, heap)
		delete(s.bridge_id, heap)
		delete(s.protocol, heap)
	}
	delete(r.services, heap)
}

// app_registry_apply keeps a run's snapshot unless the one held is newer. A run whose services are
// all gone keeps only its revision, so a late older snapshot is still refused; it is dropped with the
// run's last session (app_remote_listeners_prune). It reports whether the snapshot was taken.
app_registry_apply :: proc(snapshot: contracts.App_Registry_Wire) -> (taken: bool, code: string) {
	if !bridge_app_id_valid(snapshot.run_id) || snapshot.revision < 0 || len(snapshot.services) > APP_REGISTRY_MAX_SERVICES do return false, "invalid_payload"
	for s in snapshot.services {
		if !bridge_app_id_valid(s.service) || (s.protocol != "http" && s.protocol != "tcp") || (s.state != "ready" && s.state != "gone") || s.generation < 1 do return false, "invalid_payload"
	}
	heap := runtime.default_allocator()
	sync.mutex_guard(&registry_mutex)
	held, exists := registry[snapshot.run_id]
	if exists && held.revision >= snapshot.revision do return false, ""
	any_ready := false
	for s in snapshot.services do any_ready ||= s.state == "ready"
	if exists do registry_run_free(held)
	services: []App_Registry_Service
	if any_ready {
		services = make([]App_Registry_Service, len(snapshot.services), heap)
		for s, i in snapshot.services {
			services[i] = {strings.clone(s.service, heap), strings.clone(s.bridge_id, heap), strings.clone(s.protocol, heap), s.state == "ready", s.generation}
		}
	}
	if registry == nil do registry = make(map[string]App_Registry_Run, heap)
	if exists do registry[snapshot.run_id] = {snapshot.revision, services, time.tick_now()}
	else do registry[strings.clone(snapshot.run_id, heap)] = {snapshot.revision, services, time.tick_now()}
	return true, ""
}

// app_registry_revision is the revision of the run's snapshot held here, or 0.
app_registry_revision :: proc(run_id: string) -> i64 {
	sync.mutex_guard(&registry_mutex)
	held, exists := registry[run_id]
	return held.revision if exists else 0
}

// app_registry_lookup returns a service of a run as the Hub last said. Strings are temp.
app_registry_lookup :: proc(run_id, service: string) -> (found: App_Registry_Service, ok: bool) {
	sync.mutex_guard(&registry_mutex)
	held, exists := registry[run_id]
	if !exists do return
	for s in held.services {
		if s.service != service do continue
		return {strings.clone(s.service, context.temp_allocator), strings.clone(s.bridge_id, context.temp_allocator), strings.clone(s.protocol, context.temp_allocator), s.ready, s.generation}, true
	}
	return
}

// bridge_hub_handle_app_registry takes a run's snapshot. Older snapshots are not an error.
bridge_hub_handle_app_registry :: proc(conn: ^ws.Connection, text: string) {
	cmd: contracts.App_Registry_Wire
	code := "invalid_payload"
	if json.unmarshal(transmute([]byte)text, &cmd, .JSON, context.temp_allocator) == nil do _, code = app_registry_apply(cmd)
	if code != "" do fmt.printfln("bridge app registry refused: %s", code)
	app_reply(conn, struct {type, command_id: string, ok: bool, error: Bridge_Result_Error}{"app_registry_result", cmd.command_id, code == "", app_error(code)})
}

// ── Listeners ───────────────────────────────────────────────────────────────

// App_Remote_Listener is a loopback listener for one need of one run. The accept thread owns the
// socket and this struct, and is their only closer (docs/socket-lifetime.md): another thread only
// sets `closing` and wakes it by connecting.
@(private = "file")
App_Remote_Listener :: struct {
	run_id, service: string, // process heap; owned with the struct
	port:            int,
	socket:          net.TCP_Socket,
	handed:          time.Tick, // last given to a start; under listeners_mutex
	closing:         bool, // atomic
}

@(private = "file")
listeners_mutex: sync.Mutex
@(private = "file")
listeners: [dynamic]^App_Remote_Listener // process heap

// app_remote_listener_open returns the port of the run's listener for a service, opening it the
// first time. `want` is the port a restarted bridge recorded; 0 takes any free port.
app_remote_listener_open :: proc(m: ^Bridge_Shell_Session_Map, run_id, service: string, want := 0) -> (port: int, ok: bool) {
	if !bridge_app_id_valid(run_id) || !bridge_app_id_valid(service) do return 0, false
	app_remote_listeners_prune(m)
	heap := runtime.default_allocator()
	sync.mutex_guard(&listeners_mutex)
	for l in listeners {
		if l.run_id != run_id || l.service != service do continue
		l.handed = time.tick_now() // a start is about to use it
		return l.port, true
	}
	socket, err := bridge_listen_tcp({address = net.IP4_Loopback, port = want})
	if err != nil && want != 0 do socket, err = bridge_listen_tcp({address = net.IP4_Loopback, port = 0}) // taken meanwhile
	if err != nil do return 0, false
	bound, bound_err := net.bound_endpoint(socket)
	if bound_err != nil {
		net.close(socket)
		return 0, false
	}
	l := new(App_Remote_Listener, heap)
	l^ = {run_id = strings.clone(run_id, heap), service = strings.clone(service, heap), port = bound.port, socket = socket, handed = time.tick_now()}
	if thread.create_and_start_with_poly_data(l, app_remote_listener_accept, self_cleanup = true) == nil {
		net.close(socket)
		app_remote_listener_free(l)
		return 0, false
	}
	if listeners == nil do listeners = make([dynamic]^App_Remote_Listener, heap)
	append(&listeners, l)
	return bound.port, true
}

// app_remote_listener_port is the port of an open listener, or 0.
app_remote_listener_port :: proc(run_id, service: string) -> int {
	sync.mutex_guard(&listeners_mutex)
	for l in listeners do if l.run_id == run_id && l.service == service do return l.port
	return 0
}

// app_remote_listeners_prune closes the listeners of runs without a live session here, and forgets
// those runs' snapshots. A listener given to a start, or a snapshot received, within `stale` is kept:
// the start, or the restart that closed the old process first, is still in progress.
app_remote_listeners_prune :: proc(m: ^Bridge_Shell_Session_Map, stale := APP_PORT_STALE) {
	{
		heap := runtime.default_allocator()
		sync.mutex_guard(&registry_mutex)
		ended := make([dynamic]string, context.temp_allocator)
		for run_id, held in registry do if time.tick_since(held.received) >= stale && !app_run_has_live_session(m, run_id) do append(&ended, run_id)
		for run_id in ended {
			key, held := delete_key(&registry, run_id)
			registry_run_free(held)
			delete(key, heap)
		}
	}
	closing := make([dynamic]int, context.temp_allocator)
	{
		sync.mutex_guard(&listeners_mutex)
		for i := len(listeners) - 1; i >= 0; i -= 1 {
			l := listeners[i]
			if time.tick_since(l.handed) < stale || app_run_has_live_session(m, l.run_id) do continue
			append(&closing, l.port)
			sync.atomic_store(&l.closing, true)
			unordered_remove(&listeners, i)
			// From here the accept thread owns l alone; only its port is used below.
		}
	}
	for port in closing do app_remote_listener_wake(port)
}

// app_remote_listener_wake makes a parked accept return, so its thread sees `closing`.
@(private = "file")
app_remote_listener_wake :: proc(port: int) {
	if socket, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, port}); err == nil do net.close(socket)
}

@(private = "file")
app_remote_listener_accept :: proc(l: ^App_Remote_Listener) {
	for {
		client, _, err := bridge_accept_tcp(l.socket)
		if sync.atomic_load(&l.closing) {
			if err == nil do net.close(client)
			break
		}
		if err != nil {
			time.sleep(50 * time.Millisecond) // a failing accept must not spin
			continue
		}
		app_streams_open_from_listener(client, l.run_id, l.service) // owns client from here
	}
	net.close(l.socket)
	app_remote_listener_free(l)
}

@(private = "file")
app_remote_listener_free :: proc(l: ^App_Remote_Listener) {
	heap := runtime.default_allocator()
	delete(l.run_id, heap)
	delete(l.service, heap)
	free(l, heap)
}

// A script's listeners belong to the app run whose services it reaches: its session counts for that run.
@(private = "file")
app_run_has_live_session :: proc(m: ^Bridge_Shell_Session_Map, run_id: string) -> bool {
	sync.mutex_guard(&m.mu)
	for _, s in m.sessions do if s.kind == .App && (s.app.run_id == run_id || s.app.app_run == run_id) && !bridge_shell_session_status_is_terminal(s.status) do return true
	return false
}

// app_registry_run is the run whose registry serves a run's sessions here: a script's app run, or the run itself.
app_registry_run :: proc(m: ^Bridge_Shell_Session_Map, run_id: string) -> string {
	sync.mutex_guard(&m.mu)
	for _, s in m.sessions do if s.kind == .App && s.app.run_id == run_id && s.app.app_run != "" do return strings.clone(s.app.app_run, context.temp_allocator)
	return run_id
}

// ── Recorded in the session ─────────────────────────────────────────────────

// app_remote_text records a process's listeners in its session: "<service>=<port>" lines.
app_remote_text :: proc(remote: [][2]string) -> string {
	text := ""
	for pair in remote do text = bridge_app_join(text, pair[0], "=", pair[1], "\n")
	return text
}

// app_remote_listeners_restore opens again the listeners that live sessions of a run recorded, on
// their ports, after this bridge restarted. A script's belong to its app run.
app_remote_listeners_restore :: proc(m: ^Bridge_Shell_Session_Map, run_id: string) {
	recorded := make([dynamic][2]string, context.temp_allocator) // owning run, lines
	{
		sync.mutex_guard(&m.mu)
		for _, s in m.sessions {
			if s.kind != .App || s.app.run_id != run_id || s.app.remote == "" || bridge_shell_session_status_is_terminal(s.status) do continue
			owner := s.app.app_run if s.app.script && s.app.app_run != "" else run_id
			append(&recorded, [2]string{strings.clone(owner, context.temp_allocator), strings.clone(s.app.remote, context.temp_allocator)})
		}
	}
	for entry in recorded {
		for line in strings.split_lines(entry[1], context.temp_allocator) {
			service, _, port_text := strings.partition(line, "=")
			port, parsed := strconv.parse_int(port_text, 10)
			if service == "" || !parsed || port < 1 || port > 65535 || app_remote_listener_port(entry[0], service) != 0 do continue
			_, _ = app_remote_listener_open(m, entry[0], service, port)
		}
	}
}
