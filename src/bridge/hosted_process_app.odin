package main

// Apps on the hosted-process core (hosted_process.odin, docs/hosted-processes.md): the reference
// adapter. An app process is keyed by the Hub's session id and its generation is the Hub's run_seq;
// what the Hub wants running is the app session specs (bridge_shell_session.odin) and the live map.
// Starts go through hosted_spawn (app_start_run), adoption and outage exits through
// hosted_reconcile_pass, and every other exit through hosted_exited.

import "core:crypto/hash"
import "core:encoding/hex"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"
import httpc "odin_test:lib/httpc"

APP_HOSTED_KIND :: "app"
// A probe that times out is Unknown and still reported healthy for this long. Past it the Hub sees
// "unhealthy" and its own UNHEALTHY_SECONDS rule restarts the process: for apps the forced restart is
// the Hub's, so the bridge never kills an app on its own.
APP_HEALTH_UNKNOWN_GRACE :: 2 * time.Minute

App_Hosted :: struct {
	m:        ^Bridge_Shell_Session_Map,
	data_dir: string,
}

app_hosted_adapter :: proc(ctx: ^App_Hosted) -> Hosted_Adapter {
	return {
		kind = APP_HOSTED_KIND, data = ctx,
		hub_intents = app_hosted_intents, on_adopt = app_hosted_adopt, on_exited = app_hosted_exited, health = app_hosted_health,
		unknown_grace = APP_HEALTH_UNKNOWN_GRACE,
	}
}

// app_hosted_digest identifies what a generation runs: the app, its environment, run, process and
// commit. Never a value or a secret. Temp.
app_hosted_digest :: proc(s: Bridge_App_Session) -> string {
	text := strings.join({s.app_id, s.env_id, s.run_id, s.process, s.commit}, "\n", context.temp_allocator)
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, text, digest[:])
	encoded, _ := hex.encode(digest[:], context.temp_allocator)
	return string(encoded)
}

@(private = "file")
app_hosted_ctx :: proc(a: ^Hosted_Adapter) -> ^App_Hosted {
	return (^App_Hosted)(a.data)
}

// The specs on disk are every app the Hub started here whose exit was not reported yet; the map adds a
// start whose spec is being written.
@(private = "file")
app_hosted_intents :: proc(a: ^Hosted_Adapter, _: []Hosted_Roster_Entry) -> []Hosted_Intent {
	ctx := app_hosted_ctx(a)
	out := make([dynamic]Hosted_Intent, context.temp_allocator)
	for s in bridge_shell_session_load_specs(ctx.data_dir, context.temp_allocator) {
		if s.kind == .App do append(&out, Hosted_Intent{key = s.session_id, generation = s.run_seq, pid = i32(s.pid)})
	}
	sync.mutex_guard(&ctx.m.mu)
	listed: for id, s in ctx.m.sessions {
		if s.kind != .App || s.exit_reported || bridge_shell_session_status_is_terminal(s.status) do continue
		for i in out do if i.key == id do continue listed
		append(&out, Hosted_Intent{key = strings.clone(id, context.temp_allocator), generation = s.run_seq, pid = i32(s.pid)})
	}
	return out[:]
}

// Adopting rebuilds the session from its spec, exactly as the Hub started it; a session the map
// already holds is the start or exit path's and is only given its current pid.
@(private = "file")
app_hosted_adopt :: proc(a: ^Hosted_Adapter, key: string, generation: int, pid: i32) -> bool {
	ctx := app_hosted_ctx(a)
	{
		sync.mutex_guard(&ctx.m.mu)
		if s, known := &ctx.m.sessions[key]; known {
			if s.kind != .App do return false
			if s.run_seq == generation && !bridge_shell_session_status_is_terminal(s.status) do s.pid = int(pid)
			return true
		}
	}
	heap := bridge_shell_session_map_allocator(ctx.m)
	spec, found := bridge_shell_session_load_spec(ctx.data_dir, key, heap)
	if !found do return false
	if spec.kind != .App {
		bridge_shell_session_free_fields(spec, heap)
		return false
	}
	spec.status, spec.pid, spec.run_seq = .Running, int(pid), generation
	spec.pty_host, spec.pty_host_provenance_known = true, true
	spec.exit_code, spec.exit_code_set, spec.exit_reported = 0, false, false
	// SPEC FIRST, THEN REGISTER (REQ-SHELL-11): the map owns the strings once it has them.
	bridge_shell_session_save_spec(ctx.data_dir, spec)
	bridge_shell_session_register(ctx.m, &spec)
	return true
}

