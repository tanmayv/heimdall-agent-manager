package main

// App sessions (docs/app-grants.md): prepare, prepare status, start and restart under a standing
// grant. The Hub names an environment, a commit and a process. The repository, the ref rule and
// the manifest path come from the grant; the command, directory, ports and environment come from
// the prepared checkout. Nothing else the Hub sends reaches code execution.
//
// A start never fetches or builds. It runs only a commit that was prepared under exactly the grant
// that is in force now, so a restart works offline and an earlier rule's commit is refused.
//
// Environment values travel only in the pty-host spawn request. The spec on disk holds ids.

import "core:crypto"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "base:runtime"
import contracts "odin_test:contracts"
import app_manifest "odin_test:lib/app_manifest"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

APP_PORT_FREE_TIMEOUT :: 8 * time.Second // longer than a kill's grace period
APP_PORT_STALE :: 2 * time.Minute
APP_PORT_ATTEMPTS :: 64

// Bridge_App_Session is what an app session runs. It is stored in the session spec, so it never
// holds an input or a secret. `process` may name a script.
Bridge_App_Session :: struct {
	app_id, env_id, run_id, process, commit: string,
	health:  string, // "", "tcp" or "http:<path>": how app_status probes it
	volumes: string, // names of the volumes it uses, each followed by a newline
	script:  bool,
	remote:  string, // its listeners for needs on another machine: "<service>=<port>" lines (app_registry.odin)
	app_run: string, // a script's: the app's run, whose services it reaches and whose registry its listeners use
}

// bridge_app_session_same: the same process of the same run at the same commit.
bridge_app_session_same :: proc(a, b: Bridge_App_Session) -> bool {
	return a.app_id == b.app_id && a.env_id == b.env_id && a.run_id == b.run_id && a.process == b.process && a.commit == b.commit
}

bridge_app_session_clone :: proc(s: Bridge_App_Session, allocator: runtime.Allocator) -> (out: Bridge_App_Session) {
	copy_text :: proc(text: string, allocator: runtime.Allocator) -> string {
		return strings.clone(text, allocator) if text != "" else ""
	}
	return {
		copy_text(s.app_id, allocator), copy_text(s.env_id, allocator), copy_text(s.run_id, allocator), copy_text(s.process, allocator), copy_text(s.commit, allocator),
		copy_text(s.health, allocator), copy_text(s.volumes, allocator), s.script, copy_text(s.remote, allocator), copy_text(s.app_run, allocator),
	}
}

bridge_app_session_delete :: proc(s: Bridge_App_Session, allocator: runtime.Allocator) {
	for text in ([]string{s.app_id, s.env_id, s.run_id, s.process, s.commit, s.health, s.volumes, s.remote, s.app_run}) do if text != "" do delete(text, allocator)
}

// ── The grant in force ──────────────────────────────────────────────────────

// App_Gate is this bridge as the checks see it. `vault` is asked each time.
App_Gate :: struct {
	data_dir, bridge_id: string,
	vault:               proc() -> Vault_Status,
}

App_Target :: struct {
	app_id, env_id, project_id: string,
}

App_Allowed :: struct {
	grant:  App_Grant, // temp
	digest: string,    // temp; identifies the exact grant
}

app_gate :: proc() -> App_Gate {
	return {bridge_config.data_dir, bridge_config.daemon_id, bridge_vault_status}
}

// app_allowed returns the grant that allows `target` now, or a stable code.
app_allowed :: proc(gate: ^App_Gate, target: App_Target) -> (allowed: App_Allowed, code: string) {
	if gate.vault() != .Unlocked do return {}, APP_GRANT_ERROR_CODES[.Vault_Locked]
	// An empty project would mean "any" to the lookup.
	if target.project_id == "" do return {}, APP_GRANT_ERROR_CODES[.Invalid]
	g, err := app_grant_lookup(gate.data_dir, gate.bridge_id, {target.app_id, target.env_id, target.project_id})
	if err != .None do return {}, APP_GRANT_ERROR_CODES[err]
	bytes, marshal_err := json.marshal(g, allocator = context.temp_allocator)
	if marshal_err != nil do return {}, APP_GRANT_ERROR_CODES[.Unreadable]
	digest: [32]byte
	hash.hash_bytes_to_buffer(.SHA256, bytes, digest[:])
	encoded, _ := hex.encode(digest[:], context.temp_allocator)
	return {g, string(encoded)}, ""
}

@(private = "file")
app_source :: proc(gate: ^App_Gate, g: ^App_Grant) -> Bridge_App_Source {
	return {gate.data_dir, g.app_id, g.project_path, g.manifest_path}
}

// The record that a commit was prepared, builds included, under one exact grant.
@(private = "file")
prepared_path :: proc(gate: ^App_Gate, env_id, commit: string) -> string {
	return bridge_app_join(gate.data_dir, "/app-prepared/", env_id, "/", commit)
}

// app_open_prepared returns the code of a commit that may run under `allowed` now.
app_open_prepared :: proc(gate: ^App_Gate, allowed: ^App_Allowed, commit: string) -> (code: Bridge_App_Code, err_code: string) {
	if !bridge_app_commit_valid(commit) do return {}, "app_not_prepared"
	record, read_err := os.read_entire_file(prepared_path(gate, allowed.grant.env_id, commit), context.temp_allocator)
	if read_err != nil || string(record) != allowed.digest do return {}, "app_not_prepared"
	opened, err := bridge_app_open_published(app_source(gate, &allowed.grant), commit)
	if err.code != "" {
		bridge_app_error_destroy(err)
		return {}, "app_not_prepared"
	}
	return opened, ""
}

