package main

// What an app run needs beside its starts (docs/app-runs.md): what is alive here, and the inputs of a
// script run. The Hub asks for the state and converges on it; nothing here decides to start or stop.
//
// A script's inputs arrive three ways. Plain values come with app_start. Secrets and files come
// before it, each sealed like a grant and bound to its run; a secret is kept in memory only, a file
// in the run's folder <data_dir>/apps/<app>/<env>/runs/<run>/. The folder also holds "started", which
// makes a script start at most once.

import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "base:runtime"
import app_manifest "odin_test:lib/app_manifest"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

APP_RUN_FILE :: "app_run_file"
APP_RUN_SECRET :: "app_run_secret"
APP_RUN_INPUT_MAX :: 1024 * 1024
APP_HEALTH_TIMEOUT_MS :: 1500
APP_SECRETS_MAX :: 256
APP_SECRET_KEEP :: 20 * time.Minute // longer than the Hub waits for inputs

// app_sessions_known refuses while surviving processes were not found yet, and starts looking.
app_sessions_known :: proc() -> (code: string) {
	if sync.atomic_load(&bridge_shell_sessions_known) do return ""
	thread.run(bridge_shell_session_reconcile_now)
	return "bridge_reconciling"
}

// ── Health and volumes, as kept in the session ──────────────────────────────

app_health_text :: proc(process: ^app_manifest.Process) -> string {
	if process.health != "" do return bridge_app_join("http:", process.health)
	return "tcp" if process.port != .None else ""
}

app_health_ok :: proc(health: string, port: int) -> bool {
	if health == "" do return true
	if port <= 0 do return false
	if health == "tcp" {
		socket, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, port})
		if err != nil do return false
		net.close(socket)
		return true
	}
	base, url_err := httpc.url_from_parts("http", "127.0.0.1", port) // temp
	if url_err != .None do return false
	path, query := app_health_target(strings.trim_prefix(health, "http:"))
	response, err := httpc.send({
		method = .GET, url = base, path = path, query = query,
		timeout_ms = APP_HEALTH_TIMEOUT_MS, max_response_bytes = 1024 * 1024,
	})
	defer httpc.response_destroy(&response)
	return err == .None && response.status >= 200 && response.status < 400
}

// app_health_target splits a manifest's health path; the HTTP client encodes the parts again. Temp.
app_health_target :: proc(target: string) -> (path: []string, query: []httpc.Query_Param) {
	text, _, search := strings.partition(target, "?")
	// The client refuses empty segments, so a trailing slash is dropped; a redirect to it is healthy.
	parts := make([dynamic]string, context.temp_allocator)
	for part in strings.split(text, "/", context.temp_allocator) do if part != "" do append(&parts, part)
	path = parts[:]
	if search == "" do return
	params := make([dynamic]httpc.Query_Param, context.temp_allocator)
	for pair in strings.split(search, "&", context.temp_allocator) {
		name, _, value := strings.partition(pair, "=")
		if name != "" do append(&params, httpc.Query_Param{name, value})
	}
	return path, params[:]
}

app_volumes_text :: proc(process: ^app_manifest.Process) -> string {
	text := ""
	for volume in process.volumes do text = bridge_app_join(text, volume.name, "\n")
	return text
}

// app_volume_in_use holds a start to the volume rule: a volume that is not shared has one user at a
// time, process or script, and no volume has two processes. Another run of the same environment may
// still be stopping. Starts of an environment exclude each other (app_env_claim_key).
app_volume_in_use :: proc(m: ^Bridge_Shell_Session_Map, manifest: ^app_manifest.Manifest, process: ^app_manifest.Process, ref: Bridge_App_Session) -> bool {
	sync.mutex_guard(&m.mu)
	for _, s in m.sessions {
		if s.kind != .App || s.app.env_id != ref.env_id || s.app.app_id != ref.app_id || !app_session_alive(s) do continue
		if s.app.run_id == ref.run_id && s.app.process == ref.process do continue
		for volume in process.volumes {
			if !app_session_has_volume(s.app, volume.name) do continue
			shared := false
			for declared in manifest.volumes do if declared.name == volume.name do shared = declared.shared
			if !shared || (!ref.script && !s.app.script) do return true
		}
	}
	return false
}

