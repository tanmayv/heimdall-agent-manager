package main

import json "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"
import os_random "odin_test:lib/os_random"
import vault "odin_test:lib/vault"

// ── shell verb group ─────────────────────────────────────────────────────────
// Every call goes to the local Bridge with the agent token. Two paths:
//
//   agent runs   run, status, log, list, kill on a run_... id: the Bridge's
//                agent.run.* RPCs (see "agent runs" below). No Hub session row;
//                a local run makes no Hub call at all.
//   sessions     serve, start, set-port, show, signal, restart, capture, and
//                log/kill/list on server and terminal sessions (sh_...): the Hub
//                session API through agent.rest.request (kind=server carries the
//                preview_url).
//
//   run    one-shot command, agent-only, FOREGROUND by default. Backgrounding is
//          explicit (--bg); there is no duration at which it happens by itself.
//   serve  long-running process with an OPTIONAL exposable port.
//
// `start` remains the general form for anyone who wants to name the kind
// themselves.

ctl_agentmode_shell :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	switch verb {
	case "start":
		ctl_shell_start(endpoint, token, tokens, args)
	case "run":
		ctl_shell_run(endpoint, token, tokens, args)
	case "status":
		ctl_shell_status(endpoint, token, tokens, args)
	case "serve":
		ctl_shell_serve(endpoint, token, tokens, args)
	case "kill":
		ctl_shell_kill(endpoint, token, tokens, args)
	case "signal":
		ctl_shell_signal(endpoint, token, tokens, args)
	case "restart":
		ctl_shell_restart(endpoint, token, tokens, args)
	case "set-port":
		ctl_shell_set_port(endpoint, token, tokens, args)
	case "show":
		ctl_shell_show(endpoint, token, tokens, args)
	case "list":
		ctl_shell_list(endpoint, token, tokens, args)
	case "log":
		ctl_shell_log(endpoint, token, tokens, args)
	case "capture":
		ctl_shell_capture(endpoint, token, tokens, args)
	case "", "--help", "-h", "help":
		print_help_shell()
	case:
		print_help_shell()
	}
}

// ctl_shell_rest calls a REST endpoint via the Bridge agent.rest.request RPC.
ctl_shell_rest :: proc(endpoint, token: string, req: Ctl_Request) {
	ctl_agent_rest(endpoint, token, req)
}

ctl_shell_preview_url_from_response :: proc(response: string) -> string {
	parsed, err := json.parse(transmute([]byte)response)
	if err != nil do return ""
	defer json.destroy_value(parsed)
	node, ok := parsed.(json.Object)
	if !ok do return ""
	for _ in 0 ..< 4 {
		if session, got := node["session"].(json.Object); got {
			if value, present := session["preview_url"].(json.String); present do return strings.clone(string(value))
		}
		if value, present := node["preview_url"].(json.String); present do return strings.clone(string(value))
		inner, got := node["data"].(json.Object)
		if !got do break
		node = inner
	}
	return ""
}