// ── Release ─────────────────────────────────────────────────────────────────

// App_Release_Wanted is what the Hub believes the grant says. An empty ref_kind accepts any rule.
App_Release_Wanted :: struct {
	ref_kind, ref, manifest_path, commit: string,
}

// App_Release is the newest commit of the granted rule, or the wanted one. It never holds a command.
App_Release :: struct {
	commit, ref, manifest_hash: string,
	processes:                  []App_Prepare_Process,
	scripts:                    []App_Prepare_Script,
}

// app_release looks at origin under the grant. It checks out, builds and starts nothing. All strings
// are temp.
app_release :: proc(gate: ^App_Gate, target: App_Target, wanted: App_Release_Wanted) -> (release: App_Release, code, message: string) {
	allowed: App_Allowed
	allowed, code = app_allowed(gate, target)
	if code != "" do return
	g := &allowed.grant
	if g.manifest_path != wanted.manifest_path || (wanted.ref_kind != "" && (g.ref_kind != wanted.ref_kind || g.ref != wanted.ref)) {
		return {}, APP_GRANT_ERROR_CODES[.Mismatch], "The grant on this bridge is for another manifest, branch or tag. Grant the app again."
	}
	found, err := bridge_app_release_look(app_source(gate, g), app_grant_release(g), wanted.commit)
	defer bridge_app_code_destroy(&found)
	if err.code != "" {
		message = strings.clone(err.message, context.temp_allocator)
		code = err.code
		bridge_app_error_destroy(err)
		return
	}
	context.allocator = context.temp_allocator
	release.commit, release.ref, release.manifest_hash = strings.clone(found.commit), strings.clone(found.ref), strings.clone(found.manifest_hash)
	release.processes, release.scripts = app_package(&found.manifest)
	return
}

// ── Prepare ─────────────────────────────────────────────────────────────────

// app_prepare_now fetches, checks out and builds. It takes minutes. The grant is checked again
// before each step, so removing or replacing it stops the work.
app_prepare_now :: proc(gate: ^App_Gate, target: App_Target, wanted: string) -> (commit: string, err: Bridge_App_Error) {
	refused :: proc(code: string) -> Bridge_App_Error {
		return {code = code, message = strings.clone("The grant does not allow this.")}
	}
	still_allowed :: proc(gate: ^App_Gate, target: App_Target, digest: string) -> Bridge_App_Error {
		now, code := app_allowed(gate, target)
		if code == "" && now.digest != digest do code = "grant_changed"
		return refused(code) if code != "" else {}
	}
	allowed, code := app_allowed(gate, target)
	if code != "" do return "", refused(code)
	resolved: string
	resolved, err = app_grant_commit(gate.data_dir, &allowed.grant, wanted)
	if err.code != "" do return
	defer delete(resolved)
	err = still_allowed(gate, target, allowed.digest)
	if err.code != "" do return
	prepared: Bridge_App_Code
	prepared, err = bridge_app_prepare_published(app_source(gate, &allowed.grant), app_grant_release(&allowed.grant), resolved)
	if err.code != "" do return
	defer bridge_app_code_destroy(&prepared)
	// Processes and scripts share one namespace.
	names := make([dynamic]string, context.temp_allocator)
	for process in prepared.manifest.processes do append(&names, process.name)
	for script in prepared.manifest.scripts do append(&names, script.name)
	for name in names {
		err = still_allowed(gate, target, allowed.digest)
		if err.code != "" do return
		err = bridge_app_build(gate.data_dir, allowed.grant.app_id, &prepared, name)
		if err.code != "" do return
	}
	err = still_allowed(gate, target, allowed.digest)
	if err.code != "" do return
	if !bridge_retry_atomic_write(prepared_path(gate, allowed.grant.env_id, prepared.commit), transmute([]byte)allowed.digest) {
		return "", {code = "storage_failed", message = strings.clone("The prepared code could not be recorded.")}
	}
	return strings.clone(prepared.commit), {}
}

App_Prepare_State :: enum {None, Running, Ready, Failed}
@(rodata) APP_PREPARE_STATE_NAMES := [App_Prepare_State]string{.None = "none", .Running = "running", .Ready = "ready", .Failed = "failed"}

// App_Prepare_Job is the latest preparation of one environment. There are at most as many as
// granted environments. Its strings are on the process heap.
App_Prepare_Job :: struct {
	gate:             App_Gate,
	target:           App_Target,
	wanted:           string, // as asked; "" for the newest
	commit:           string, // as resolved
	state:            App_Prepare_State,
	code:             string, // a constant
	message, log_tail: string,
}

@(private = "file")
jobs_mutex: sync.Mutex
@(private = "file")
jobs: map[string]^App_Prepare_Job // by env_id

// app_prepare_begin starts preparing in the background. Asking again for what is already running
// is not an error.
app_prepare_begin :: proc(gate: ^App_Gate, target: App_Target, wanted: string) -> (code: string) {
	if wanted != "" && !bridge_app_commit_valid(wanted) do return "invalid_commit"
	_, code = app_allowed(gate, target)
	if code != "" do return
	context.allocator = runtime.default_allocator()
	sync.mutex_guard(&jobs_mutex)
	if old, exists := jobs[target.env_id]; exists {
		if old.state == .Running do return "" if old.wanted == wanted && old.target == target else "busy"
		delete_key(&jobs, target.env_id)
		app_prepare_job_free(old)
	}
	job := new(App_Prepare_Job)
	job.gate = {strings.clone(gate.data_dir), strings.clone(gate.bridge_id), gate.vault}
	job.target = {strings.clone(target.app_id), strings.clone(target.env_id), strings.clone(target.project_id)}
	job.wanted, job.state = strings.clone(wanted), .Running
	if jobs == nil do jobs = make(map[string]^App_Prepare_Job)
	jobs[job.target.env_id] = job
	worker := thread.create_and_start_with_data(job, app_prepare_worker, self_cleanup = true)
	if worker == nil {
		delete_key(&jobs, job.target.env_id)
		app_prepare_job_free(job)
		return "busy"
	}
	return ""
}