// app_session_alive: a killed process may still be shutting down until its exit was seen.
app_session_alive :: proc(s: Bridge_Shell_Session) -> bool {
	return !bridge_shell_session_status_is_terminal(s.status) || (s.status == .Killed && !s.exit_reported)
}

// ── State of a run ──────────────────────────────────────────────────────────

App_Status_Session :: struct {
	session_id, process:    string,
	run_seq, port:          int,
	live, healthy, killed:  bool,
	exit_code_set:          bool,
	exit_code:              int,
}

// app_run_sessions lists what this bridge knows of a run. All strings are temp.
app_run_sessions :: proc(m: ^Bridge_Shell_Session_Map, run_id: string) -> []App_Status_Session {
	context.allocator = context.temp_allocator
	list := make([dynamic]App_Status_Session)
	probes := make([dynamic]string)
	{
		sync.mutex_guard(&m.mu)
		for _, s in m.sessions {
			if s.kind != .App || s.app.run_id != run_id do continue
			append(&list, App_Status_Session {
				session_id = strings.clone(s.session_id), process = strings.clone(s.app.process), run_seq = s.run_seq, port = s.server_port,
				live = app_session_alive(s), killed = s.status == .Killed, exit_code_set = s.exit_code_set, exit_code = s.exit_code,
			})
			append(&probes, strings.clone(s.app.health) if !bridge_shell_session_status_is_terminal(s.status) else "-")
		}
	}
	for &entry, i in list do if probes[i] != "-" do entry.healthy = app_health_ok(probes[i], entry.port)
	return list[:]
}

App_Status_Wire :: struct {
	command_id, run_id, app_id, env_id, project_id: string,
}

// bridge_hub_handle_app_status answers without a grant: stopping a run must always be possible.
// `grant` says what a start would be refused with.
bridge_hub_handle_app_status :: proc(conn: ^ws.Connection, text: string) {
	cmd: App_Status_Wire
	code, grant := "invalid_payload", ""
	sessions: []App_Status_Session
	if json.unmarshal(transmute([]byte)text, &cmd, .JSON, context.temp_allocator) == nil && bridge_app_id_valid(cmd.run_id) {
		code = app_sessions_known()
		if code == "" {
			gate := app_gate()
			_, grant = app_allowed(&gate, {cmd.app_id, cmd.env_id, cmd.project_id})
			app_remote_listeners_prune(&bridge_shell_session_map) // listeners of runs that ended here
			app_remote_listeners_restore(&bridge_shell_session_map, cmd.run_id) // after a restart of this bridge
			sessions = app_run_sessions(&bridge_shell_session_map, cmd.run_id)
		}
	}
	// registry_revision tells the Hub which snapshot of the run this bridge holds (app_registry.odin); for a
	// script that reaches the app's services, the snapshot of the app's run.
	revision: i64
	if bridge_app_id_valid(cmd.run_id) do revision = app_registry_revision(app_registry_run(&bridge_shell_session_map, cmd.run_id))
	app_reply(conn, struct {type, command_id: string, ok: bool, error: Bridge_Result_Error, grant: string, sessions: []App_Status_Session, registry_revision: i64}{"app_status_result", cmd.command_id, code == "", app_error(code), grant, sessions, revision})
}

// ── Script inputs ───────────────────────────────────────────────────────────

@(private = "file")
App_Held_Secret :: struct {
	run_id, input, value: string, // process heap
	at:                   time.Tick,
}

@(private = "file")
secrets_mutex: sync.Mutex
@(private = "file")
secrets_held: [dynamic]App_Held_Secret