// An exit is reported once per run: through the map's exit claim when the session is known, or from
// its spec after a restart (and then kept in the map as ended, so app_status shows it).
@(private = "file")
app_hosted_exited :: proc(a: ^Hosted_Adapter, key: string, generation: int, exit: Hosted_Exit) -> (bool, int) {
	generation := generation
	ctx := app_hosted_ctx(a)
	run_seq, reported_already, known := 0, false, false
	{
		sync.mutex_guard(&ctx.m.mu)
		if s, has := ctx.m.sessions[key]; has {
			if s.kind != .App do return false, 0
			known, run_seq, reported_already = true, s.run_seq, s.exit_reported
		}
	}
	if known {
		if generation < 0 || generation == run_seq {
			if reported_already do return false, 0
			return bridge_shell_session_report_exit(ctx.m, key, exit.code, exit.code_set, ctx.data_dir)
		}
		// An older run of a session that has moved on: report that run alone; the current one, its
		// spec and its session stay as they are.
		event := bridge_shell_exited_event_json(key, exit.code, exit.code_set, "exited", generation)
		bridge_shell_exited_enqueue(event)
		delete(event)
		return true, generation
	}
	heap := bridge_shell_session_map_allocator(ctx.m)
	spec, found := bridge_shell_session_load_spec(ctx.data_dir, key, heap)
	if found && spec.kind != .App {
		bridge_shell_session_free_fields(spec, heap)
		return false, 0
	}
	if generation < 0 {
		if !found do return false, 0
		generation = spec.run_seq
	}
	bridge_shell_session_delete_spec(ctx.data_dir, key)
	event := bridge_shell_exited_event_json(key, exit.code, exit.code_set, "exited", generation)
	bridge_shell_exited_enqueue(event)
	delete(event)
	if found {
		spec.status, spec.run_seq, spec.exit_code, spec.exit_code_set, spec.exit_reported = .Exited, generation, exit.code, exit.code_set, true
		spec.finished_unix_ms = bridge_now_unix_ms()
		bridge_shell_session_register(ctx.m, &spec)
	}
	return true, generation
}

@(private = "file")
app_hosted_health :: proc(a: ^Hosted_Adapter, key: string) -> Hosted_Health {
	ctx := app_hosted_ctx(a)
	health: string
	port: int
	{
		sync.mutex_guard(&ctx.m.mu)
		s, known := ctx.m.sessions[key]
		if !known || bridge_shell_session_status_is_terminal(s.status) do return .Dead
		health, port = strings.clone(s.app.health, context.temp_allocator), s.server_port
	}
	return app_health_probe(health, port)
}

// app_health_probe is an app's own readiness check, three-state: a refused connection or an error
// status is Dead, a timeout Unknown.
app_health_probe :: proc(health: string, port: int) -> Hosted_Health {
	if health == "" do return .Alive
	if port <= 0 do return .Dead
	if health == "tcp" {
		socket, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, port})
		if err != nil do return .Dead
		net.close(socket)
		return .Alive
	}
	base, url_err := httpc.url_from_parts("http", "127.0.0.1", port) // temp
	if url_err != .None do return .Dead
	path, query := app_health_target(strings.trim_prefix(health, "http:"))
	response, err := httpc.send({
		method = .GET, url = base, path = path, query = query,
		timeout_ms = APP_HEALTH_TIMEOUT_MS, max_response_bytes = 1024 * 1024,
	})
	defer httpc.response_destroy(&response)
	if err == .Timeout do return .Unknown
	return .Alive if err == .None && response.status >= 200 && response.status < 400 else .Dead
}
