package main

// Cross-bridge agent runs, Phase 3 of the agent-only shell redesign (design artifact
// art_18eee3f2f229fe9b, §2.3 B and §2.4). Two halves live here:
//
// CALLER SIDE (the bridge hosting the agent). agent.run.* on a run id that names
// another bridge, or agent.run.start with bridge_id = another bridge, is relayed
// through the Hub's stateless REST relay (/api/v1/bridges/{target}/agent-runs/...)
// with the agent's own instance token, so the Hub authorizes the agent and the target
// bridge scopes the run to it. Nothing is stored on the Hub.
//   - start seals cmd/cwd into an enc_spec bound to the target bridge, the run id
//     (chosen here, self-routing), kind "agent_run" and the target's boot id. Boot ids
//     are cached per target and refreshed once when the target says it restarted.
//   - wait registers a waiter FIRST (no lost wakeup), then polls status: immediately,
//     whenever the Hub pushes agent_run_wait_wake, and every 15s as the fallback for
//     a lost push. A target unreachable for 60s releases the caller with a
//     recoverable `bridge_offline`; the run keeps going and is still tracked.
//   - a caller that hangs up (or whose wait ceiling passes) flips the run to
//     notify-on-exit on the target, so its end arrives as a durable notice.
//   - the 30s sweep runs a watchdog over live remote runs (only when there are any):
//     a target unreachable for more than 2 minutes gets the agent one notice.
//
// TARGET SIDE (the bridge that executes). The Hub forwards agent_run_* commands over
// the WS; agent_run_serve_command answers them with the same bodies the local RPCs
// produce, after checking the run belongs to the agent the Hub authenticated.

import "base:runtime"
import "core:crypto"
import json "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import agent_runtime "odin_test:lib/agent_runtime"
import httpc "odin_test:lib/httpc"
import local_socket "odin_test:lib/local_socket"
import vault "odin_test:lib/vault"

// Fallback status poll while a remote foreground wait is parked.
agent_run_remote_poll_ms := 15_000
// How long a remote wait rides out an unreachable target before releasing its caller.
agent_run_remote_offline_grace_ms: i64 = 60_000
// The watchdog's probe interval, and how long a target may stay unreachable before
// the agent is told.
agent_run_remote_watchdog_ms: i64 = 30_000
agent_run_remote_unreachable_notify_ms: i64 = 2 * 60_000

// The Hub waits up to 30s for the target; leave room for that plus transport.
AGENT_RUN_REMOTE_HTTP_TIMEOUT_MS :: 45_000
AGENT_RUN_REMOTE_PROBE_TIMEOUT_MS :: 10_000

// The error a remote wait or op returns when the target cannot be reached. The run
// is not affected; the agent can ask again later.
AGENT_RUN_BRIDGE_OFFLINE_CODE :: "bridge_offline"
// The cause the target sets when an enc_spec names one of its previous processes.
AGENT_RUN_STALE_BOOT_CAUSE :: "stale_boot_id"

// ---- seams ------------------------------------------------------------------------

Agent_Run_Remote_Backend :: struct {
	fetch:     Bridge_Hub_Fetch,
	// seal encrypts under the vault's current epoch (temp-allocated result).
	seal:      proc(plaintext: string) -> (string, bool),
	// open_spec decrypts a relayed enc_spec under the current epoch; code is "" or a
	// local error code (vault_locked, invalid_vault_key). plaintext is temp-allocated.
	open_spec: proc(enc_spec: string) -> (plaintext: string, code: string),
	// rec_for finds the Hub credential of a locally hosted agent (watchdog probes).
	rec_for:   proc(agent_instance_id: string) -> (Bridge_Local_Agent_Token_Record, bool),
	now_ms:    proc() -> i64,
}

agent_run_remote_backend := Agent_Run_Remote_Backend{
	fetch     = bridge_hub_http_send,
	seal      = agent_run_remote_seal,
	open_spec = agent_run_remote_open_spec,
	rec_for   = bridge_rollover_rec_for,
	now_ms    = bridge_now_unix_ms,
}

agent_run_remote_seal :: proc(plaintext: string) -> (string, bool) {
	kr, ok := bridge_read_vault_keyring()
	if !ok do return "", false
	defer vault.keyring_wipe(&kr)
	return vault.seal_string(plaintext, &kr, context.temp_allocator)
}

agent_run_remote_open_spec :: proc(enc_spec: string) -> (plaintext: string, code: string) {
	status, kr := bridge_vault_status_and_key()
	defer vault.keyring_wipe(&kr)
	if status != .Unlocked do return "", "vault_locked"
	if enc_spec == "" || !vault.is_armored(enc_spec) do return "", "invalid_vault_key"
	text, ok := bridge_open_current_epoch_token(enc_spec, &kr, context.temp_allocator)
	if !ok || len(text) == 0 do return "", "invalid_vault_key"
	return text, ""
}

// ---- Hub REST ---------------------------------------------------------------------

Agent_Run_Remote_Reply :: struct {
	status: int,    // HTTP status; 0 when no answer arrived
	data:   string, // success: the envelope's data object (temp-allocated)
	code:   string, // failure: local error code (temp-allocated)
	message: string, // failure: message (temp-allocated)
}

agent_run_remote_reply_ok :: proc(r: Agent_Run_Remote_Reply) -> bool { return r.status >= 200 && r.status < 300 }