ctl_shell_rest_with_preview :: proc(endpoint, token: string, req: Ctl_Request) {
	response, ok := ctl_agent_rest_local(endpoint, token, req)
	if !ok {
		fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`)
		return
	}
	fmt.println(response)
	preview_url := ctl_shell_preview_url_from_response(response)
	defer if preview_url != "" do delete(preview_url)
	if preview_url != "" do fmt.println("Preview:", preview_url)
}

// ctl_shell_bridge_boot_id returns the target bridge's current unseal boot id, read
// from the hub (GET /api/v1/bridges/<id>/public-key). An enc_spec is bound to it, so
// an unknown boot id aborts. Test builds take --bridge-boot-id instead of the network.
ctl_shell_bridge_boot_id :: proc(endpoint, token, bridge_id: string, args: []string) -> string {
	when ODIN_TEST {
		if has_flag(args, "--bridge-boot-id") do return option_value(args, "--bridge-boot-id", "")
	}
	response, ok := ctl_agent_rest_local(endpoint, token, {method = .GET, path = ctl_api("bridges", bridge_id, "public-key")})
	if !ok do return ""
	defer delete(response)
	return ctl_boot_id_from_response(response)
}

// ctl_boot_id_from_response reads the boot id of a public-key answer, "" when it has none. Temp.
ctl_boot_id_from_response :: proc(response: string) -> string {
	// The local reply wraps the hub's answer: {"data":{"data":{...,"unseal_boot_id"}}}.
	// One or both envelope levels may be absent.
	Boot_Id :: struct {
		unseal_boot_id: string,
	}
	envelope: struct {
		unseal_boot_id: string,
		data:           struct {
			unseal_boot_id: string,
			data:           Boot_Id,
		},
	}
	if !vault.wire_decode(response, &envelope) do return ""
	boot := envelope.data.data.unseal_boot_id
	if boot == "" do boot = envelope.data.unseal_boot_id
	if boot == "" do boot = envelope.unseal_boot_id
	return strings.clone(boot, context.temp_allocator)
}

// Ctl_Shell_Enc_Spec is the sealed shell start spec (the bridge decodes it into
// Bridge_Shell_Enc_Spec_Wire): cmd/cwd bound to bridge, session, kind and boot id.
Ctl_Shell_Enc_Spec :: struct {
	cmd:        string,
	cwd:        string,
	timestamp:  i64,
	nonce:      string,
	bridge_id:  string,
	session_id: string,
	kind:       string,
	boot_id:    string,
}

ctl_shell_boot_id_valid :: proc(boot_id: string) -> bool {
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

// ctl_shell_attach_enc_spec appends a client-chosen session_id and the enc_spec that
// authorizes exactly that start: the sealed spec binds cmd/cwd to the bridge id, the
// session id, the kind and the bridge's current boot id (finding N1). There is no
// plaintext shell start: without a keyring, randomness or the boot id this exits.
ctl_shell_attach_enc_spec :: proc(endpoint, token, bridge_id, kind: string, args: []string, cmd_str, cwd_str: string, body: ^Ctl_Shell_Create_Body) {
	keyring := ctl_vault_keyring_for_write(args)
	boot_id := ctl_shell_bridge_boot_id(endpoint, token, bridge_id, args)
	if !ctl_shell_boot_id_valid(boot_id) {
		fmt.println(`{"ok":false,"message":"the bridge has not announced a boot id; refusing to build enc_spec"}`)
		os.exit(1)
	}
	random_bytes: [32]byte
	if !os_random.fill(random_bytes[:]) {
		fmt.println(`{"ok":false,"message":"system randomness unavailable; refusing to build enc_spec"}`)
		os.exit(1)
	}
	nonce_hex := vault.hex_encode_lower(random_bytes[:16], context.temp_allocator)
	session_id := strings.concatenate({"sh_", vault.hex_encode_lower(random_bytes[16:], context.temp_allocator)}, context.temp_allocator)
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	spec_json, spec_ok := vault.wire_encode(Ctl_Shell_Enc_Spec{
		cmd = cmd_str, cwd = cwd_str, timestamp = now_ms, nonce = nonce_hex,
		bridge_id = bridge_id, session_id = session_id, kind = kind, boot_id = boot_id,
	}, context.temp_allocator)
	if !spec_ok {
		fmt.println(`{"ok":false,"message":"could not encode enc_spec"}`)
		os.exit(1)
	}
	body.session_id = session_id
	// The bridge rejects enc_spec under any epoch but its current one (command
	// epoch floor); ctl_seal_or_exit always seals under the current epoch.
	body.enc_spec = ctl_seal_or_exit(spec_json, keyring)
}

// Ctl_Shell_Create_Body: POST /api/v1/bridges/<bridge>/shells for every kind.
// cmd and cwd never appear here: they travel only inside the sealed enc_spec.
Ctl_Shell_Create_Body :: struct {
	kind:              string     `json:"kind"`,
	label:             string     `json:"label,omitempty"`,
	server_port:       Maybe(u64) `json:"server_port,omitempty"`,
	project_id:        string     `json:"project_id,omitempty"`,
	chain_id:          string     `json:"chain_id,omitempty"`,
	agent_instance_id: string     `json:"agent_instance_id,omitempty"`,
	session_id:        string     `json:"session_id,omitempty"`,
	enc_spec:          string     `json:"enc_spec,omitempty"`,
}

// ctl_shell_port_value converts a ctl_shell_uint_flag result ("" = absent).
ctl_shell_port_value :: proc(digits: string) -> Maybe(u64) {
	if digits == "" do return nil
	v, ok := strconv.parse_u64(digits)
	if !ok do return nil
	return v
}

// start — POST /api/v1/bridges/{bridge_id}/shells
// Flags: --kind, --cmd, --cwd, --label, --port, --project, --chain, --agent
// Prints: {session_id, status, pid}
ctl_shell_start :: proc(endpoint, token: string, tokens, args: []string) {
	bridge_id := option_value(args, "--bridge", "")
	if bridge_id == "" {
		fmt.println(`{"ok":false,"message":"shell start requires --bridge <bridge_id>"}`)
		return
	}
	// Defaults to `shell`, the kind a person starting a session from the CLI means.
	// A one-shot command is `shell run` (an agent_run), never a session kind.
	kind := option_value(args, "--kind", "shell")
	// cmd and cwd go only inside the sealed enc_spec (never in clear to the hub).
	cmd_val := option_value(args, "--cmd", "")
	cwd_val := option_value(args, "--cwd", "")
	body := Ctl_Shell_Create_Body{
		kind              = kind,
		label             = option_value(args, "--label", ""),
		server_port       = ctl_shell_port_value(ctl_shell_uint_flag(args, "--port", "")),
		project_id        = option_value(args, "--project", ""),
		chain_id          = option_value(args, "--chain", ""),
		agent_instance_id = option_value(args, "--agent", ""),
	}
	ctl_shell_attach_enc_spec(endpoint, token, bridge_id, kind, args, cmd_val, cwd_val, &body)
	ctl_shell_rest_with_preview(endpoint, token, {method = .POST, path = ctl_api("bridges", bridge_id, "shells"), body = httpc.json_body(body)})
}

// ---- agent context resolution (serve) ----------------------------------------

// Ctl_Shell_Context is the identity `serve` needs to fill a session's scope
// columns: which bridge to create on and which chain a server belongs to. (`run`
// needs none of it: the bridge takes the agent
// instance from the agent token, and a run makes no Hub row to scope.)
Ctl_Shell_Context :: struct {
	bridge_id:         string,
	agent_instance_id: string,
	chain_id:          string,
	project_id:        string,
}

// ctl_shell_context fetches the calling agent's own context from the hub
// (agent.context.get), so `shell serve` is a single-flag command
// rather than asking the agent to restate identity it already has.
//
// This is ONE extra round trip, and it buys the property that matters most here:
// the scope columns cannot be got wrong. A server with no chain_id is invisible
// to its own chain summary, a silent failure at the far end of the system, days
// later, not an error at the call. Deriving it from the agent's identity makes
// that unrepresentable.
//
// Every field is still overridable by an explicit flag (see the callers); this is
// the default, not a lock.
ctl_shell_context :: proc(endpoint, token: string) -> (Ctl_Shell_Context, bool) {
	response, ok := ctl_agent_local_call(endpoint, token, "agent.context.get", "{}")
	if !ok do return {}, false

	parsed, jerr := json.parse(transmute([]byte)response)
	if jerr != nil do return {}, false
	defer json.destroy_value(parsed)

	// The local endpoint wraps every hub reply as {v,id,ok,data:{data:{...}}}; the
	// context object is at whichever depth carries agent_instance_id, so descend
	// through the envelope rather than hard-coding a path that a future envelope
	// change would silently break.
	obj, is_obj := parsed.(json.Object)
	if !is_obj do return {}, false
	node := obj
	for _ in 0 ..< 4 {
		if _, has := node["agent_instance_id"]; has do break
		inner, got := node["data"].(json.Object)
		if !got do break
		node = inner
	}

	read :: proc(o: json.Object, key: string) -> string {
		if v, ok := o[key].(json.String); ok do return string(v)
		return ""
	}
	ctx := Ctl_Shell_Context{
		bridge_id         = strings.clone(read(node, "bridge_id")),
		agent_instance_id = strings.clone(read(node, "agent_instance_id")),
		chain_id          = strings.clone(read(node, "chain_id")),
		project_id        = strings.clone(read(node, "project_id")),
	}
	return ctx, ctx.agent_instance_id != ""
}

// ---- agent runs: agent.run.* local RPCs -------------------------------------
//
// run, status, log, list and kill on an agent run go to the LOCAL Bridge's
// agent.run.* RPCs (src/bridge/agent_run.odin). The Bridge decides where the run
// lives: a run on this bridge is served entirely locally (no Hub call), and a run
// on another bridge goes through the Hub's stateless relay
// (src/bridge/agent_run_remote.odin). The CLI never needs to know which.
//
// Run ids are self-routing, run_<bridge_hex16>_<rand12>: status/log/kill take the
// id alone, with no --bridge, because the id names the bridge that owns the run.
// Any other id (sh_..., a server or terminal session) keeps the Hub session path,
// so `serve`, `set-port` and scripts/dev-preview* are unaffected.

// ctl_shell_is_run_id: the id names a Bridge-owned agent run (routes to agent.run.*).
ctl_shell_is_run_id :: proc(id: string) -> bool {
	return strings.has_prefix(id, "run_")
}

// agent.run.start params. cmd and cwd go only to the LOCAL bridge over its socket;
// for a cross-bridge run that bridge seals them before anything reaches the Hub.
Ctl_Shell_Run_Start_Params :: struct {
	cmd:        string `json:"cmd"`,
	cwd:        string `json:"cwd,omitempty"`,
	label:      string `json:"label,omitempty"`,
	bridge_id:  string `json:"bridge_id,omitempty"`,
	background: Maybe(bool) `json:"background,omitempty"`,
}

Ctl_Shell_Run_Id_Params :: struct {
	run_id: string `json:"run_id"`,
}

// Optional numbers are Maybe: encoding/json's omitempty drops a nil Maybe or an
// empty string, never a zero int or a false bool.
Ctl_Shell_Run_Log_Params :: struct {
	run_id: string     `json:"run_id"`,
	tail:   Maybe(int) `json:"tail,omitempty"`,
	offset: Maybe(int) `json:"offset,omitempty"`,
	limit:  Maybe(int) `json:"limit,omitempty"`,
	grep:   string     `json:"grep,omitempty"`,
}

Ctl_Shell_Run_List_Params :: struct {
	limit: Maybe(int) `json:"limit,omitempty"`,
}

// ctl_shell_params marshals RPC params (temp allocator). Every params struct here is
// plain strings, ints and bools, so encoding cannot fail.
ctl_shell_params :: proc(value: $T) -> string {
	data, err := json.marshal(value, allocator = context.temp_allocator)
	if err != nil do return "{}"
	return string(data)
}

// ctl_shell_int_flag: a non-negative integer flag, nil when absent, zero or not a number.
ctl_shell_int_flag :: proc(args: []string, name: string) -> Maybe(int) {
	v, ok := strconv.parse_int(ctl_shell_uint_flag(args, name, ""))
	if !ok || v <= 0 do return nil
	return v
}

// ctl_shell_run_start_params builds agent.run.start from the run flags; "" = the
// command is missing.
ctl_shell_run_start_params :: proc(args: []string) -> string {
	cmd := option_value(args, "--cmd", "")
	if strings.trim_space(cmd) == "" do return ""
	return ctl_shell_params(Ctl_Shell_Run_Start_Params{
		cmd        = cmd,
		cwd        = option_value(args, "--cwd", ""),
		label      = option_value(args, "--label", ""),
		bridge_id  = strings.trim_space(option_value(args, "--bridge", "")),
		background = true if has_flag(args, "--bg") else nil,
	})
}

ctl_shell_run_log_params :: proc(run_id: string, args: []string) -> string {
	return ctl_shell_params(Ctl_Shell_Run_Log_Params{
		run_id = run_id,
		tail   = ctl_shell_int_flag(args, "--tail"),
		offset = ctl_shell_int_flag(args, "--offset"),
		limit  = ctl_shell_int_flag(args, "--limit"),
		grep   = option_value(args, "--grep", ""),
	})
}

// ctl_shell_run_id_from_response reads the run id of an agent.run.start reply: the
// local reply is {v,id,ok,data:{run_id,...}}; a relayed one may nest one more data.
ctl_shell_run_id_from_response :: proc(response: string) -> string {
	envelope: struct {
		run_id: string,
		data:   struct {
			run_id: string,
			data:   struct {
				run_id: string,
			},
		},
	}
	if json.unmarshal_string(response, &envelope, allocator = context.temp_allocator) != nil do return ""
	id := envelope.data.run_id
	if id == "" do id = envelope.data.data.run_id
	if id == "" do id = envelope.run_id
	return id
}

// run — agent.run.start, then (foreground) agent.run.wait.
// Flags: --cmd (required), --cwd, --label, --bg, --bridge
//
// FOREGROUND BY DEFAULT: the call blocks until the command finishes and prints its
// output inline, and NO notification is sent: you are holding the answer. There is
// no elapsed time at which this turns into something else.
//
// --bg returns at once with the run id; a durable notice arrives when it finishes.
//
// --bridge <id> runs it on another of your bridges. Omitted (or naming this bridge)
// the run is local and costs the Hub nothing. The agent instance is taken from the
// agent token by the bridge, so no context lookup is needed here.
//
// The wait is a LOCAL call with no receive timeout (a run may take 30 minutes). If
// this command is interrupted, the bridge sees the waiter go and flips the run to
// notify on exit: it keeps running and its end arrives as a notice, as for --bg.
ctl_shell_run :: proc(endpoint, token: string, tokens, args: []string) {
	params := ctl_shell_run_start_params(args)
	if params == "" {
		fmt.println(`{"ok":false,"message":"shell run requires --cmd '<command>'"}`)
		return
	}
	response, ok := ctl_agent_local_call(endpoint, token, "agent.run.start", params)
	if !ok {
		fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`)
		os.exit(1)
	}
	// --bg: the run id IS the answer.
	if has_flag(args, "--bg") {
		fmt.println(response)
		return
	}
	run_id := ctl_shell_run_id_from_response(response)
	if run_id == "" {
		// The start failed, or answered a shape we do not recognise. Print it verbatim
		// rather than replacing a real error with a wait we cannot perform.
		fmt.println(response)
		return
	}
	ctl_agent_call(endpoint, token, "agent.run.wait", ctl_shell_params(Ctl_Shell_Run_Id_Params{run_id = run_id}))
}