// A running job is never freed, so the worker may read its inputs without the lock.
@(private = "file")
app_prepare_worker :: proc(data: rawptr) {
	context.allocator = runtime.default_allocator()
	defer free_all(context.temp_allocator)
	job := (^App_Prepare_Job)(data)
	commit, err := app_prepare_now(&job.gate, job.target, job.wanted)
	sync.mutex_guard(&jobs_mutex)
	job.commit, job.code, job.message, job.log_tail = commit, err.code, err.message, err.log_tail
	job.state = .Ready if err.code == "" else .Failed
}

@(private = "file")
app_prepare_job_free :: proc(job: ^App_Prepare_Job) {
	for text in ([]string{
		job.gate.data_dir, job.gate.bridge_id, job.target.app_id, job.target.env_id, job.target.project_id,
		job.wanted, job.commit, job.message, job.log_tail,
	}) {
		delete(text)
	}
	free(job)
}

App_Prepare_Process :: struct {
	name, role, port, health, restart: string,
	needs, secrets, volumes:           []string,
	expose:                            bool,
}

App_Prepare_Script :: struct {
	name, role:      string,
	needs, secrets, volumes: []string,
	inputs:          string, // the manifest's own list of inputs, as JSON text
	timeout_seconds: int,
	stops_app:       bool, // it may run only while the app is stopped
}

// App_Prepare_Status is what the Hub learns. It never holds a command.
App_Prepare_Status :: struct {
	state, commit, manifest_hash, error, message: string,
	log:                                          string, // vault-sealed
	processes:                                    []App_Prepare_Process,
	scripts:                                      []App_Prepare_Script,
}

// app_prepare_status reports on `commit`, or with "" on the latest preparation. A commit that was
// prepared under the grant in force is ready even after the bridge restarted. All strings are temp.
app_prepare_status :: proc(gate: ^App_Gate, target: App_Target, commit: string) -> (status: App_Prepare_Status, code: string) {
	context.allocator = context.temp_allocator
	allowed, refused := app_allowed(gate, target)
	if refused != "" do return {}, refused
	if commit != "" && !bridge_app_commit_valid(commit) do return {}, "invalid_commit"
	status.state, status.commit = APP_PREPARE_STATE_NAMES[.None], commit
	failed: App_Prepare_State
	{
		sync.mutex_guard(&jobs_mutex)
		if job, exists := jobs[target.env_id]; exists && job.target == target && (commit == "" || commit == job.wanted || commit == job.commit) {
			failed = job.state
			status.state, status.error = APP_PREPARE_STATE_NAMES[job.state], job.code
			status.message = strings.clone(job.message)
			status.commit = strings.clone(job.commit if job.commit != "" else job.wanted)
			if job.log_tail != "" do status.log = app_seal_log(target.env_id, job.log_tail)
		}
	}
	if failed == .Running || failed == .Failed || status.commit == "" do return
	// The record and the checkout decide, not the memory of a job: the grant may have changed and
	// old code may have been removed.
	opened, open_code := app_open_prepared(gate, &allowed, status.commit)
	if open_code != "" {
		status.state = APP_PREPARE_STATE_NAMES[.None]
		return
	}
	status.state, status.manifest_hash = APP_PREPARE_STATE_NAMES[.Ready], opened.manifest_hash
	status.processes, status.scripts = app_package(&opened.manifest)
	app_manifest.manifest_destroy(&opened.manifest)
	return
}

// app_package lists what a manifest holds, without commands. All strings are temp.
app_package :: proc(manifest: ^app_manifest.Manifest) -> (processes: []App_Prepare_Process, scripts: []App_Prepare_Script) {
	context.allocator = context.temp_allocator
	list := make([dynamic]App_Prepare_Process)
	for p in manifest.processes {
		item := App_Prepare_Process{name = strings.clone(p.name), role = strings.clone(p.role), health = strings.clone(p.health), expose = p.expose}
		switch p.port {
		case .None:
		case .HTTP: item.port = "http"
		case .TCP: item.port = "tcp"
		}
		switch p.restart {
		case .Never: item.restart = "never"
		case .On_Failure: item.restart = "on-failure"
		case .Always: item.restart = "always"
		}
		item.needs, item.secrets, item.volumes = app_clone_list(p.needs), app_clone_list(p.secrets), app_volume_names(p.volumes)
		append(&list, item)
	}
	processes = list[:]
	script_list := make([dynamic]App_Prepare_Script)
	for &s in manifest.scripts {
		append(&script_list, App_Prepare_Script {
			name = strings.clone(s.name), role = strings.clone(s.role), needs = app_clone_list(s.needs), secrets = app_clone_list(s.secrets), volumes = app_volume_names(s.volumes),
			inputs = strings.clone(s.inputs_text), timeout_seconds = s.timeout_seconds,
			stops_app = app_manifest.script_needs_app_stopped(manifest, &s),
		})
	}
	return list[:], script_list[:]
}

@(private = "file")
app_clone_list :: proc(list: []string) -> []string {
	out := make([]string, len(list))
	for text, i in list do out[i] = strings.clone(text)
	return out
}