// agent_run_remote_unreachable: the target (or the Hub) could not be reached. The run
// itself is unaffected, so the caller rides it out rather than failing.
agent_run_remote_unreachable :: proc(r: Agent_Run_Remote_Reply) -> bool {
	if r.status == 0 do return true
	switch r.code {
	case "bridge_offline", "bridge_timeout", "bridge_busy": return true
	}
	return r.status == 502 || r.status == 503 || r.status == 504
}

// agent_run_remote_request performs one relay call as the agent (bridge credential plus
// the agent's instance token, the same pair agent.rest.request uses).
agent_run_remote_request :: proc(token: string, method: httpc.Method, path: []string, query: []httpc.Query_Param = nil, body: httpc.Body = nil, timeout_ms := AGENT_RUN_REMOTE_HTTP_TIMEOUT_MS) -> Agent_Run_Remote_Reply {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	headers := [?]httpc.Header{httpc.bearer(credential), {name = "X-Heimdall-Instance-Token", value = token}}
	req := httpc.Request{
		method = method, url = bridge_hub_url(), path = path, query = query, headers = headers[:],
		timeout_ms = timeout_ms, connect_timeout_ms = httpc.DEFAULT_TIMEOUT_MS,
	}
	req.body = body
	resp, err := bridge_http_request_retry(req, fetch = agent_run_remote_backend.fetch)
	defer httpc.response_destroy(&resp)
	if err != .None do return {status = 0, code = AGENT_RUN_BRIDGE_OFFLINE_CODE, message = "the Hub could not be reached"}
	text := httpc.text(resp)
	out := Agent_Run_Remote_Reply{status = resp.status}
	if agent_run_remote_reply_ok(out) {
		envelope: struct {
			data: json.Value,
		}
		data_text := "{}"
		if json.unmarshal_string(text, &envelope, allocator = context.temp_allocator) == nil && envelope.data != nil {
			if raw, merr := json.marshal(envelope.data, allocator = context.temp_allocator); merr == nil do data_text = string(raw)
		}
		out.data = data_text
		return out
	}
	// A Hub error: {"error":{"code","cause","message"}}. The cause is the target
	// bridge's own code when it refused (invalid_cwd, output_reclaimed, ...).
	werr, found := contracts.wire_error_parse(text, context.temp_allocator)
	out.code = "hub_error"
	out.message = strings.clone(text, context.temp_allocator)
	if found {
		out.code = strings.clone(werr.cause if werr.cause != "" else contracts.error_code_string(werr.code), context.temp_allocator)
		if werr.message != "" do out.message = strings.clone(werr.message, context.temp_allocator)
	}
	return out
}

agent_run_remote_error :: proc(request_id: string, r: Agent_Run_Remote_Reply) -> string {
	code := r.code if r.code != "" else "hub_error"
	return bridge_local_response_error(request_id, code, r.message)
}

// ---- boot id cache ----------------------------------------------------------------

@(private = "file")
_agent_run_boot_ids: map[string]string // target bridge id -> unseal boot id (heap)
@(private = "file")
_agent_run_boot_mu: sync.Mutex

// agent_run_remote_boot_id returns the target's current unseal boot id (temp), from
// the cache unless refresh is set or nothing is cached. An enc_spec bound to a stale
// boot id is refused by the target, so the caller refreshes once on that refusal.
agent_run_remote_boot_id :: proc(token, target: string, refresh: bool) -> (boot_id: string, reply: Agent_Run_Remote_Reply) {
	heap := _agent_run_remote_heap()
	if !refresh {
		sync.mutex_lock(&_agent_run_boot_mu)
		cached, found := _agent_run_boot_ids[target]
		out := strings.clone(cached, context.temp_allocator) if found else ""
		sync.mutex_unlock(&_agent_run_boot_mu)
		if out != "" do return out, {status = 200}
	}
	path := [?]string{"api", "v1", "bridges", target, "public-key"}
	r := agent_run_remote_request(token, .GET, path[:])
	if !agent_run_remote_reply_ok(r) do return "", r
	key: struct {
		unseal_boot_id: string,
	}
	_ = json.unmarshal_string(r.data, &key, allocator = context.temp_allocator)
	boot := key.unseal_boot_id
	if !ctl_style_boot_id_valid(boot) {
		return "", {status = 409, code = "bridge_offline", message = "the target bridge has not announced a boot id (it may be offline or locked)"}
	}
	sync.mutex_lock(&_agent_run_boot_mu)
	if _agent_run_boot_ids == nil do _agent_run_boot_ids = make(map[string]string, allocator = heap)
	if old_key, old_value, found := _agent_run_boot_entry(target); found {
		delete_key(&_agent_run_boot_ids, target)
		delete(old_key, heap)
		delete(old_value, heap)
	}
	_agent_run_boot_ids[strings.clone(target, heap)] = strings.clone(boot, heap)
	sync.mutex_unlock(&_agent_run_boot_mu)
	return boot, r
}

@(private = "file")
_agent_run_boot_entry :: proc(target: string) -> (key, value: string, found: bool) {
	for k, v in _agent_run_boot_ids do if k == target do return k, v, true
	return "", "", false
}

// agent_run_remote_boot_cache_reset clears the cache (tests).
agent_run_remote_boot_cache_reset :: proc() {
	heap := _agent_run_remote_heap()
	sync.mutex_lock(&_agent_run_boot_mu)
	defer sync.mutex_unlock(&_agent_run_boot_mu)
	for k, v in _agent_run_boot_ids {
		delete(k, heap)
		delete(v, heap)
	}
	clear(&_agent_run_boot_ids)
}