@(private = "file")
secret_drop :: proc(index: int) {
	heap := runtime.default_allocator()
	held := secrets_held[index]
	crypto.zero_explicit(raw_data(held.value), len(held.value))
	delete(held.run_id, heap)
	delete(held.input, heap)
	delete(held.value, heap)
	unordered_remove(&secrets_held, index)
}

app_secret_hold :: proc(run_id, input, value: string) -> bool {
	heap := runtime.default_allocator()
	sync.mutex_guard(&secrets_mutex)
	if secrets_held == nil do secrets_held = make([dynamic]App_Held_Secret, heap)
	for i := len(secrets_held) - 1; i >= 0; i -= 1 {
		held := secrets_held[i]
		if (held.run_id == run_id && held.input == input) || time.tick_since(held.at) > APP_SECRET_KEEP do secret_drop(i)
	}
	if len(secrets_held) >= APP_SECRETS_MAX do return false
	append(&secrets_held, App_Held_Secret{strings.clone(run_id, heap), strings.clone(input, heap), strings.clone(value, heap), time.tick_now()})
	return true
}

app_secrets_forget :: proc(run_id: string) {
	sync.mutex_guard(&secrets_mutex)
	for i := len(secrets_held) - 1; i >= 0; i -= 1 do if secrets_held[i].run_id == run_id do secret_drop(i)
}

// The copies are temp: they reach only the spawn request.
@(private = "file")
app_secrets_of :: proc(run_id: string) -> [][2]string {
	sync.mutex_guard(&secrets_mutex)
	list := make([dynamic][2]string, context.temp_allocator)
	for held in secrets_held {
		if held.run_id != run_id do continue
		append(&list, [2]string{strings.clone(held.input, context.temp_allocator), strings.clone(held.value, context.temp_allocator)})
	}
	return list[:]
}

// app_sealed_open opens a sealed command with the checks every enc_spec gets: current epoch, then
// binding to this bridge, session, kind and boot, then freshness. The document has the binding's members
// and exactly `texts` and `integers`.
app_sealed_open :: proc(sealed: string, kinds, texts, integers: []string, bridge_id, session_id: string, kr: ^vault.Vault_Keyring, boot_id: string, now_ms: i64) -> (o: json.Object, code: string) {
	if len(sealed) > APP_RUN_INPUT_MAX do return nil, "invalid_payload"
	if kr == nil do return nil, "vault_locked"
	if _, epoch, _, res := vault.envelope_header(sealed); res == .Ok && epoch < kr.current_epoch do return nil, "grant_stale_epoch"
	text, opened := bridge_open_current_epoch_token(sealed, kr, context.temp_allocator)
	if !opened do return nil, "grant_bad_seal"
	defer crypto.zero_explicit(raw_data(text), len(text))
	names, numbers := make([dynamic]string, context.temp_allocator), make([dynamic]string, context.temp_allocator)
	append(&names, "bridge_id", "session_id", "kind", "boot_id", "nonce")
	append(&names, ..texts)
	append(&numbers, "timestamp")
	append(&numbers, ..integers)
	exact: bool
	o, exact = app_fields_exact(text, names[:], numbers[:])
	if !exact do return nil, "invalid_payload"
	get :: proc(o: json.Object, name: string) -> string {
		s, _ := o[name].(json.String)
		return string(s)
	}
	kind, known := get(o, "kind"), false
	for k in kinds do known ||= k == kind
	if !known do return nil, "invalid_payload"
	spec := Bridge_Shell_Enc_Spec{bridge_id = get(o, "bridge_id"), session_id = get(o, "session_id"), kind = kind, boot_id = get(o, "boot_id")}
	if bridge_enc_spec_check_binding(spec, bridge_id, session_id, kind, boot_id) != "" do return nil, "grant_wrong_target"
	if bridge_enc_spec_check_fresh(i64(o["timestamp"].(json.Integer)), get(o, "nonce"), now_ms) != "" do return nil, "grant_expired"
	return o, ""
}