@(private = "file")
app_volume_names :: proc(list: []app_manifest.Volume) -> []string {
	out := make([]string, len(list))
	for volume, i in list do out[i] = strings.clone(volume.name)
	return out
}

// app_seal_log seals build output for the owner's devices. It is wrapped in an object of its own:
// a build chooses what it prints, and a bare document could pass for another sealed command.
@(private = "file")
app_seal_log :: proc(env_id, log_tail: string) -> string {
	status, kr := bridge_vault_status_and_key()
	defer vault.keyring_wipe(&kr)
	if status != .Unlocked do return ""
	document, err := json.marshal(struct {type, env_id, log: string}{"app_build_log", env_id, log_tail}, allocator = context.temp_allocator)
	if err != nil do return ""
	sealed, ok := bridge_encrypt_vault_text(string(document), &kr, context.temp_allocator)
	return sealed if ok else ""
}

// ── Ports ───────────────────────────────────────────────────────────────────

// A port belongs to one process of one run and is kept while that run has a live session here, so
// the address other processes were given stays true over a restart.
App_Port :: struct {
	run_id, process: string, // process heap
	port:            int,
	reserved:        time.Tick,
}

@(private = "file")
ports_mutex: sync.Mutex
@(private = "file")
ports: [dynamic]App_Port

// app_port_free reports that nothing listens on the loopback port now.
app_port_free :: proc(port: int) -> bool {
	listener, err := bridge_listen_tcp({address = net.IP4_Loopback, port = port})
	if err != nil do return false
	net.close(listener)
	return true
}

// app_port_wait_free gives a process that is being stopped time to let go of its port.
app_port_wait_free :: proc(port: int, timeout := APP_PORT_FREE_TIMEOUT) -> bool {
	began := time.tick_now()
	for !app_port_free(port) {
		if time.tick_since(began) >= timeout do return false
		time.sleep(50 * time.Millisecond)
	}
	return true
}

// app_port_reserve returns the port of a run's process, choosing a free one the first time. The
// port is free when chosen; the process binds it later, so a start checks it again.
app_port_reserve :: proc(m: ^Bridge_Shell_Session_Map, run_id, process: string) -> (port: int, ok: bool) {
	sync.mutex_guard(&ports_mutex)
	for p in ports do if p.run_id == run_id && p.process == process do return p.port, true
	heap := runtime.default_allocator()
	if ports == nil do ports = make([dynamic]App_Port, heap)
	// The bridge restarted and adopted the session: its port is in the session.
	if live, found := app_live_session(m, run_id, process); found && live.port > 0 {
		append(&ports, App_Port{strings.clone(run_id, heap), strings.clone(process, heap), live.port, time.tick_now()})
		return live.port, true
	}
	// Nobody holds an address of a run without live sessions. The age covers a start in progress.
	for i := len(ports) - 1; i >= 0; i -= 1 {
		if time.tick_since(ports[i].reserved) < APP_PORT_STALE || app_run_live(m, ports[i].run_id) do continue
		delete(ports[i].run_id, heap)
		delete(ports[i].process, heap)
		unordered_remove(&ports, i)
	}
	search: for _ in 0 ..< APP_PORT_ATTEMPTS {
		listener, err := bridge_listen_tcp({address = net.IP4_Loopback, port = 0})
		if err != nil do continue
		bound, bound_err := net.bound_endpoint(listener)
		net.close(listener)
		if bound_err != nil do continue
		for p in ports do if p.port == bound.port do continue search
		if app_port_declared(m, bound.port) do continue
		append(&ports, App_Port{strings.clone(run_id, heap), strings.clone(process, heap), bound.port, time.tick_now()})
		return bound.port, true
	}
	return 0, false
}

// app_port_forget drops a reservation whose port something else took, so a later start gets a new one.
@(private = "file")
app_port_forget :: proc(run_id, process: string) {
	sync.mutex_guard(&ports_mutex)
	heap := runtime.default_allocator()
	for p, i in ports {
		if p.run_id != run_id || p.process != process do continue
		delete(p.run_id, heap)
		delete(p.process, heap)
		unordered_remove(&ports, i)
		return
	}
}

App_Live :: struct {
	session_id: string, // temp
	port, pid:  int,
}

app_live_session :: proc(m: ^Bridge_Shell_Session_Map, run_id, process: string) -> (live: App_Live, found: bool) {
	sync.mutex_guard(&m.mu)
	for _, s in m.sessions {
		if s.kind != .App || s.app.run_id != run_id || s.app.process != process || bridge_shell_session_status_is_terminal(s.status) do continue
		return {strings.clone(s.session_id, context.temp_allocator), s.server_port, s.pid}, true
	}
	return
}

@(private = "file")
app_run_live :: proc(m: ^Bridge_Shell_Session_Map, run_id: string) -> bool {
	sync.mutex_guard(&m.mu)
	for _, s in m.sessions do if s.kind == .App && s.app.run_id == run_id && !bridge_shell_session_status_is_terminal(s.status) do return true
	return false
}

@(private = "file")
app_port_declared :: proc(m: ^Bridge_Shell_Session_Map, port: int) -> bool {
	sync.mutex_guard(&m.mu)
	for _, s in m.sessions do if s.server_port == port && !bridge_shell_session_status_is_terminal(s.status) do return true
	return false
}

// ── Environment ─────────────────────────────────────────────────────────────