// Same rule ham-ctl applies to a boot id (ctl_shell_boot_id_valid): 1..64 lowercase hex.
ctl_style_boot_id_valid :: proc(boot_id: string) -> bool {
	if boot_id == "" || len(boot_id) > 64 do return false
	for c in transmute([]u8)boot_id {
		switch c {
		case '0' ..= '9', 'a' ..= 'f':
		case:
			return false
		}
	}
	return true
}

// Everything the caches hold outlives the request that put it there (RPC threads,
// the sweep thread, the Hub loop): process heap, never context.allocator.
@(private = "file")
_agent_run_remote_heap :: proc() -> runtime.Allocator { return runtime.default_allocator() }

// agent_run_bridge_id_valid: a bridge id that is safe as one URL path segment.
agent_run_bridge_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 128 do return false
	for c in transmute([]u8)id {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok do return false
	}
	return true
}

// ---- live remote runs (the watchdog's working set) --------------------------------

Agent_Run_Remote_Live :: struct {
	agent_instance_id:    string,
	target_bridge_id:     string,
	started_ms:           i64,
	last_probe_ms:        i64,
	unreachable_since_ms: i64,
	notified:             bool,
}

@(private = "file")
_agent_run_remote_live: map[string]Agent_Run_Remote_Live // run id -> entry (heap)
@(private = "file")
_agent_run_remote_live_mu: sync.Mutex

agent_run_remote_live_add :: proc(run_id, agent_instance_id, target: string, started_ms: i64) {
	heap := _agent_run_remote_heap()
	sync.mutex_lock(&_agent_run_remote_live_mu)
	defer sync.mutex_unlock(&_agent_run_remote_live_mu)
	if _agent_run_remote_live == nil do _agent_run_remote_live = make(map[string]Agent_Run_Remote_Live, allocator = heap)
	if run_id in _agent_run_remote_live do return
	_agent_run_remote_live[strings.clone(run_id, heap)] = Agent_Run_Remote_Live{
		agent_instance_id = strings.clone(agent_instance_id, heap),
		target_bridge_id  = strings.clone(target, heap),
		started_ms        = started_ms,
		last_probe_ms     = started_ms,
	}
}

agent_run_remote_live_remove :: proc(run_id: string) {
	heap := _agent_run_remote_heap()
	sync.mutex_lock(&_agent_run_remote_live_mu)
	defer sync.mutex_unlock(&_agent_run_remote_live_mu)
	key, e, found := _agent_run_remote_live_entry(run_id)
	if !found do return
	delete_key(&_agent_run_remote_live, run_id)
	delete(key, heap)
	delete(e.agent_instance_id, heap)
	delete(e.target_bridge_id, heap)
}

@(private = "file")
_agent_run_remote_live_entry :: proc(run_id: string) -> (key: string, e: Agent_Run_Remote_Live, found: bool) {
	for k, v in _agent_run_remote_live do if k == run_id do return k, v, true
	return "", {}, false
}

// agent_run_remote_live_count is a test seam (and the watchdog's idle check).
agent_run_remote_live_count :: proc() -> int {
	sync.mutex_lock(&_agent_run_remote_live_mu)
	defer sync.mutex_unlock(&_agent_run_remote_live_mu)
	return len(_agent_run_remote_live)
}

agent_run_remote_live_reset :: proc() {
	heap := _agent_run_remote_heap()
	sync.mutex_lock(&_agent_run_remote_live_mu)
	defer sync.mutex_unlock(&_agent_run_remote_live_mu)
	for k, v in _agent_run_remote_live {
		delete(k, heap)
		delete(v.agent_instance_id, heap)
		delete(v.target_bridge_id, heap)
	}
	clear(&_agent_run_remote_live)
}

// agent_run_remote_recover rebuilds the working set from the ledgers at bridge start:
// every remote entry still `running` and younger than the ledger's 45-minute expiry.
agent_run_remote_recover :: proc(data_dir: string, now_ms: i64) {
	dir := agent_run_ledger_dir(data_dir, context.temp_allocator)
	infos, rerr := os.read_directory_by_path(dir, -1, context.allocator)
	if rerr != nil do return
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos {
		if info.type != .Regular || !strings.has_suffix(info.name, ".json") do continue
		arena_entries := agent_run_ledger_load(info.fullpath, context.temp_allocator)
		for e in arena_entries.entries {
			if e.last_status != "running" || e.target_bridge_id == "" || e.target_bridge_id == bridge_config.daemon_id do continue
			if now_ms - e.started_at_ms > AGENT_RUN_LEDGER_REMOTE_EXPIRE_MS do continue
			agent_run_remote_live_add(e.run_id, arena_entries.agent_instance_id, e.target_bridge_id, e.started_at_ms)
		}
	}
}

// agent_run_remote_note_status records what the caller learned about a remote run:
// the ledger entry is updated, and a terminal run leaves the watchdog's set.
agent_run_remote_note_status :: proc(agent_instance_id, run_id, status: string, exit_code: int, has_exit_code: bool) {
	if !contracts.agent_run_status_known(status) do return
	now := agent_run_remote_backend.now_ms()
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	_ = agent_run_ledger_set_status(data_dir, agent_instance_id, run_id, status, exit_code, has_exit_code, now)
	if status != "running" do agent_run_remote_live_remove(run_id)
}