// status — agent.run.status <run_id>: status, pid, elapsed_ms / execution_time_ms,
// exit_code and output_size_bytes, without reading the output. A session id (not a
// run) is answered by `shell show`.
ctl_shell_status :: proc(endpoint, token: string, tokens, args: []string) {
	id := pos(tokens, 1)
	if id == "" {
		fmt.println(`{"ok":false,"message":"shell status requires <run_id>"}`)
		return
	}
	if !ctl_shell_is_run_id(id) {
		ctl_shell_show(endpoint, token, tokens, args)
		return
	}
	ctl_agent_call(endpoint, token, "agent.run.status", ctl_shell_params(Ctl_Shell_Run_Id_Params{run_id = id}))
}

// serve — POST /api/v1/bridges/{bridge_id}/shells with kind=server
// Flags: --cmd (required), --port, --cwd, --label, --bridge, --chain
//
// A server is long-running and is NOT subject to the 30-minute cap that bounds a
// run. It returns as soon as it has started; there is nothing to wait for.
//
// --port is OPTIONAL. A server with no port is perfectly valid and simply exposes
// nothing — the port is what makes it reachable through the existing
// preview/tunnel path, not what makes it a server.
//
// Agent OR user started, unlike run. A server is chain-scoped, so it is listed in
// its chain's summary whoever started it.
ctl_shell_serve :: proc(endpoint, token: string, tokens, args: []string) {
	cmd := option_value(args, "--cmd", "")
	if strings.trim_space(cmd) == "" {
		fmt.println(`{"ok":false,"message":"shell serve requires --cmd '<command>'"}`)
		return
	}

	ctx, _ := ctl_shell_context(endpoint, token)
	bridge_id := option_value(args, "--bridge", ctx.bridge_id)
	if bridge_id == "" {
		fmt.println(`{"ok":false,"message":"shell serve could not resolve your bridge; pass --bridge <bridge_id>"}`)
		return
	}
	chain_id := option_value(args, "--chain", ctx.chain_id)
	if chain_id == "" {
		fmt.println(`{"ok":false,"message":"shell serve requires a task chain; pass --chain <chain_id>"}`)
		return
	}

	// cmd and cwd go only inside the sealed enc_spec (never in clear to the hub).
	// chain_id + bridge_id are a server's SCOPE KEY: the chain summary lists every
	// server started for that chain, whoever started it.
	body := Ctl_Shell_Create_Body{kind = "server", chain_id = chain_id}
	body.project_id = option_value(args, "--project", ctx.project_id)
	// agent_instance_id is deliberately NOT sent: a server is chain-scoped, and the
	// hub refuses one that names an agent instance.
	cwd_val := option_value(args, "--cwd", "")
	body.label = option_value(args, "--label", "")
	body.server_port = ctl_shell_port_value(ctl_shell_uint_flag(args, "--port", ""))
	ctl_shell_attach_enc_spec(endpoint, token, bridge_id, "server", args, cmd, cwd_val, &body)

	ctl_shell_rest_with_preview(endpoint, token, {method = .POST, path = ctl_api("bridges", bridge_id, "shells"), body = httpc.json_body(body)})
}