// app_env builds the variables of one process: PORT, its services, its volumes and its secrets.
// Nothing is ever pasted into a command. Only secrets the manifest declares are used, and all of them
// must be there. `volumes` says which directories may be made. A script's services are those of `app_run`, which must be running.
// A need named in `remote` runs on another machine: it gets a loopback listener here (app_registry.odin),
// recorded in `listeners` as "<service>=<port>" lines; a script's listener belongs to `app_run`, whose
// registry and streams it uses. The caller owns the result (app_env_delete).
app_env :: proc(m: ^Bridge_Shell_Session_Map, data_dir: string, ref: Bridge_App_Session, manifest: ^app_manifest.Manifest, process: ^app_manifest.Process, secrets: [][2]string = nil, volumes: []contracts.App_Volume_Wire = nil, app_run := "", remote: []contracts.App_Remote_Need_Wire = nil) -> (env: [][2]string, port: int, code, about: string, listeners: string) {
	list := make([dynamic][2]string)
	defer if code != "" {
		app_env_delete(list[:])
		env, port = nil, 0
	}
	add :: proc(list: ^[dynamic][2]string, name, value: string) {
		append(list, [2]string{strings.clone(name), strings.clone(value)})
	}
	ok: bool
	if process.port != .None {
		port, ok = app_port_reserve(m, ref.run_id, process.name)
		if !ok do return nil, 0, "app_port_unavailable", "", ""
		add(&list, "PORT", bridge_app_itoa(port))
	}
	// A service on this bridge is reached at its own port; one on another bridge through a listener here.
	listened := make([dynamic][2]string, context.temp_allocator)
	for need in process.needs {
		service := app_manifest.find_process(manifest, need)
		if service == nil || service.port == .None do continue
		elsewhere := false
		for r in remote do elsewhere ||= r.service == need
		service_port: int
		if elsewhere {
			owner := app_run if ref.script else ref.run_id
			if owner == "" do return nil, 0, "app_service_not_running", service.name, ""
			service_port, ok = app_remote_listener_open(m, owner, service.name)
			if !ok do return nil, 0, "app_port_unavailable", service.name, ""
			append(&listened, [2]string{service.name, bridge_app_itoa(service_port)})
		} else if ref.script {
			live, found := app_live_session(m, app_run, service.name)
			if !found || live.port <= 0 do return nil, 0, "app_service_not_running", service.name, ""
			service_port = live.port
		} else {
			service_port, ok = app_port_reserve(m, ref.run_id, service.name)
			if !ok do return nil, 0, "app_port_unavailable", "", ""
		}
		upper := strings.to_upper(service.name, context.temp_allocator)
		dashed, _ := strings.replace_all(upper, "-", "_", context.temp_allocator)
		prefix, text := bridge_app_join("NINJY_SVC_", dashed), bridge_app_itoa(service_port)
		add(&list, bridge_app_join(prefix, "_HOST"), "127.0.0.1")
		add(&list, bridge_app_join(prefix, "_PORT"), text)
		add(&list, bridge_app_join(prefix, "_URL"), bridge_app_join("http" if service.port == .HTTP else "tcp", "://127.0.0.1:", text))
	}
	for volume in process.volumes {
		path: string
		path, code = app_volume_open(data_dir, ref, volumes, volume.name)
		if code != "" do return nil, 0, code, volume.name, ""
		add(&list, volume.env, path)
	}
	declared: for name in process.secrets {
		for secret in secrets {
			if secret[0] != name do continue
			add(&list, name, secret[1])
			continue declared
		}
		return nil, 0, "app_secrets_unavailable", name, ""
	}
	when ODIN_OS == .Linux {
		// The process starts in its own scope (pty_host_scope.odin), and systemd-run must reach the
		// same user manager as the bridge even when the pty-host's own environment is older.
		inherited: for name in BRIDGE_SCOPE_BUS_ENV {
			for pair in list do if pair[0] == name do continue inherited
			if bus := os.get_env(name, context.temp_allocator); bus != "" do add(&list, name, bus)
		}
	}
	return list[:], port, "", "", app_remote_text(listened[:])
}

app_env_delete :: proc(env: [][2]string) {
	for pair in env {
		crypto.zero_explicit(raw_data(pair[1]), len(pair[1])) // it may be a secret
		delete(pair[0])
		delete(pair[1])
	}
	delete(env)
}

// app_env_directory makes an owner-only directory below <data_dir>/apps/<app>/<env>. The parts are
// valid directory names.
app_env_directory :: proc(data_dir, app_id, env_id: string, parts: ..string) -> (path: string, ok: bool) {
	if !bridge_app_id_valid(app_id) || !bridge_app_id_valid(env_id) do return
	// The environment shares its parent with the code engine's own directories.
	for taken in ([]string{"code", "dev", "work", "state", "trash", "tmp", "lock"}) do if env_id == taken do return
	path = bridge_app_join(strings.trim_right(data_dir, "/"), "/apps/", app_id)
	if !bridge_app_private_directory(path) do return "", false
	path = bridge_app_join(path, "/", env_id)
	if !bridge_app_private_directory(path) do return "", false
	for part in parts {
		path = bridge_app_join(path, "/", part)
		if !bridge_app_private_directory(path) do return "", false
	}
	return path, true
}

// ── Start ───────────────────────────────────────────────────────────────────

App_Start :: struct {
	// Flat, as on the wire: json decodes no named `using` member.
	app_id:         string,
	env_id:         string,
	project_id:     string,
	command_id:     string,
	session_id:     string,
	owner_user_id:  string,
	started_at:     string,
	run_id:         string,
	process:        string,
	commit:         string,
	run_seq:        int,
	app_run_id:     string, // a script's services: the app's own run, or ""
	inputs:         string, // a script's submission (app_manifest.parse_submission); never a secret
	secrets:        []contracts.App_Secret_Wire, // sealed
	volumes:        []contracts.App_Volume_Wire,
	remote_needs:   []contracts.App_Remote_Need_Wire, // needs on another machine (app_streams_v1)
}