// ---- caller side: the relayed ops ---------------------------------------------------

// Fields a relayed answer is read for (the target's Agent_Run_View).
Agent_Run_Remote_View :: struct {
	run_id:     string,
	status:     string,
	background: bool,
	exit_code:  Maybe(int),
}

agent_run_remote_view :: proc(data: string) -> (Agent_Run_Remote_View, bool) {
	v: Agent_Run_Remote_View
	if json.unmarshal_string(data, &v, allocator = context.temp_allocator) != nil do return {}, false
	return v, v.status != ""
}

// agent_run_remote_target resolves the full bridge id of a run on another bridge:
// the caller's ledger has it; otherwise a real bridge id is brg_<hex16>.
agent_run_remote_target :: proc(run_id, agent_instance_id: string) -> string {
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	if e, found := agent_run_ledger_find(data_dir, agent_instance_id, run_id, context.temp_allocator); found && e.target_bridge_id != "" {
		return e.target_bridge_id
	}
	hex, _ := agent_run_id_bridge_hex(run_id)
	return strings.concatenate({"brg_", hex}, context.temp_allocator)
}

agent_run_remote_rpc_start :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record, target: string) -> string {
	if strings.trim_space(rec.instance_token) == "" do return bridge_local_response_error(request_id, "unavailable", "Bridge-held instance token is unavailable")
	if strings.trim_space(rec.agent_instance_id) == "" do return bridge_local_response_error(request_id, "forbidden", "cross-bridge runs are started by an agent")
	if !agent_run_bridge_id_valid(target) do return bridge_local_response_error(request_id, "bad_request", "invalid bridge_id")
	cmd := bridge_local_extract_json_string(params, "cmd", "", context.temp_allocator)
	if strings.trim_space(cmd) == "" do return bridge_local_response_error(request_id, "bad_request", "agent run requires a command (cmd)")
	cwd := bridge_local_extract_json_string(params, "cwd", "", context.temp_allocator)
	label := bridge_local_extract_json_string(params, "label", "", context.temp_allocator)
	background := bridge_agent_params_bool(params, "background")
	timeout_ms := i64(bridge_local_extract_json_int(params, "timeout_ms", 0))

	run_id := agent_run_new_id(target, context.temp_allocator)
	last: Agent_Run_Remote_Reply
	for attempt in 0 ..< 2 {
		boot, boot_reply := agent_run_remote_boot_id(rec.instance_token, target, attempt > 0)
		if boot == "" do return agent_run_remote_error(request_id, boot_reply)

		raw: [16]byte
		crypto.rand_bytes(raw[:])
		now := agent_run_remote_backend.now_ms()
		spec := contracts.Agent_Run_Enc_Spec{
			cmd = cmd, cwd = cwd, timestamp = now, nonce = vault.hex_encode_lower(raw[:], context.temp_allocator),
			bridge_id = target, session_id = run_id, kind = contracts.AGENT_RUN_ENC_SPEC_KIND, boot_id = boot,
		}
		plain, perr := json.marshal(spec, allocator = context.temp_allocator)
		if perr != nil do return bridge_local_response_error(request_id, "internal", "could not encode the run spec")
		sealed, sealed_ok := agent_run_remote_backend.seal(string(plain))
		if !sealed_ok do return bridge_local_response_error(request_id, "vault_locked", "vault is locked on this bridge; the run spec cannot be sealed")

		body := httpc.json_body(contracts.Agent_Run_Start_Body{
			run_id = run_id, enc_spec = sealed, label = label, background = background, run_timeout_ms = timeout_ms,
		})

		path := [?]string{"api", "v1", "bridges", target, "agent-runs"}
		last = agent_run_remote_request(rec.instance_token, .POST, path[:], body = body)
		if agent_run_remote_reply_ok(last) {
			data_dir := bridge_shell_data_dir()
			defer delete(data_dir)
			preview := cmd
			if len(preview) > AGENT_RUN_LEDGER_CMD_PREVIEW do preview = preview[:AGENT_RUN_LEDGER_CMD_PREVIEW]
			agent_run_ledger_upsert(data_dir, rec.agent_instance_id, Agent_Run_Ledger_Entry{
				run_id = run_id, target_bridge_id = target, cmd_preview = preview, cwd = cwd,
				mode = "bg" if background else "fg", started_at_ms = now, updated_at_ms = now, last_status = "running",
			}, now)
			agent_run_remote_live_add(run_id, rec.agent_instance_id, target, now)
			if agent_run_sweep_autostart do bridge_shell_session_sweep_ensure_started()
			return bridge_local_response_data(request_id, last.data)
		}
		if last.code != AGENT_RUN_STALE_BOOT_CAUSE do break
	}
	return agent_run_remote_error(request_id, last)
}