// kill — a run id: agent.run.kill (SIGTERM, then SIGKILL after a grace period),
// on whichever bridge owns it. A session id: DELETE /api/v1/shells/{session_id}.
// For a session the reply's outcome is "delivered" (the bridge has the kill) or
// "queued" (bridge offline; the intent is durable and applies on reconnect,
// answered as HTTP 202). Both are successes, and they are deliberately
// distinguishable: a queued kill that printed the same thing as a delivered one
// would tell you the shell is dead while it is still running (REQ-SHELL-3).
ctl_shell_kill :: proc(endpoint, token: string, tokens, args: []string) {
	sid := pos(tokens, 1)
	if sid == "" {
		fmt.println(`{"ok":false,"message":"shell kill requires <run_id|session_id>"}`)
		return
	}
	if ctl_shell_is_run_id(sid) {
		ctl_agent_call(endpoint, token, "agent.run.kill", ctl_shell_params(Ctl_Shell_Run_Id_Params{run_id = sid}))
		return
	}
	ctl_shell_rest(endpoint, token, {method = .DELETE, path = ctl_api("shells", sid)})
}

// signal — POST /api/v1/shells/{session_id}/signal
// Flags: --signal <int>
ctl_shell_signal :: proc(endpoint, token: string, tokens, args: []string) {
	sid := pos(tokens, 1)
	sig := ctl_shell_uint_flag(args, "--signal", "")
	if sid == "" || sig == "" {
		fmt.println(`{"ok":false,"message":"shell signal requires <session_id> --signal <int>"}`)
		return
	}
	Signal_Body :: struct {
		signal: u64 `json:"signal"`,
	}
	sig_value, _ := strconv.parse_u64(sig)
	ctl_shell_rest(endpoint, token, {method = .POST, path = ctl_api("shells", sid, "signal"), body = httpc.json_body(Signal_Body{signal = sig_value})})
}