// App_Plan is everything a spawn needs, all of it derived on this bridge. app_plan_destroy.
App_Plan :: struct {
	command, cwd: string,
	env:          [][2]string,
	port:         int,
	session:      Bridge_App_Session, // temp
	timeout:      int, // seconds; 0 for none
}

app_plan_destroy :: proc(plan: ^App_Plan) {
	delete(plan.command)
	delete(plan.cwd)
	app_env_delete(plan.env)
	plan^ = {}
}

// app_plan checks the grant and derives the plan. Start and restart both begin here. `about` names the
// secret or volume a refusal is about.
app_plan :: proc(gate: ^App_Gate, m: ^Bridge_Shell_Session_Map, start: ^App_Start, kr: ^vault.Vault_Keyring = nil) -> (plan: App_Plan, code, about: string) {
	if !bridge_app_id_valid(start.session_id) || !bridge_app_id_valid(start.run_id) || start.run_seq < 0 do return {}, "invalid_payload", ""
	allowed: App_Allowed
	allowed, code = app_allowed(gate, {start.app_id, start.env_id, start.project_id})
	if code != "" do return
	opened: Bridge_App_Code
	opened, code = app_open_prepared(gate, &allowed, start.commit)
	if code != "" do return
	defer bridge_app_code_destroy(&opened)
	process := app_manifest.find_process(&opened.manifest, start.process)
	script := app_manifest.find_script(&opened.manifest, start.process)
	if script != nil do process = &script.command
	if process == nil do return {}, "app_unknown_process", ""
	if !bridge_app_built(gate.data_dir, start.app_id, &opened, process) do return {}, "app_not_prepared", ""
	ref := app_start_ref(start)
	ref.script = script != nil
	ref.health, ref.volumes = app_health_text(process), app_volumes_text(process)
	if script != nil && len(start.remote_needs) > 0 do ref.app_run = start.app_run_id
	if app_volume_in_use(m, &opened.manifest, process, ref) do return {}, "app_volume_in_use", ""
	inputs: [][2]string
	if script != nil {
		// Checked before anything is created, and again by the env builder for the platform's names.
		inputs, code = app_script_inputs(gate.data_dir, start, script)
		if code != "" do return {}, code, ""
		plan.timeout = script.timeout_seconds
	}
	secrets: [][2]string
	secrets, code, about = app_secrets_open(start, process.secrets, kr)
	defer app_secrets_wipe(secrets)
	if code == "" do plan.env, plan.port, code, about, ref.remote = app_env(m, gate.data_dir, ref, &opened.manifest, process, secrets, start.volumes, start.app_run_id, start.remote_needs)
	plan.session = bridge_app_session_clone(ref, context.temp_allocator)
	if code == "" && script != nil do plan.env, code = app_env_add(plan.env, inputs)
	if code != "" do return {}, code, strings.clone(about, context.temp_allocator) // the manifest ends here
	plan.command, plan.cwd = strings.clone(process.run), strings.clone(opened.path)
	return plan, "", ""
}

@(private = "file")
app_start_ref :: proc(start: ^App_Start) -> Bridge_App_Session {
	return {app_id = start.app_id, env_id = start.env_id, run_id = start.run_id, process = start.process, commit = start.commit}
}

App_Start_Decision :: enum {
	New,
	Restart, // the same process with a higher run number
	Running, // this very start already happened and is alive: the same answer again
}

// app_start_session decides what a start means now. The Hub sends a start again when it does not
// know the outcome, so the same run number never starts a second process.
app_start_session :: proc(m: ^Bridge_Shell_Session_Map, start: ^App_Start) -> (decision: App_Start_Decision, live: App_Live, code: string) {
	if other, found := app_live_session(m, start.run_id, start.process); found && other.session_id != start.session_id do return .New, {}, "app_already_running"
	sync.mutex_guard(&m.mu)
	s, exists := m.sessions[start.session_id]
	if !exists do return .New, {}, ""
	if s.kind != .App || !bridge_app_session_same(s.app, app_start_ref(start)) || s.owner_user_id != start.owner_user_id || start.run_seq < s.run_seq do return .New, {}, "app_session_mismatch"
	if start.run_seq > s.run_seq do return .Restart, {}, ""
	if bridge_shell_session_status_is_terminal(s.status) do return .New, {}, "app_run_ended"
	return .Running, {port = s.server_port, pid = s.pid}, ""
}

// app_spawn_request moves the plan into a spawn request. The command is the manifest's own text;
// every value is an environment entry.
app_spawn_request :: proc(plan: ^App_Plan, session_id: string) -> Pty_Host_Spawn_Request {
	shell := bridge_os_shell_argv(plan.command)
	argv := make([]string, len(shell))
	for arg, i in shell do argv[i] = strings.clone(arg)
	req := Pty_Host_Spawn_Request {
		instance = strings.clone(session_id), argv = argv, cwd = plan.cwd, has_cwd = true, env = plan.env,
		rows = PTY_HOST_DEFAULT_ROWS, cols = PTY_HOST_DEFAULT_COLS,
		kind = strings.clone("app"), has_kind = true,
		tee_path = bridge_shell_output_path(session_id), has_tee_path = true,
	}
	delete(plan.command)
	plan^ = {}
	return req
}