// agent_run_remote_rpc serves wait/status/log/kill for a run on another bridge.
agent_run_remote_rpc :: proc(request_id, op, run_id, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	if strings.trim_space(rec.instance_token) == "" do return bridge_local_response_error(request_id, "unavailable", "Bridge-held instance token is unavailable")
	target := agent_run_remote_target(run_id, rec.agent_instance_id)
	switch op {
	case "run.wait":
		return agent_run_remote_wait(request_id, run_id, target, params, rec, bridge_local_request_peer, bridge_local_request_peer_set)
	case "run.status":
		r := agent_run_remote_status(rec, target, run_id)
		if !agent_run_remote_reply_ok(r) do return agent_run_remote_error(request_id, r)
		return bridge_local_response_data(request_id, r.data)
	case "run.log":
		r := agent_run_remote_log(rec, target, run_id, params)
		if !agent_run_remote_reply_ok(r) do return agent_run_remote_error(request_id, r)
		return bridge_local_response_data(request_id, r.data)
	case "run.kill":
		path := [?]string{"api", "v1", "bridges", target, "agent-runs", run_id}
		r := agent_run_remote_request(rec.instance_token, .DELETE, path[:])
		if !agent_run_remote_reply_ok(r) do return agent_run_remote_error(request_id, r)
		return bridge_local_response_data(request_id, r.data)
	}
	return bridge_local_response_error(request_id, "bad_request", "unknown local op")
}

// agent_run_remote_status asks the target and records what it learned.
agent_run_remote_status :: proc(rec: Bridge_Local_Agent_Token_Record, target, run_id: string, timeout_ms := AGENT_RUN_REMOTE_HTTP_TIMEOUT_MS) -> Agent_Run_Remote_Reply {
	path := [?]string{"api", "v1", "bridges", target, "agent-runs", run_id, "status"}
	r := agent_run_remote_request(rec.instance_token, .GET, path[:], timeout_ms = timeout_ms)
	if agent_run_remote_reply_ok(r) {
		if v, ok := agent_run_remote_view(r.data); ok {
			code, has := v.exit_code.?
			agent_run_remote_note_status(rec.agent_instance_id, run_id, v.status, code, has)
		}
	}
	return r
}

agent_run_remote_log :: proc(rec: Bridge_Local_Agent_Token_Record, target, run_id, params: string) -> Agent_Run_Remote_Reply {
	query := make([dynamic]httpc.Query_Param, context.temp_allocator)
	for key in ([]string{"tail", "threshold", "offset", "limit"}) {
		if n := bridge_local_extract_json_int(params, key, 0); n > 0 do append(&query, httpc.Query_Param{name = key, value = fmt.tprintf("%d", n)})
	}
	if grep := bridge_local_extract_json_string(params, "grep", "", context.temp_allocator); grep != "" {
		append(&query, httpc.Query_Param{name = "grep", value = grep})
	}
	path := [?]string{"api", "v1", "bridges", target, "agent-runs", run_id, "log"}
	return agent_run_remote_request(rec.instance_token, .GET, path[:], query = query[:])
}

// agent_run_remote_background flips the run to notify-on-exit on the target. Best effort:
// a failure only means the agent learns the end from status/list instead of a notice.
agent_run_remote_background :: proc(rec: Bridge_Local_Agent_Token_Record, target, run_id: string) -> Agent_Run_Remote_Reply {
	path := [?]string{"api", "v1", "bridges", target, "agent-runs", run_id, "background"}
	r := agent_run_remote_request(rec.instance_token, .POST, path[:], body = httpc.json_body(struct{}{}), timeout_ms = AGENT_RUN_REMOTE_PROBE_TIMEOUT_MS)
	if agent_run_remote_reply_ok(r) {
		data_dir := bridge_shell_data_dir()
		defer delete(data_dir)
		if e, found := agent_run_ledger_find(data_dir, rec.agent_instance_id, run_id, context.temp_allocator); found && e.mode != "bg" {
			e.mode = "bg"
			e.updated_at_ms = agent_run_remote_backend.now_ms()
			agent_run_ledger_upsert(data_dir, rec.agent_instance_id, e, e.updated_at_ms)
		}
	}
	return r
}

// agent_run_remote_annotate adds a release flag and a message to a relayed run view.
agent_run_remote_annotate :: proc(data, flag, message: string) -> string {
	value, perr := json.parse_string(data, allocator = context.temp_allocator)
	obj, is_obj := value.(json.Object)
	if perr != nil || !is_obj do return data
	if flag != "" do obj[flag] = json.Boolean(true)
	if message != "" do obj["message"] = json.String(message)
	out, merr := json.marshal(json.Value(obj), allocator = context.temp_allocator)
	if merr != nil do return data
	return string(out)
}

// agent_run_remote_bare_view is the view a released wait answers with when it never
// read the run's status (temp-allocated).
agent_run_remote_bare_view :: proc(run_id, target: string) -> string {
	out, _ := json.marshal(struct {
		run_id, bridge_id: string,
	}{run_id, target}, allocator = context.temp_allocator)
	return string(out)
}