// restart — POST /api/v1/shells/{session_id}/restart
// Prints: {session_id, pid, status}
ctl_shell_restart :: proc(endpoint, token: string, tokens, args: []string) {
	sid := pos(tokens, 1)
	if sid == "" {
		fmt.println(`{"ok":false,"message":"shell restart requires <session_id>"}`)
		return
	}
	ctl_shell_rest(endpoint, token, {method = .POST, path = ctl_api("shells", sid, "restart"), body = ctl_empty_object_body()})
}

// set-port — POST /api/v1/shells/{session_id}/port
// Flags: --port <n> | --clear
// Declares the port of a session that is ALREADY running, for the common case of
// opening a terminal and only then starting a server in it. Prints the updated
// session.
//
// --clear and --port 0 are the same request. 0 is the value the session record
// already uses for "no port", so it has to work; --clear is the spelling a
// reader finds without knowing that.
ctl_shell_set_port :: proc(endpoint, token: string, tokens, args: []string) {
	sid := pos(tokens, 1)
	if sid == "" {
		fmt.println(`{"ok":false,"message":"shell set-port requires <session_id> --port <n> (or --clear)"}`)
		return
	}

	// option_value rather than ctl_shell_uint_flag: that helper folds an invalid
	// value into its fallback, which would make a typo indistinguishable from an
	// omitted flag — and here the difference decides whether we clear the port.
	raw := strings.trim_space(option_value(args, "--port", ""))
	clearing := has_flag(args, "--clear")

	if clearing && raw != "" && raw != "0" {
		fmt.println(`{"ok":false,"message":"shell set-port: --clear and --port <n> conflict; pass one"}`)
		return
	}
	if !clearing && raw == "" {
		fmt.println(`{"ok":false,"message":"shell set-port requires --port <n> (1-65535) or --clear"}`)
		return
	}

	port := "0"
	if !clearing {
		for ch in raw {
			if ch < '0' || ch > '9' {
				fmt.println(`{"ok":false,"message":"shell set-port: --port must be a number between 1 and 65535, or use --clear"}`)
				return
			}
		}
		port = raw
	}

	Port_Body :: struct {
		server_port: u64    `json:"server_port"`,
		sealed_op:   string `json:"sealed_op"`,
	}
	port_value, _ := strconv.parse_u64(port)
	// The bridge takes the port only from a seal made with this bridge's vault key,
	// bound to the session's bridge and boot, exactly as `shell serve` seals its spec.
	bridge_id := option_value(args, "--bridge", "")
	if bridge_id == "" {
		shown, shown_ok := ctl_agent_rest_local(endpoint, token, {method = .GET, path = ctl_api("shells", sid)})
		if shown_ok {
			bridge_id = ctl_shell_bridge_id_from_response(shown)
			delete(shown)
		}
	}
	if bridge_id == "" {
		fmt.println(`{"ok":false,"message":"shell set-port could not resolve the session's bridge; pass --bridge <bridge_id>"}`)
		return
	}
	sealed := ctl_shell_seal_set_port(endpoint, token, bridge_id, sid, port_value, args)
	ctl_shell_rest_with_preview(endpoint, token, {method = .POST, path = ctl_api("shells", sid, "port"), body = httpc.json_body(Port_Body{server_port = port_value, sealed_op = sealed})})
}

// Ctl_Set_Port_Seal is the sealed shell_set_port document the bridge opens
// (bridge_sealed_op_open): exactly these seven members.
Ctl_Set_Port_Seal :: struct {
	bridge_id:  string,
	session_id: string,
	kind:       string,
	boot_id:    string,
	nonce:      string,
	timestamp:  i64,
	params:     struct {
		server_port: u64,
	},
}

// ctl_shell_seal_set_port seals {server_port} for session_id on bridge_id, or exits.
ctl_shell_seal_set_port :: proc(endpoint, token, bridge_id, session_id: string, port: u64, args: []string) -> string {
	keyring := ctl_vault_keyring_for_write(args)
	boot_id := ctl_shell_bridge_boot_id(endpoint, token, bridge_id, args)
	if !ctl_shell_boot_id_valid(boot_id) {
		fmt.println(`{"ok":false,"message":"the bridge has not announced a boot id; refusing to seal set-port"}`)
		os.exit(1)
	}
	random_bytes: [16]byte
	if !os_random.fill(random_bytes[:]) {
		fmt.println(`{"ok":false,"message":"system randomness unavailable; refusing to seal set-port"}`)
		os.exit(1)
	}
	doc := Ctl_Set_Port_Seal{
		bridge_id = bridge_id, session_id = session_id, kind = "shell_set_port", boot_id = boot_id,
		nonce = vault.hex_encode_lower(random_bytes[:], context.temp_allocator),
		timestamp = time.to_unix_nanoseconds(time.now()) / 1_000_000,
	}
	doc.params.server_port = port
	doc_json, ok := vault.wire_encode(doc, context.temp_allocator)
	if !ok {
		fmt.println(`{"ok":false,"message":"could not encode the set-port seal"}`)
		os.exit(1)
	}
	return ctl_seal_or_exit(doc_json, keyring)
}