// Work in progress: "<run>/<process>" for a start, so two commands never start one process twice, and
// app_env_claim_key, so what a start sees of its environment's volumes stays true until its session is
// known.
@(private = "file")
starting_mutex: sync.Mutex
@(private = "file")
starting: [dynamic]string

app_env_claim_key :: proc(env_id: string) -> string {
	return bridge_app_join("volumes of ", env_id)
}

app_start_claim :: proc(key: string) -> bool {
	sync.mutex_guard(&starting_mutex)
	for other in starting do if other == key do return false
	if starting == nil do starting = make([dynamic]string, runtime.default_allocator())
	append(&starting, strings.clone(key, runtime.default_allocator()))
	return true
}

app_start_release :: proc(key: string) {
	sync.mutex_guard(&starting_mutex)
	for other, i in starting {
		if other != key do continue
		delete(other, runtime.default_allocator())
		unordered_remove(&starting, i)
		return
	}
}

// app_start_run starts or restarts one process. A refusal before the old process is closed leaves
// it running.
app_start_run :: proc(gate: ^App_Gate, start: ^App_Start, kr: ^vault.Vault_Keyring = nil) -> (pid, port: int, code, about: string) {
	m := &bridge_shell_session_map
	key := bridge_app_join(start.run_id, "/", start.process)
	if !app_start_claim(key) do return 0, 0, "busy", ""
	defer app_start_release(key)
	env_key := app_env_claim_key(start.env_id)
	if !app_start_claim(env_key) do return 0, 0, "busy", ""
	defer app_start_release(env_key)
	decision: App_Start_Decision
	live: App_Live
	decision, live, code = app_start_session(m, start)
	if code != "" do return
	if decision == .Running do return live.pid, live.port, "", ""
	plan: App_Plan
	plan, code, about = app_plan(gate, m, start, kr)
	if code != "" do return
	defer app_plan_destroy(&plan)
	session_ref, timeout := plan.session, plan.timeout
	bridge_shell_output_sweep_if_due()
	port = plan.port
	req := app_spawn_request(&plan, start.session_id)
	defer {
		app_secrets_wipe(req.env)
		bridge_pty_host_spawn_request_delete(req)
	}
	if slash := strings.last_index_byte(req.tee_path, '/'); slash > 0 do _ = bridge_make_directory_all(req.tee_path[:slash])
	if !os.is_dir(req.cwd) do return 0, 0, "app_not_prepared", "" // pty-host would run it in $HOME
	// The one spawn path (hosted_process.odin). .New and .Restart both mean this bridge runs nothing
	// it knows under this id, yet the pty-host may still hold an entry for it: the run this restart
	// replaces, or an exited one a surviving daemon keeps for an hour after the bridge forgot the
	// session (REQ-VOICE-1). The core closes it; then `ready` waits for the port and claims a script.
	App_Spawn_Ready :: struct {
		gate:   ^App_Gate,
		start:  ^App_Start,
		port:   int,
		script: bool,
	}
	ready :: proc(data: rawptr) -> string {
		r := (^App_Spawn_Ready)(data)
		if r.port > 0 && !app_port_wait_free(r.port) {
			app_port_forget(r.start.run_id, r.start.process)
			return "app_port_in_use"
		}
		// A script is started at most once, even if this bridge forgets the session.
		if r.script && !app_script_claim(r.gate.data_dir, r.start) do return "app_run_ended"
		return ""
	}
	readiness := App_Spawn_Ready{gate, start, port, session_ref.script}
	// The ledger and the session specs live where reconcile reads them: the expanded data directory.
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	hosted := App_Hosted{m, data_dir}
	adapter := app_hosted_adapter(&hosted)
	env := Hosted_Env{data_dir, hosted_daemon_provider()}
	child, _, spawn_code := hosted_spawn(&env, &adapter, {
		key = start.session_id, generation = start.run_seq, spec_digest = app_hosted_digest(session_ref),
		request = &req, ready = ready, ready_data = &readiness,
	})
	// spawn_collision (a live entry still holds the key) passes through like every other refusal: the
	// Hub waits it out without spending a restart. Only a genuine failure is app_start_failed.
	switch spawn_code {
	case "":
	case "spawn_failed", "storage_failed": return 0, 0, "app_start_failed", ""
	case: return 0, 0, spawn_code, ""
	}

	heap := bridge_shell_session_map_allocator(m)
	now := bridge_now_unix_ms()
	fallback := bridge_format_rfc3339_utc_ms(now)
	session := Bridge_Shell_Session {
		session_id = strings.clone(start.session_id, heap), shell_id = strings.clone(start.session_id, heap), kind = .App,
		label = strings.clone(start.process, heap), bridge_id = strings.clone(gate.bridge_id, heap), project_id = strings.clone(start.project_id, heap),
		owner_user_id = strings.clone(start.owner_user_id, heap), app = bridge_app_session_clone(session_ref, heap),
		pid = int(child), server_port = port, run_seq = start.run_seq, status = .Running, started_unix_ms = now,
		started_at = strings.clone(bridge_shell_authoritative_started_at(start.started_at, fallback), heap),
		pty_host = true, pty_host_provenance_known = true,
	}
	bridge_shell_session_adopt(&session)
	if session_ref.script {
		app_secrets_forget(start.run_id)
		if timeout > 0 do bridge_shell_cap_arm(start.session_id, time.Duration(timeout) * time.Second)
	}
	return int(child), port, "", ""
}

// ── Commands ────────────────────────────────────────────────────────────────