// agent_run_remote_wait parks a foreground caller on a run on another bridge.
agent_run_remote_wait :: proc(request_id, run_id, target, params: string, rec: Bridge_Local_Agent_Token_Record, peer: local_socket.Socket, have_peer: bool) -> string {
	timeout_ms := bridge_local_extract_json_int(params, "timeout_ms", BRIDGE_SHELL_WAIT_DEFAULT_MS)
	if timeout_ms <= 0 || timeout_ms > BRIDGE_SHELL_WAIT_MAX_MS do timeout_ms = BRIDGE_SHELL_WAIT_MAX_MS

	// REGISTER BEFORE CHECK (see agent_run_wait): a wake landing between the status
	// read and the block is held by the waiter, never lost.
	w := bridge_shell_wait_register(run_id)
	defer bridge_shell_wait_unregister(run_id, w)

	now := agent_run_remote_backend.now_ms()
	deadline := now + i64(timeout_ms)
	offline_since: i64 = 0
	last_data := ""
	for {
		r := agent_run_remote_status(rec, target, run_id)
		now = agent_run_remote_backend.now_ms()
		switch {
		case agent_run_remote_reply_ok(r):
			offline_since = 0
			last_data = r.data
			v, _ := agent_run_remote_view(r.data)
			if v.status != "" && v.status != "running" {
				log_params, _ := json.marshal(struct {
					tail, threshold: int,
				}{BRIDGE_SHELL_TAIL_KEEP, BRIDGE_SHELL_TAIL_THRESHOLD}, allocator = context.temp_allocator)
				lr := agent_run_remote_log(rec, target, run_id, string(log_params))
				if agent_run_remote_reply_ok(lr) do return bridge_local_response_data(request_id, lr.data)
				if lr.code == BRIDGE_SHELL_OUTPUT_RECLAIMED_CODE do return agent_run_remote_error(request_id, lr)
				return bridge_local_response_data(request_id, agent_run_remote_annotate(r.data, "", "The run finished; its output could not be read just now. Try 'shell log' again."))
			}
			if v.background {
				return bridge_local_response_data(request_id, agent_run_remote_annotate(r.data, "", "Run is in the background; you will be notified when it finishes."))
			}
		case agent_run_remote_unreachable(r):
			if offline_since == 0 do offline_since = now
			if now - offline_since >= agent_run_remote_offline_grace_ms {
				return bridge_local_response_error(request_id, AGENT_RUN_BRIDGE_OFFLINE_CODE, fmt.tprintf(
					"recoverable: run %s on bridge %s could not be reached for %ds; it was not stopped. Check it later with 'shell status %s'.",
					run_id, target, agent_run_remote_offline_grace_ms / 1000, run_id))
			}
		case:
			return agent_run_remote_error(request_id, r)
		}

		// Park until the Hub's wake, the poll fallback, a hang-up or the ceiling.
		next_poll := now + i64(agent_run_remote_poll_ms)
		if offline_since > 0 do next_poll = min(next_poll, offline_since + agent_run_remote_offline_grace_ms)
		for {
			if agent_run_peer_gone(peer, have_peer) {
				_ = agent_run_remote_background(rec, target, run_id)
				data := last_data if last_data != "" else agent_run_remote_bare_view(run_id, target)
				return bridge_local_response_data(request_id, agent_run_remote_annotate(data, "disconnected", "Caller disconnected; the run continues in the background."))
			}
			now = agent_run_remote_backend.now_ms()
			if now >= deadline {
				_ = agent_run_remote_background(rec, target, run_id)
				data := last_data if last_data != "" else agent_run_remote_bare_view(run_id, target)
				return bridge_local_response_data(request_id, agent_run_remote_annotate(data, "timed_out", "Still running; the wait ended but the run was not affected. You will be notified when it finishes."))
			}
			if now >= next_poll do break
			step := int(min(next_poll, deadline) - now)
			step = min(step, AGENT_RUN_PEER_CHECK_MS)
			if step < 1 do step = 1
			outcome, _, _, _ := bridge_shell_wait_block(w, step)
			if outcome == .Exited || outcome == .Backgrounded do break // re-read the authoritative status now
		}
	}
}

// agent_run_remote_handle_wake is the Hub's agent_run_wait_wake push: a relayed run of
// one of this bridge's agents ended. Wakes a parked foreground wait (which re-reads the
// status from the target) and records the end in the agent's ledger.
agent_run_remote_handle_wake :: proc(text: string) {
	wake: contracts.Agent_Run_Wait_Wake_Wire
	if json.unmarshal_string(text, &wake, allocator = context.temp_allocator) != nil do return
	if _, valid := agent_run_id_bridge_hex(wake.run_id); !valid do return
	code, has := wake.exit_code.?
	if contracts.agent_run_status_known(wake.status) && wake.status != "running" && wake.agent_instance_id != "" {
		agent_run_remote_note_status(wake.agent_instance_id, wake.run_id, wake.status, code, has)
	}
	bridge_shell_wait_signal_exit(wake.run_id, .Exited, code, has)
}

// ---- caller side: the watchdog ------------------------------------------------------