// ctl_shell_bridge_id_from_response reads session.bridge_id from a shell show
// answer, through one or two envelope levels. Temp.
ctl_shell_bridge_id_from_response :: proc(response: string) -> string {
	Session :: struct {
		session: struct {
			bridge_id: string,
		},
	}
	envelope: struct {
		session: struct {
			bridge_id: string,
		},
		data: struct {
			session: struct {
				bridge_id: string,
			},
			data: Session,
		},
	}
	if !vault.wire_decode(response, &envelope) do return ""
	id := envelope.data.data.session.bridge_id
	if id == "" do id = envelope.data.session.bridge_id
	if id == "" do id = envelope.session.bridge_id
	return strings.clone(id, context.temp_allocator)
}

// show — GET /api/v1/shells/{session_id}
ctl_shell_show :: proc(endpoint, token: string, tokens, args: []string) {
	sid := pos(tokens, 1)
	if sid == "" {
		fmt.println(`{"ok":false,"message":"shell show requires <session_id>"}`)
		return
	}
	ctl_shell_rest_with_preview(endpoint, token, {method = .GET, path = ctl_api("shells", sid)})
}

// list — with no session filter: agent.run.list, the runs YOUR agent instance
// started, on any bridge, newest first, read from this bridge's run ledger (it
// works while a target bridge is offline and survives your restarts). Flags: --limit.
//
// With --sessions or any session filter (--bridge, --project, --chain, --status,
// --cursor): GET /api/v1/shells, the server and terminal sessions you own (the
// path scripts/dev-preview* use to find their server). Filters are AND-ed.
ctl_shell_list_wants_sessions :: proc(args: []string) -> bool {
	if has_flag(args, "--sessions") do return true
	for name in ([?]string{"--bridge", "--project", "--chain", "--status", "--cursor"}) {
		if option_value(args, name, "") != "" do return true
	}
	return false
}

ctl_shell_list :: proc(endpoint, token: string, tokens, args: []string) {
	if !ctl_shell_list_wants_sessions(args) {
		ctl_agent_call(endpoint, token, "agent.run.list", ctl_shell_params(Ctl_Shell_Run_List_Params{limit = ctl_shell_int_flag(args, "--limit")}))
		return
	}
	query := ctl_query_make()
	ctl_query_add(&query, "bridge_id", option_value(args, "--bridge", ""))
	ctl_query_add(&query, "project_id", option_value(args, "--project", ""))
	ctl_query_add(&query, "chain_id", option_value(args, "--chain", ""))
	ctl_query_add(&query, "status", option_value(args, "--status", ""))
	ctl_query_add(&query, "limit", ctl_shell_uint_flag(args, "--limit", ""))
	ctl_query_add(&query, "cursor", option_value(args, "--cursor", ""))
	ctl_shell_rest(endpoint, token, {method = .GET, path = ctl_api("shells"), query = query[:]})
}

// log — a run id: agent.run.log on whichever bridge owns it. --tail N (default 100)
// reads the last N lines; --offset/--limit/--grep page from the head. Neither reads
// the whole file into memory. Output is kept 5 days on the run's bridge.
// A session id: GET /api/v1/shells/{session_id}/log?offset=&limit=&grep=
// ({lines, truncated, total_lines}; no --tail).
ctl_shell_log :: proc(endpoint, token: string, tokens, args: []string) {
	sid := pos(tokens, 1)
	if sid == "" {
		fmt.println(`{"ok":false,"message":"shell log requires <run_id|session_id>"}`)
		return
	}
	if ctl_shell_is_run_id(sid) {
		ctl_agent_call(endpoint, token, "agent.run.log", ctl_shell_run_log_params(sid, args))
		return
	}
	if option_value(args, "--tail", "") != "" {
		fmt.println(`{"ok":false,"message":"shell log --tail applies to a run id (run_...); page a session log with --offset/--limit"}`)
		return
	}
	query := ctl_query_make()
	ctl_query_add(&query, "offset", ctl_shell_uint_flag(args, "--offset", ""))
	ctl_query_add(&query, "limit", ctl_shell_uint_flag(args, "--limit", ""))
	ctl_query_add(&query, "grep", option_value(args, "--grep", ""))
	ctl_shell_rest(endpoint, token, {method = .GET, path = ctl_api("shells", sid, "log"), query = query[:]})
}

// capture — GET /api/v1/shells/{session_id}/capture
// Prints current screen/terminal content snapshot.
ctl_shell_capture :: proc(endpoint, token: string, tokens, args: []string) {
	sid := pos(tokens, 1)
	if sid == "" {
		fmt.println(`{"ok":false,"message":"shell capture requires <session_id>"}`)
		return
	}
	// The bridge seals the screen (a v2 content envelope); decrypt it locally.
	params := ctl_agent_rest_params_or_exit({method = .GET, path = ctl_api("shells", sid, "capture")})
	ctl_agent_call_and_decrypt(endpoint, token, "agent.rest.request", params, args)
}