@(rodata) APP_CODE_MESSAGES := [?][2]string {
	{"vault_locked", "The vault is locked on this bridge."},
	{"grant_missing", "This app is not granted on this bridge."},
	{"grant_expired", "The grant arrived too late or was used before. Send it again."},
	{"grant_wrong_target", "The grant is for another bridge, environment or bridge process. Send it again."},
	{"grant_stale_epoch", "The grant was sealed before the vault key changed. Send it again."},
	{"grant_bad_seal", "The grant was not sealed for this vault."},
	{"grant_invalid", "The grant is not valid: check the checkout path, the manifest path and the branch or tag."},
	{"app_not_prepared", "This commit is not prepared under the current grant."},
	{"app_port_in_use", "Another program took the app's port."},
	{"app_secrets_unavailable", "A secret this process needs was not sent."},
	{"secret_locked", "A secret is sealed with a vault key this bridge does not hold; unlock the bridge again or set the secret again."},
	{"secret_unreadable", "A secret cannot be read or is meant for something else; set it again."},
	{"app_volume_missing", "A volume's data is not on this machine."},
	{"app_volume_failed", "A volume's directory could not be used."},
	{"app_already_running", "This process of the run is already running."},
	{"busy", "Another step for this app is still running."},
	{"bridge_reconciling", "The bridge is still finding the processes that survived its restart."},
	{"spawn_collision", "The process host still runs an earlier start of this process."},
	{"app_volume_in_use", "Another process or script uses the volume."},
	{"app_service_not_running", "A service this script needs is not running."},
	{"inputs_invalid", "An input is not valid."},
	{"inputs_missing", "A file or secret input has not arrived."},
	{"app_run_ended", "This start already ran."},
	{"app_env_conflict", "An input uses the name of another variable."},
}

app_error :: proc(code: string, about := "") -> Bridge_Result_Error {
	for entry in APP_CODE_MESSAGES do if entry[0] == code do return bridge_result_error(code, entry[1] if about == "" else bridge_app_join(about, ": ", entry[1]))
	return bridge_result_error(code, "The bridge refused the app command.")
}

app_reply :: proc(conn: ^ws.Connection, reply: $T) {
	frame, err := json.marshal(reply, allocator = context.temp_allocator)
	if err == nil && conn != nil do _ = bridge_hub_send(conn, string(frame))
}

App_Prepare_Wire :: struct {
	command_id, commit, app_id, env_id, project_id: string,
}

App_Release_Wire :: struct {
	command_id, app_id, env_id, project_id, commit, ref_kind, ref, manifest_path: string,
}

bridge_hub_handle_app_release :: proc(conn: ^ws.Connection, text: string) {
	cmd: App_Release_Wire
	code, message := "invalid_payload", ""
	release: App_Release
	if json.unmarshal(transmute([]byte)text, &cmd, .JSON, context.temp_allocator) == nil {
		gate := app_gate()
		release, code, message = app_release(&gate, {cmd.app_id, cmd.env_id, cmd.project_id}, {cmd.ref_kind, cmd.ref, cmd.manifest_path, cmd.commit})
	}
	err := app_error(code)
	if message != "" do err.message = message
	app_reply(conn, struct {type, command_id: string, ok: bool, error: Bridge_Result_Error, release: App_Release}{"app_release_result", cmd.command_id, code == "", err, release})
}

bridge_hub_handle_app_prepare :: proc(conn: ^ws.Connection, text: string) {
	cmd: App_Prepare_Wire
	code := "invalid_payload"
	if json.unmarshal(transmute([]byte)text, &cmd, .JSON, context.temp_allocator) == nil {
		gate := app_gate()
		code = app_prepare_begin(&gate, {cmd.app_id, cmd.env_id, cmd.project_id}, cmd.commit)
	}
	if code != "" do fmt.printfln("bridge app prepare refused: %s", code)
	app_reply(conn, struct {type, command_id: string, ok: bool, error: Bridge_Result_Error}{"app_prepare_result", cmd.command_id, code == "", app_error(code)})
}

bridge_hub_handle_app_prepare_status :: proc(conn: ^ws.Connection, text: string) {
	cmd: App_Prepare_Wire
	code := "invalid_payload"
	status: App_Prepare_Status
	if json.unmarshal(transmute([]byte)text, &cmd, .JSON, context.temp_allocator) == nil {
		gate := app_gate()
		status, code = app_prepare_status(&gate, {cmd.app_id, cmd.env_id, cmd.project_id}, cmd.commit)
	}
	app_reply(conn, struct {type, command_id: string, ok: bool, error: Bridge_Result_Error, status: App_Prepare_Status}{"app_prepare_status_result", cmd.command_id, code == "", app_error(code), status})
}

bridge_hub_handle_app_start :: proc(conn: ^ws.Connection, text: string) {
	cmd: App_Start
	code, about := "invalid_payload", ""
	pid, port: int
	if json.unmarshal(transmute([]byte)text, &cmd, .JSON, context.temp_allocator) == nil {
		gate := app_gate()
		code = app_sessions_known()
		status, kr := bridge_vault_status_and_key()
		defer vault.keyring_wipe(&kr)
		if code == "" do pid, port, code, about = app_start_run(&gate, &cmd, &kr if status == .Unlocked else nil)
	}
	if code != "" do fmt.printfln("bridge app start refused: %s", code)
	app_reply(conn, struct {type, command_id, session_id: string, ok: bool, pid, server_port: int, error: Bridge_Result_Error}{"app_start_result", cmd.command_id, cmd.session_id, code == "", pid, port, app_error(code, about)})
	// After the reply, as for shell_start: the Hub learns the pid first, then the exit.
	if code == "" do bridge_shell_kill_apply_intent(cmd.session_id)
}