// agent_run_remote_watchdog runs in the 30s sweep. Idle (no live remote run) it does
// nothing at all. Each live remote run is probed at most every 30s; a target that
// stays unreachable past 2 minutes gets its agent exactly one notice, and a run past
// the ledger's 45-minute expiry leaves the set.
agent_run_remote_watchdog :: proc(now_ms: i64) {
	Due :: struct {
		run_id, agent, target: string,
		started_ms, unreachable_since_ms: i64,
		notified: bool,
	}
	due := make([dynamic]Due, context.temp_allocator)
	expired := make([dynamic]string, context.temp_allocator)
	sync.mutex_lock(&_agent_run_remote_live_mu)
	if len(_agent_run_remote_live) == 0 {
		sync.mutex_unlock(&_agent_run_remote_live_mu)
		return
	}
	for id, e in _agent_run_remote_live {
		if now_ms - e.started_ms > AGENT_RUN_LEDGER_REMOTE_EXPIRE_MS {
			append(&expired, strings.clone(id, context.temp_allocator))
			continue
		}
		if now_ms - e.last_probe_ms < agent_run_remote_watchdog_ms do continue
		append(&due, Due{
			run_id = strings.clone(id, context.temp_allocator), agent = strings.clone(e.agent_instance_id, context.temp_allocator),
			target = strings.clone(e.target_bridge_id, context.temp_allocator), started_ms = e.started_ms,
			unreachable_since_ms = e.unreachable_since_ms, notified = e.notified,
		})
	}
	sync.mutex_unlock(&_agent_run_remote_live_mu)
	for id in expired do agent_run_remote_live_remove(id)

	for d in due {
		rec, rec_ok := agent_run_remote_backend.rec_for(d.agent)
		if !rec_ok do continue // the agent is gone from this bridge; expiry clears it
		r := agent_run_remote_status(rec, d.target, d.run_id, AGENT_RUN_REMOTE_PROBE_TIMEOUT_MS)
		delete(rec.instance_token)
		since := d.unreachable_since_ms
		notified := d.notified
		switch {
		case agent_run_remote_reply_ok(r):
			since = 0
			notified = false
		case agent_run_remote_unreachable(r):
			if since == 0 do since = now_ms
			if !notified && now_ms - since >= agent_run_remote_unreachable_notify_ms {
				notice := fmt.tprintf("Shell run %s on bridge %s is unreachable: that bridge has been offline for over %d minutes. The run may still finish there; check it later with '%s shell status %s'.",
					d.run_id, d.target, agent_run_remote_unreachable_notify_ms / 60_000, agent_runtime.CTL_SHIM_INVOCATION, d.run_id)
				notified = agent_run_backend.notify(d.agent, d.run_id, notice)
			}
		case r.code == "not_found":
			// The target no longer knows the run (its records aged out): stop probing.
			agent_run_remote_note_status(d.agent, d.run_id, "failed", 0, false)
			agent_run_remote_live_remove(d.run_id)
			continue
		}
		sync.mutex_lock(&_agent_run_remote_live_mu)
		if e, found := &_agent_run_remote_live[d.run_id]; found {
			e.last_probe_ms = now_ms
			e.unreachable_since_ms = since
			e.notified = notified
		}
		sync.mutex_unlock(&_agent_run_remote_live_mu)
	}
}

// agent_run_remote_live_get is a test seam.
agent_run_remote_live_get :: proc(run_id: string) -> (Agent_Run_Remote_Live, bool) {
	sync.mutex_lock(&_agent_run_remote_live_mu)
	defer sync.mutex_unlock(&_agent_run_remote_live_mu)
	e, found := _agent_run_remote_live[run_id]
	return e, found
}

// ---- target side: serving relayed commands -----------------------------------------

// agent_run_reply_code maps a local agent.run.* error code to the Error_Code name the
// Hub turns into an HTTP status. The local code travels as the cause.
agent_run_reply_code :: proc(local: string) -> string {
	switch local {
	case "not_found":                          return "not_found"
	case "forbidden", "invalid_vault_key":     return "forbidden"
	case "bad_request", "invalid_cwd":         return "validation_failed"
	case "conflict", AGENT_RUN_STALE_BOOT_CAUSE: return "conflict"
	case "vault_locked":                       return "vault_locked"
	case BRIDGE_SHELL_OUTPUT_RECLAIMED_CODE:   return "gone"
	}
	return "internal_error"
}

agent_run_reply_error :: proc(command_id, local_code, message: string) -> string {
	return agent_run_reply_frame(contracts.Agent_Run_Result_Wire{
		type = contracts.AGENT_RUN_RESULT_FRAME, command_id = command_id, ok = false,
		error = contracts.Agent_Run_Result_Error{code = agent_run_reply_code(local_code), cause = local_code, message = message},
	})
}

// agent_run_reply_frame encodes a result frame (heap, owned by the caller).
agent_run_reply_frame :: proc(frame: contracts.Agent_Run_Result_Wire) -> string {
	out, err := json.marshal(frame)
	if err != nil {
		// Only an unencodable data value gets here; answer with a fixed error.
		fallback, _ := json.marshal(contracts.Agent_Run_Result_Wire{
			type = contracts.AGENT_RUN_RESULT_FRAME, command_id = frame.command_id,
			error = contracts.Agent_Run_Result_Error{code = "internal_error", cause = "internal", message = "could not encode the run's answer"},
		})
		return string(fallback)
	}
	return string(out)
}

// agent_run_reply_owned is agent_run_reply_from_local for an envelope the caller owns
// (the agent_run_rpc_* bodies are heap strings): it is freed here.
agent_run_reply_owned :: proc(command_id, local_envelope: string) -> string {
	defer delete(local_envelope)
	return agent_run_reply_from_local(command_id, local_envelope)
}

// agent_run_reply_from_local turns a local RPC envelope (agent_run_rpc_*) into the
// reply frame the Hub relays: the same data, or the same error with a mapped code.
agent_run_reply_from_local :: proc(command_id, local_envelope: string) -> string {
	envelope: struct {
		ok:    bool,
		data:  json.Value,
		error: struct {
			code, message: string,
		},
	}
	if json.unmarshal_string(local_envelope, &envelope, allocator = context.temp_allocator) != nil {
		return agent_run_reply_error(command_id, "internal", "could not read the run's answer")
	}
	if !envelope.ok do return agent_run_reply_error(command_id, envelope.error.code, envelope.error.message)
	return agent_run_reply_frame(contracts.Agent_Run_Result_Wire{type = contracts.AGENT_RUN_RESULT_FRAME, command_id = command_id, ok = true, data = envelope.data})
}