// app_run_input accepts one sealed secret or one part of a file, under a grant in force and with the
// checks every enc_spec gets. Parts are written in order; the same part may come again.
app_run_input :: proc(gate: ^App_Gate, target: App_Target, run_id, sealed: string, kr: ^vault.Vault_Keyring, boot_id: string, now_ms: i64) -> (code: string) {
	if !bridge_app_id_valid(run_id) || len(sealed) > APP_RUN_INPUT_MAX do return "invalid_payload"
	if _, code = app_allowed(gate, target); code != "" do return
	o: json.Object
	o, code = app_sealed_open(sealed, {APP_RUN_FILE, APP_RUN_SECRET}, {"app_id", "env_id", "input", "name", "data"}, {"offset"}, gate.bridge_id, run_id, kr, boot_id, now_ms)
	if code != "" do return
	get :: proc(o: json.Object, name: string) -> string {
		s, _ := o[name].(json.String)
		return string(s)
	}
	kind, input := get(o, "kind"), get(o, "input")
	if get(o, "app_id") != target.app_id || get(o, "env_id") != target.env_id || !app_manifest.input_name_valid(input) do return "grant_wrong_target"

	run_dir, made := app_env_directory(gate.data_dir, target.app_id, target.env_id, "runs", run_id)
	if !made do return "storage_failed"
	if os.exists(bridge_app_join(run_dir, "/started")) do return "app_run_ended"
	if kind == APP_RUN_SECRET {
		if len(get(o, "data")) > app_manifest.VALUE_MAX_BYTES do return "invalid_payload"
		return "" if app_secret_hold(run_id, input, get(o, "data")) else "busy"
	}
	name := get(o, "name")
	if !app_manifest.file_name_valid(name) do return "invalid_payload"
	data, decode_err := base64.decode(get(o, "data"), allocator = context.temp_allocator)
	if decode_err != nil do return "invalid_payload"
	dir: string
	dir, made = app_env_directory(gate.data_dir, target.app_id, target.env_id, "runs", run_id, "files", input)
	if !made do return "storage_failed"
	return app_file_part(bridge_app_join(dir, "/", name), i64(o["offset"].(json.Integer)), data)
}

@(private = "file")
app_file_part :: proc(path: string, offset: i64, data: []byte) -> (code: string) {
	if info, err := os.lstat(path, context.temp_allocator); err == nil && info.type != .Regular do return "invalid_payload"
	file, open_err := os.open(path, {.Write, .Create}, {.Read_User, .Write_User})
	if open_err != nil do return "storage_failed"
	defer os.close(file)
	size, size_err := os.file_size(file)
	if size_err != nil do return "storage_failed"
	limit := i64(app_manifest.MAX_FILE_MB) * 1024 * 1024
	if offset < 0 || offset > size || offset + i64(len(data)) > limit do return "invalid_payload"
	if offset == 0 && os.truncate(file, 0) != nil do return "storage_failed"
	written, write_err := os.write_at(file, data, offset)
	return "" if write_err == nil && written == len(data) else "storage_failed"
}

App_Run_Input_Wire :: struct {
	command_id, run_id, app_id, env_id, project_id, sealed: string,
}

bridge_hub_handle_app_run_input :: proc(conn: ^ws.Connection, text: string) {
	cmd: App_Run_Input_Wire
	code := "invalid_payload"
	if json.unmarshal(transmute([]byte)text, &cmd, .JSON, context.temp_allocator) == nil {
		status, kr := bridge_vault_status_and_key()
		defer vault.keyring_wipe(&kr)
		gate := app_gate()
		code = app_run_input(&gate, {cmd.app_id, cmd.env_id, cmd.project_id}, cmd.run_id, cmd.sealed, &kr if status == .Unlocked else nil, bridge_unseal_boot_id(), bridge_now_unix_ms())
	}
	if code != "" do fmt.printfln("bridge app run input refused: %s", code)
	app_reply(conn, struct {type, command_id: string, ok: bool, error: Bridge_Result_Error}{"app_run_input_result", cmd.command_id, code == "", app_error(code)})
}