// CTL_SHELL_HELP is print_help_shell's text, one entry per line (tests read it).
CTL_SHELL_HELP := [?]string{
	"ham-ctl shell — run commands and manage sessions on your bridges",
	"",
	"THE KINDS",
	"  run     a one-shot command with captured output. AGENT ONLY.",
	"          FOREGROUND by default; backgrounding is explicit (--bg).",
	"          Owned by the bridge that executes it: no Hub session row, and a run",
	"          on your own bridge makes no Hub call at all.",
	"  server  a long-running process with output and an OPTIONAL port (serve).",
	"          Started by an agent or a user; a Hub session with a preview_url.",
	"  shell   an interactive terminal. USER ONLY. No output capture.",
	"",
	"AGENT RUNS",
	"  run   --cmd '<command>' [--cwd <dir>] [--label <lbl>] [--bg] [--bridge <id>]",
	"        Run a command and WAIT for it, printing its output inline",
	"        ({run_id, status, exit_code, output, truncated}; more than 200 lines",
	"        -> the last 100, truncated=true). No notification is sent: you are",
	"        holding the result already. A run is never moved to the background",
	"        on its own, however long it takes. Capped at 30 minutes.",
	"        --bg returns at once with {run_id, status: running}; a durable notice",
	"        arrives when it finishes.",
	"        --bridge <id> runs it on another of your bridges, relayed through the",
	"        Hub (nothing stored there). Omitted, the run is on your own bridge.",
	"        Interrupting the command does NOT stop the run: the bridge sees the",
	"        waiter go, the run keeps going and its end arrives as a notice, as for",
	"        --bg. Reach it with `shell status|log|kill <run_id>`.",
	"        Without --cwd the command runs in the bridge service's directory",
	"        (usually $HOME), not your project; a --cwd that does not exist is refused.",
	"  status <run_id>",
	"        {status, pid, elapsed_ms (live) or execution_time_ms, exit_code,",
	"        output_state, output_size_bytes} without reading the output.",
	"        Status: running | exited | killed | timed_out | failed |",
	"        failed_bridge_restart (the bridge restarted and nobody saw the end).",
	"  log   <run_id> [--tail N] | [--offset N] [--limit N] [--grep <pattern>]",
	"        --tail N: the last N lines (default 100). --offset/--limit/--grep page",
	"        from the head instead. Output is kept 5 days on the run's bridge;",
	"        after that the answer is output_reclaimed.",
	"  kill  <run_id>",
	"        SIGTERM, then SIGKILL after a grace period. A finished run answers",
	"        already_terminal.",
	"  list  [--limit N]",
	"        The runs YOUR agent instance started, on every bridge, newest first:",
	"        {runs: [{run_id, target_bridge_id, cmd_preview, cwd, mode, last_status,",
	"        exit_code}]}. Read from your own bridge's ledger, so it works while a",
	"        target bridge is offline and after you restart. Entries are kept 5 days",
	"        (at most 256); a remote run with no word for 45 minutes shows",
	"        unreachable_expired.",
	"  A run_<bridge>_<rand> id names the bridge that owns it, so status, log and",
	"  kill never take --bridge.",
	"",
	"  RECOVERY (bg, interrupted, or you were restarted)",
	"        Each finished bg or interrupted run sends ONE notice (shell_run) to you,",
	"        written to disk first and re-sent until delivered. For a run on another",
	"        bridge the Hub routes it durably to YOUR bridge and retries while that",
	"        bridge is offline; if your user stopped you it is not used to start",
	"        you, it waits. On a notice, or after a restart, recover with:",
	"          ham-ctl shell list                # what you started and how it ended",
	"          ham-ctl shell status <run_id>     # current state from the run's bridge",
	"          ham-ctl shell log <run_id> --tail 100",
	"        A target bridge that restarted mid-run reports failed_bridge_restart;",
	"        its partial output is still readable with `shell log`.",
	"",
	"SESSIONS (servers and terminals; ids sh_...)",
	"  serve --cmd '<command>' [--port <n>] [--cwd <dir>] [--label <lbl>] [--bridge <id>] [--chain <id>]",
	"        Start a long-running process. Returns as soon as it is up.",
	"        NOT subject to the 30-minute cap that bounds a run.",
	"        --port is OPTIONAL: with one, the server is reachable through the",
	"        preview/tunnel path below; without one it simply exposes nothing.",
	"        Two live sessions cannot hold the same port on one bridge: the",
	"        second is refused, naming the session that holds it.",
	"        --bridge defaults to your own bridge; --chain to your chain.",
	"  set-port <session_id> --port <n> | --clear [--bridge <bridge_id>]",
	"        Declare (or clear) the port of a session that is ALREADY running,",
	"        for when you open a terminal and only then start a server in it.",
	"        Takes effect immediately, on both access paths, with no restart.",
	"        --port 0 and --clear are the same request. Refused on a session",
	"        that has exited, and on a session you do not own.",
	"        Prints the updated session.",
	"  start --bridge <id> [--kind shell|server|run]   Launch a new session.",
	"        Scope is per kind and enforced by the hub: server needs --chain,",
	"        run needs --agent, shell needs neither.",
	"        [--cmd <cmd>] [--cwd <dir>] [--label <lbl>]",
	"        [--port <n>] [--project <id>] [--chain <id>]",
	"        --port declares the port the process binds; it is what makes the",
	"        session reachable over HTTP, whatever its kind (see REACHING A",
	"        SERVER below). It can also be declared later with set-port.",
	"        Prints: {session_id, status, pid}",
	"  list  --sessions | [--bridge <id>] [--project <id>] [--chain <id>] [--status <s>]",
	"        [--limit N] [--cursor <c>]",
	"        --sessions, or any of these filters, lists the server and terminal",
	"        sessions you own instead of your runs. Filters are AND-ed.",
	"        --status accepts a concrete status or the groups live | finished.",
	"        Prints sessions including preview_url when a port is declared.",
	"  kill    <session_id>                 Terminate a session (DELETE).",
	"        Reliable while the bridge is DISCONNECTED: the request is recorded",
	"        durably and applied when the bridge next connects, if the process is",
	"        still running. The reply says which happened:",
	"          outcome=delivered  the bridge has it; the process is being killed now.",
	"          outcome=queued     bridge offline; queued, applied on reconnect (HTTP 202).",
	"        Refused on a session that has already terminated.",
	"  log     <session_id> [--offset N] [--limit N] [--grep <pattern>]",
	"        Session output; response: {lines, truncated, total_lines}.",
	"  show    <session_id>                 Show one session and its Preview URL.",
	"        (`status <session_id>` is the same.)",
	"  signal  <session_id> --signal <int>  Send a POSIX signal to the session process.",
	"        BEST-EFFORT, unlike kill: never queued for later; if the bridge is",
	"        offline this fails and you decide whether to ask again.",
	"  restart <session_id>                 Stop then restart a session.",
	"        Prints: {session_id, pid, status}",
	"  capture <session_id>                 Snapshot current terminal screen content.",
	"",
	"AUTH",
	"  ham-ctl shell authenticates with your AGENT token: HEIMDALL_AGENT_TOKEN,",
	"  or --agent-token if you pass it explicitly. That is the only credential",
	"  involved: no user token and no browser session. The call goes to the local",
	"  Bridge endpoint, which serves it or relays it to the Hub on your behalf.",
	"",
	"REACHING A SERVER SESSION OVER HTTP",
	"  When the Hub has a preview origin configured, serve/start/show print its",
	"  canonical Preview URL. Use that URL exactly; do not construct a preview path.",
	"",
	"  A session started with --kind server --port N is reachable from this host",
	"  through the Bridge's local endpoint. No inbound port is opened on either",
	"  machine and no user token or browser session is involved. Send your agent",
	"  token as X-Heimdall-Agent-Token (stripped before relaying) with a loopback",
	"  Host (127.0.0.1, localhost or [::1]):",
	"",
	"      http://127.0.0.1:<local_endpoint_port>/proxy/<session_id>/<path>",
	"",
	"  The Bridge relays over the WebSocket it already holds to the Hub, the Hub",
	"  splices it to the Bridge owning <session_id>, and that Bridge dials",
	"  127.0.0.1:<declared port>. Method, path, query and body are forwarded.",
	"",
	"  The local endpoint is the same one ham-ctl itself uses: a unix socket in",
	"  HEIMDALL_BRIDGE_ENDPOINT, with a TCP fallback (default port 49324). Find it:",
	"      ham-ctl bridge list --scope configured    -> {local_endpoint_port: 49324}",
	"",
	"  The target session must be status=running with a declared port, and be",
	"  owned by you; cross-owner targets are refused. Its kind does not matter:",
	"  a `shell` you started a server inside is reachable too, and",
	"  set-port is how you declare that port after the fact.",
	"",
	"  EXAMPLE (both transports; each line below has been run end to end)",
	"      ham-ctl shell start --bridge brg_abc --kind server --chain chain_abc --port 8000 \\",
	"        --cwd /srv/site --cmd 'python3 -m http.server 8000 --bind 127.0.0.1'",
	"      # -> {session_id: sh_123, status: running, pid: ...}",
	"      curl -H \"X-Heimdall-Agent-Token: $HEIMDALL_AGENT_TOKEN\" \\",
	"        http://127.0.0.1:49324/proxy/sh_123/index.html",
	"      curl --unix-socket \"${HEIMDALL_BRIDGE_ENDPOINT#unix:}\" \\",
	"        -H \"X-Heimdall-Agent-Token: $HEIMDALL_AGENT_TOKEN\" \\",
	"        http://localhost/proxy/sh_123/index.html",
	"",
	"  REFUSALS (JSON body, {error: <reason>})",
	"      401 missing_agent_token   no X-Heimdall-Agent-Token (or invalid_agent_token)",
	"      403 forbidden_host        Host is not a loopback name",
	"      404 session_not_found     no such session, or not yours",
	"      409 session_not_running   session exited",
	"      409 no_server_port        no port declared (see set-port)",
	"      403 cross_owner           target belongs to another user",
	"      503 unavailable           bridge cannot reach the hub right now",
	"",
	"  A caller with a live agent token acts with the Bridge owner's authority.",
	"  Disable with --no-local-proxy or [bridge] local_proxy_enabled=false.",
	"",
	"EXAMPLES",
	"  ham-ctl shell run --cmd 'go test ./...' --cwd ~/proj   # waits, prints output",
	"  ham-ctl shell run --cmd 'make release' --bg            # returns a run id",
	"  ham-ctl shell run --cmd 'nix build' --bridge brg_abc   # on another bridge",
	"  ham-ctl shell status run_0123456789abcdef_0a1b2c3d4e5f",
	"  ham-ctl shell log    run_0123456789abcdef_0a1b2c3d4e5f --tail 50",
	"  ham-ctl shell log    run_0123456789abcdef_0a1b2c3d4e5f --grep error --limit 20",
	"  ham-ctl shell kill   run_0123456789abcdef_0a1b2c3d4e5f",
	"  ham-ctl shell list",
	"  ham-ctl shell serve --cmd 'npm run dev' --port 5173",
	"  ham-ctl shell list --status running                    # your live sessions",
	"  ham-ctl shell start --bridge brg_abc --kind shell --cmd bash --label 'my shell'",
	"  ham-ctl shell log  sh_123 --limit 50 --grep error",
	"  ham-ctl shell capture sh_123",
	"  ham-ctl shell signal sh_123 --signal 2",
	"  ham-ctl shell restart sh_123",
	"  ham-ctl shell set-port sh_123 --port 3000",
	"  ham-ctl shell set-port sh_123 --clear",
	"  ham-ctl shell kill sh_123",
}

print_help_shell :: proc() {
	for line in CTL_SHELL_HELP do fmt.println(line)
}