// agent_run_serve_command answers one relayed agent_run_* command (the reply frame,
// owned by the caller; "" for a frame with no command id, which nobody waits on).
agent_run_serve_command :: proc(text: string) -> string {
	cmd: contracts.Agent_Run_Command
	if json.unmarshal_string(text, &cmd, allocator = context.temp_allocator) != nil || cmd.command_id == "" do return ""
	if _, valid := agent_run_id_bridge_hex(cmd.run_id); !valid do return agent_run_reply_error(cmd.command_id, "bad_request", "invalid run id")
	if strings.trim_space(cmd.agent_instance_id) == "" do return agent_run_reply_error(cmd.command_id, "forbidden", "relayed agent runs need the calling agent")
	if !contracts.agent_run_id_routes_to(cmd.run_id, bridge_config.daemon_id) {
		return agent_run_reply_error(cmd.command_id, "not_found", "that run does not belong to this bridge")
	}

	if cmd.type == contracts.AGENT_RUN_START_COMMAND do return agent_run_serve_start(cmd)

	// Every other op acts on an existing run of THIS agent.
	r, found := agent_run_lookup(cmd.run_id)
	if !found do return agent_run_reply_error(cmd.command_id, "not_found", fmt.tprintf("no agent run with id %s", cmd.run_id))
	owner_ok := r.agent_instance_id == cmd.agent_instance_id
	agent_run_free(r)
	if !owner_ok do return agent_run_reply_error(cmd.command_id, "forbidden", "that run belongs to a different agent instance")

	switch cmd.type {
	case contracts.AGENT_RUN_STATUS_COMMAND:
		return agent_run_reply_owned(cmd.command_id, agent_run_rpc_status("", cmd.run_id))
	case contracts.AGENT_RUN_LOG_COMMAND:
		Log_Params :: struct {
			tail, threshold, offset, limit: int,
			grep: string,
		}
		params, _ := json.marshal(Log_Params{tail = cmd.tail, threshold = cmd.threshold, offset = cmd.offset, limit = cmd.limit, grep = cmd.grep}, allocator = context.temp_allocator)
		return agent_run_reply_owned(cmd.command_id, agent_run_rpc_log("", cmd.run_id, string(params)))
	case contracts.AGENT_RUN_KILL_COMMAND:
		return agent_run_reply_owned(cmd.command_id, agent_run_rpc_kill("", cmd.run_id))
	case contracts.AGENT_RUN_BACKGROUND_COMMAND:
		_ = agent_run_set_notify(cmd.run_id)
		return agent_run_reply_owned(cmd.command_id, agent_run_rpc_status("", cmd.run_id))
	}
	return agent_run_reply_error(cmd.command_id, "bad_request", "unknown agent run command")
}

// agent_run_serve_start authenticates the sealed spec exactly like shell_start does
// (current epoch, binding to this bridge / this run id / kind agent_run / this boot,
// then freshness and nonce) and starts the run as a REMOTE one.
agent_run_serve_start :: proc(cmd: contracts.Agent_Run_Command) -> string {
	plaintext, open_code := agent_run_remote_backend.open_spec(cmd.enc_spec)
	if open_code != "" {
		msg := "unauthorized: vault locked" if open_code == "vault_locked" else "unauthorized: missing or invalid vault enc_spec"
		return agent_run_reply_error(cmd.command_id, open_code, msg)
	}
	spec, parse_ok := bridge_shell_parse_enc_spec(plaintext, context.temp_allocator)
	if !parse_ok do return agent_run_reply_error(cmd.command_id, "invalid_vault_key", "unauthorized: invalid vault encryption")
	boot := bridge_unseal_boot_id()
	// A spec for an earlier process of this bridge is the caller's stale cache, not an
	// attack: say so with its own cause so the caller refreshes the boot id once.
	if spec.boot_id != "" && boot != "" && spec.boot_id != boot && spec.bridge_id == bridge_config.daemon_id && spec.session_id == cmd.run_id {
		return agent_run_reply_error(cmd.command_id, AGENT_RUN_STALE_BOOT_CAUSE, "the run spec was sealed for a previous process of this bridge")
	}
	if bind_err := bridge_enc_spec_check_binding(spec, bridge_config.daemon_id, cmd.run_id, contracts.AGENT_RUN_ENC_SPEC_KIND, boot); bind_err != "" {
		return agent_run_reply_error(cmd.command_id, "invalid_vault_key", bind_err)
	}
	if fresh_err := bridge_enc_spec_check_fresh(spec.timestamp, spec.nonce, bridge_now_unix_ms()); fresh_err != "" {
		return agent_run_reply_error(cmd.command_id, "invalid_vault_key", fresh_err)
	}

	now := bridge_now_unix_ms()
	run_id, _, err := agent_run_start(cmd.agent_instance_id, spec.cmd, spec.cwd, cmd.label, cmd.background, cmd.run_timeout_ms, now, chosen_run_id = cmd.run_id, remote = true)
	if err.code != "" {
		defer delete(err.message)
		return agent_run_reply_error(cmd.command_id, err.code, err.message)
	}
	defer delete(run_id)
	r, ok := agent_run_lookup(run_id)
	if !ok do return agent_run_reply_error(cmd.command_id, "internal", "run vanished after start")
	defer agent_run_free(r)
	return agent_run_reply_owned(cmd.command_id, agent_run_response_data("", agent_run_view(r, now)))
}