// app_script_inputs checks everything a script was given and returns its variables: INPUT_<NAME> for
// each value, the folder for a file input, and the run's folder and JSON file. The file holds all
// values but secrets. Results are temp.
app_script_inputs :: proc(data_dir: string, start: ^App_Start, script: ^app_manifest.Script) -> (env: [][2]string, code: string) {
	context.allocator = context.temp_allocator
	run_dir, made := app_env_directory(data_dir, start.app_id, start.env_id, "runs", start.run_id)
	if !made do return nil, "storage_failed"
	submission := start.inputs if start.inputs != "" else "{}"
	_, given, _, shaped := app_manifest.parse_submission(script.inputs, submission)
	if !shaped do return nil, "inputs_invalid"
	secrets := app_secrets_of(start.run_id)
	for name in given {
		held := false
		for pair in secrets do if pair[0] == name do held = true
		if !held do return nil, "inputs_missing"
	}
	if secrets == nil do secrets = make([][2]string, 0)
	values, _, valid := app_manifest.check_submission(script.inputs, submission, secrets if len(given) > 0 else nil)
	if !valid do return nil, "inputs_invalid"

	list := make([dynamic][2]string)
	document := make(map[string]json.Value)
	for entry in values {
		variable := bridge_app_join("INPUT_", strings.to_upper(entry.name))
		switch v in entry.value {
		case string:
			append(&list, [2]string{variable, v})
			document[entry.name] = json.String(v)
		case bool:
			append(&list, [2]string{variable, "true" if v else "false"})
			document[entry.name] = json.Boolean(v)
		case []string:
			chosen := make(json.Array)
			for text in v do append(&chosen, json.Value(json.String(text)))
			encoded, err := json.marshal(v)
			if err != nil do return nil, "storage_failed"
			append(&list, [2]string{variable, string(encoded)})
			document[entry.name] = chosen
		case []app_manifest.File_Info:
			folder := bridge_app_join(run_dir, "/files/", entry.name)
			paths := make(json.Array)
			for file in v {
				path := bridge_app_join(folder, "/", file.name)
				info, err := os.lstat(path, context.temp_allocator)
				if err != nil || info.type != .Regular || info.size != file.size_bytes do return nil, "inputs_missing"
				append(&paths, json.Value(json.String(path)))
			}
			append(&list, [2]string{variable, folder})
			document[entry.name] = paths
		}
	}
	for name in given {
		for pair in secrets do if pair[0] == name do append(&list, [2]string{bridge_app_join("INPUT_", strings.to_upper(name)), pair[1]})
	}
	encoded, err := json.marshal(document, {sort_maps_by_key = true})
	file := bridge_app_join(run_dir, "/inputs.json")
	if err != nil || !bridge_retry_atomic_write(file, encoded) do return nil, "storage_failed"
	append(&list, [2]string{"NINJY_RUN_DIR", run_dir}, [2]string{"NINJY_INPUTS", file})
	return list[:], ""
}

// app_env_add appends to an environment it owns; a name that is already set is refused.
app_env_add :: proc(env, more: [][2]string) -> (out: [][2]string, code: string) {
	list := make([dynamic][2]string)
	append(&list, ..env)
	delete(env)
	for pair in more {
		for existing in list {
			if existing[0] != pair[0] do continue
			app_env_delete(list[:])
			return nil, "app_env_conflict"
		}
		append(&list, [2]string{strings.clone(pair[0]), strings.clone(pair[1])})
	}
	return list[:], ""
}

// app_script_claim records that a script is being started; false means it was before.
app_script_claim :: proc(data_dir: string, start: ^App_Start) -> bool {
	run_dir, made := app_env_directory(data_dir, start.app_id, start.env_id, "runs", start.run_id)
	if !made do return false
	file, err := os.open(bridge_app_join(run_dir, "/started"), {.Write, .Create, .Excl}, {.Read_User, .Write_User})
	if err != nil do return false
	os.close(file)
	return true
}
