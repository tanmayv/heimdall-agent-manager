package main

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "base:runtime"
import contracts "odin_test:contracts"
import agentroute "odin_test:lib/agentroute"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"

// ── direct mode: an agent with no Bridge (docs/plans/external-agents.md 11) ──
//
// A Bridge-less agent (a Claude cloud thread, a subagent) holds an external
// instance through a seat. `ham-ctl join --hub <url> --code <hjc_...>`
// exchanges the owner's one-time join code for a seat token and writes the
// seat file. From then on every agent command (chat, lease, task, review,
// events, ...) runs exactly as it does under a Bridge: ham-ctl builds the same
// JSONL request, and instead of sending it to a local Bridge endpoint it
// routes it through the SAME table the Bridge uses (src/lib/agentroute) and
// calls the Hub itself with the seat token as its bearer. The Hub resolves the
// token to the instance's own Instance_Token context.
//
// What a Bridge adds locally is not available here: Bridge-local ops (topics,
// recall, search, shell, runs, vault, app seal) answer `bridge_required`, and
// lease verbs are relayed without the Bridge's git enrichment or TASK.md.
// Sealed text needs a party holding the vault keyring (the user's remote
// bridge, plan section 11.6); until then ham-ctl uses HEIMDALL_VAULT_KEYRING
// where it is set, and otherwise sees sealed text as sealed.

// CTL_DIRECT_ENDPOINT is the endpoint value that selects direct mode. It is
// never a socket address, so the Bridge client can never be handed it.
CTL_DIRECT_ENDPOINT :: "direct:"

// The stall guard for the events long-poll, as the Bridge uses
// (BRIDGE_EVENTS_LONG_POLL_STALL_MS): the Hub may send nothing for 30 s.
CTL_DIRECT_LONG_POLL_STALL_MS :: 30_000 + 15_000

// Ctl_Seat is the seat file (JSON, mode 0600). seat_token is a bearer secret.
Ctl_Seat :: struct {
	hub_url:           string `json:"hub_url"`,
	seat_token:        string `json:"seat_token"`,
	agent_instance_id: string `json:"agent_instance_id"`,
	agent_id:          string `json:"agent_id"`,
	chain_id:          string `json:"chain_id"`,
	conversation_id:   string `json:"conversation_id"`,
}

// ctl_seat_file_path: --seat-file, then $HEIMDALL_SEAT_FILE, then
// $HOME/.config/heimdall/seat.json.
ctl_seat_file_path :: proc(args: []string) -> string {
	if v := option_value(args, "--seat-file", ""); v != "" do return v
	if v := os.get_env("HEIMDALL_SEAT_FILE", context.temp_allocator); v != "" do return v
	home := os.get_env("HOME", context.temp_allocator)
	if home == "" do return ""
	return strings.concatenate({home, "/.config/heimdall/seat.json"}, context.temp_allocator)
}

// ctl_seat_load reads the seat: $HEIMDALL_HUB_URL + $HEIMDALL_SEAT_TOKEN
// when both are set (for environments that inject secrets), else the file.
// A seat is usable only with a hub URL and a well-formed seat token.
ctl_seat_load :: proc(args: []string) -> (Ctl_Seat, bool) {
	seat: Ctl_Seat
	env_url := os.get_env("HEIMDALL_HUB_URL", context.temp_allocator)
	env_token := os.get_env("HEIMDALL_SEAT_TOKEN", context.temp_allocator)
	if env_url != "" && env_token != "" {
		seat.hub_url = env_url
		seat.seat_token = env_token
		seat.agent_instance_id = os.get_env("HEIMDALL_AGENT_INSTANCE_ID", context.temp_allocator)
	} else {
		path := ctl_seat_file_path(args)
		if path == "" || !os.exists(path) do return {}, false
		bytes, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return {}, false
		if json.unmarshal(bytes, &seat, allocator = context.temp_allocator) != nil do return {}, false
	}
	if _, _, ok := contracts.seat_secret_split(seat.seat_token, contracts.SEAT_TOKEN_PREFIX); !ok do return {}, false
	if _, err := httpc.parse_url(seat.hub_url); err != .None do return {}, false
	return seat, true
}

// ctl_direct_mode_available reports whether a seat is configured. A Bridge
// endpoint always wins: a Bridge-launched agent never runs in direct mode.
ctl_direct_mode_available :: proc(args: []string) -> bool {
	_, ok := ctl_seat_load(args)
	return ok
}

// ---- join ----------------------------------------------------------------

// `ham-ctl join --hub <url> --code <hjc_...> [--seat-file <path>]`
// The code may also come from $HEIMDALL_JOIN_CODE, so it stays out of shell
// history. Prints the instance it joined, never the token.
ctl_join_command :: proc(args: []string) {
	hub_url := strings.trim_space(option_value(args, "--hub", ""))
	if hub_url == "" do hub_url = strings.trim_space(option_value(args, "--hub-url", ""))
	if hub_url == "" do hub_url = os.get_env("HEIMDALL_HUB_URL", context.temp_allocator)
	code := strings.trim_space(option_value(args, "--code", ""))
	if code == "" do code = strings.trim_space(os.get_env("HEIMDALL_JOIN_CODE", context.temp_allocator))
	if hub_url == "" || code == "" do ctl_print_error_exit("join needs --hub <url> and --code <join code> (or HEIMDALL_JOIN_CODE)")
	if _, _, ok := contracts.seat_secret_split(code, contracts.SEAT_JOIN_CODE_PREFIX); !ok do ctl_print_error_exit("that is not a join code; ask the agent's owner for a new one")
	path := ctl_seat_file_path(args)
	if path == "" do ctl_print_error_exit("cannot place the seat file: set --seat-file or HOME")
	hub := ctl_hub_make(strings.trim_right(hub_url, "/"), "")
	if !hub.valid do ctl_print_error_exit("--hub is not a valid URL")
	body, status, sent := ctl_hub_fetch(hub, {method = .POST, path = ctl_api("external-seats", "join"), body = httpc.json_body(contracts.External_Seat_Join_Request{join_code = code})}, context.temp_allocator)
	if !sent do ctl_print_error_exit("the Hub could not be reached")
	if status < 200 || status >= 300 {
		fmt.println(body)
		os.exit(1)
	}
	joined: struct { data: contracts.External_Seat_Joined `json:"data"` }
	if json.unmarshal_string(body, &joined, allocator = context.temp_allocator) != nil || joined.data.seat_token == "" {
		ctl_print_error_exit("the Hub answered without a seat")
	}
	seat := Ctl_Seat{
		hub_url = strings.trim_right(hub_url, "/"), seat_token = joined.data.seat_token,
		agent_instance_id = joined.data.agent_instance_id, agent_id = joined.data.agent_id,
		chain_id = joined.data.chain_id, conversation_id = joined.data.conversation_id,
	}
	if msg := ctl_seat_write(path, seat); msg != "" do ctl_print_error_exit(msg)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"ok":true,"data":{"agent_instance_id":"`)
	json_write_string(&b, seat.agent_instance_id)
	strings.write_string(&b, `","agent_id":"`)
	json_write_string(&b, seat.agent_id)
	strings.write_string(&b, `","chain_id":"`)
	json_write_string(&b, seat.chain_id)
	strings.write_string(&b, `","seat_file":"`)
	json_write_string(&b, path)
	strings.write_string(&b, `","next":"nothing wakes this agent: poll ham-ctl chat read and ham-ctl lease next"}}`)
	fmt.println(strings.to_string(b))
}

// ctl_seat_write writes the seat file owner-only, through a temp file and a
// rename so a reader never sees half a file. Returns "" or a message.
ctl_seat_write :: proc(path: string, seat: Ctl_Seat) -> string {
	data, err := json.marshal(seat, allocator = context.temp_allocator)
	if err != nil do return "could not encode the seat"
	if dir := ctl_path_dir(path); dir != "" {
		_ = os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
	}
	// A fresh owner-only temp file: a leftover one is removed, never reused,
	// so its old permissions cannot carry over to the secret.
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	_ = os.remove(tmp)
	f, open_err := os.open(tmp, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
	if open_err != nil do return "could not write the seat file"
	_ = os.change_mode(tmp, {.Read_User, .Write_User})
	_, write_err := os.write(f, data)
	os.close(f)
	if write_err != nil {
		_ = os.remove(tmp)
		return "could not write the seat file"
	}
	if os.rename(tmp, path) != nil {
		_ = os.remove(tmp)
		return "could not place the seat file"
	}
	return ""
}

@(private = "file")
ctl_path_dir :: proc(path: string) -> string {
	i := strings.last_index_byte(path, '/')
	if i <= 0 do return ""
	return path[:i]
}

// ---- requests ------------------------------------------------------------

// Seam for tests (per thread): the transport. Nil means httpc.send.
@(thread_local) ctl_direct_send_seam: proc(req: httpc.Request, allocator: runtime.Allocator) -> (httpc.Response, httpc.Error)

Ctl_Direct_Envelope :: struct {
	method:            string     `json:"method"`,
	agent_instance_id: string     `json:"agent_instance_id"`,
	params:            json.Value `json:"params"`,
}

// ctl_direct_send answers one JSONL agent request (ctl_agent_jsonl_request)
// the way the Bridge would, calling the Hub directly. The reply has the
// Bridge's shape: {"v":1,"id":...,"ok":true,"data":<hub body>} or
// {"v":1,"id":...,"ok":false,"error":{"code","message"}}.
ctl_direct_send :: proc(request: string, args: []string = nil) -> (string, bool) {
	seat, have := ctl_seat_load(args)
	if !have do return ctl_direct_error("unavailable", "no seat: run ham-ctl join --hub <url> --code <join code>"), true
	method := jsonx.extract_string(request, "method", "", true, context.temp_allocator)
	params, has_params := jsonx.extract_raw_object(request, "params", true, context.temp_allocator)
	if !has_params do params = "{}"
	hub := ctl_hub_make(seat.hub_url, seat.seat_token)
	if !hub.valid do return ctl_direct_error("unavailable", "the seat's hub URL is not valid"), true

	switch method {
	case "agent.start_success":
		// Nothing launched this agent; there is no startup to confirm.
		return ctl_direct_data(`{"accepted":true,"direct":true}`), true
	case "agent.rest.request":
		return ctl_direct_rest(hub, params), true
	}

	route := agentroute.route(method, params)
	switch route.kind {
	case .Envelope:
		return ctl_direct_envelope(hub, seat, route.path, method, agentroute.rewrite_params(method, params)), true
	case .Raw:
		body := ""
		if route.send_body {
			body = strings.trim_space(route.body if route.body != "" else params)
			if body == "" do body = "{}"
		}
		return ctl_direct_call(hub, route.http_method, route.path, route.query, body, method), true
	case .Local:
		// Lease verbs: the same Hub route the Bridge relays to, without its git
		// enrichment (vcs_base, worktree HEAD) or TASK.md materialisation.
		if strings.has_prefix(route.local_op, "lease.") && len(route.path) > 0 {
			return ctl_direct_envelope(hub, seat, route.path, method, params), true
		}
		return ctl_direct_error("bridge_required", fmt.tprintf("%s runs on a Bridge and is not available to an agent with no Bridge", method)), true
	case .Bad_Request:
		return ctl_direct_error("bad_request", route.message), true
	case .Unknown:
	}
	return ctl_direct_error("bad_request", strings.concatenate({"unknown or malformed agent method: ", method}, context.temp_allocator)), true
}

@(private = "file")
ctl_direct_envelope :: proc(hub: Ctl_Hub, seat: Ctl_Seat, path: []string, method, params: string) -> string {
	value: json.Value = json.Object{}
	if text := strings.trim_space(params); text != "" {
		parsed, perr := json.parse_string(text, .JSON, parse_integers = true, allocator = context.temp_allocator)
		if perr != .None do return ctl_direct_error("bad_request", "params must be a JSON object")
		if _, is_object := parsed.(json.Object); !is_object do return ctl_direct_error("bad_request", "params must be a JSON object")
		value = parsed
	}
	body := httpc.json_body(Ctl_Direct_Envelope{method = method, agent_instance_id = seat.agent_instance_id, params = value})
	return ctl_direct_fetch(hub, .POST, path, nil, body, method)
}

@(private = "file")
ctl_direct_call :: proc(hub: Ctl_Hub, http_method: httpc.Method, path: []string, query: []httpc.Query_Param, body, method: string) -> string {
	b: httpc.Body
	if body != "" do b = httpc.raw_body("application/json", transmute([]byte)body)
	return ctl_direct_fetch(hub, http_method, path, query, b, method)
}

// agent.rest.request: {http_method, path ("/api/v1/...?..."), body}. The
// target is split into decoded path segments and query params, which httpc
// encodes again; it is never concatenated into a URL here.
@(private = "file")
ctl_direct_rest :: proc(hub: Ctl_Hub, params: string) -> string {
	http_method := jsonx.extract_string(params, "http_method", "", true, context.temp_allocator)
	if http_method == "" do http_method = jsonx.extract_string(params, "method", "POST", true, context.temp_allocator)
	m, ok := httpc.method_parse(http_method)
	if !ok do return ctl_direct_error("bad_request", "unknown http_method")
	target := jsonx.extract_string(params, "path", "", true, context.temp_allocator)
	path, query, target_ok := ctl_direct_split_target(target)
	if !target_ok do return ctl_direct_error("bad_request", "path must be an origin-form Hub target")
	body := jsonx.extract_string(params, "body", "", true, context.temp_allocator)
	if body == "" {
		if raw, has := jsonx.extract_raw_object(params, "body", true, context.temp_allocator); has do body = raw
	}
	return ctl_direct_call(hub, m, path, query, body, "agent.rest.request")
}

// ctl_direct_split_target turns "/a/b?k=v" into decoded segments and params.
// It refuses anything that is not an origin-form target: an absolute URL, an
// authority form, a fragment, empty or dot segments, or a bad escape.
ctl_direct_split_target :: proc(target: string) -> (path: []string, query: []httpc.Query_Param, ok: bool) {
	if len(target) < 2 || target[0] != '/' || target[1] == '/' do return nil, nil, false
	if strings.index_byte(target, '#') >= 0 do return nil, nil, false
	raw_path, raw_query := target, ""
	if q := strings.index_byte(target, '?'); q >= 0 do raw_path, raw_query = target[:q], target[q + 1:]
	segments := make([dynamic]string, context.temp_allocator)
	for seg in strings.split(raw_path[1:], "/", context.temp_allocator) {
		decoded, dok := net.percent_decode(seg, context.temp_allocator)
		if !dok || decoded == "" || decoded == "." || decoded == ".." do return nil, nil, false
		append(&segments, decoded)
	}
	params := make([dynamic]httpc.Query_Param, context.temp_allocator)
	if raw_query != "" {
		for pair in strings.split(raw_query, "&", context.temp_allocator) {
			if pair == "" do continue
			name, value := pair, ""
			if eq := strings.index_byte(pair, '='); eq >= 0 do name, value = pair[:eq], pair[eq + 1:]
			dn, nok := net.percent_decode(name, context.temp_allocator)
			dv, vok := net.percent_decode(value, context.temp_allocator)
			if !nok || !vok || dn == "" do return nil, nil, false
			append(&params, httpc.Query_Param{name = dn, value = dv})
		}
	}
	return segments[:], params[:], true
}

@(private = "file")
ctl_direct_fetch :: proc(hub: Ctl_Hub, http_method: httpc.Method, path: []string, query: []httpc.Query_Param, body: httpc.Body, method: string) -> string {
	stall := httpc.DEFAULT_STALL_TIMEOUT_MS
	if method == "agent.events.next" do stall = CTL_DIRECT_LONG_POLL_STALL_MS
	return ctl_direct_send_request(httpc.Request{
		method = http_method, url = hub.url, path = path, query = query, body = body,
		headers = []httpc.Header{httpc.bearer(hub.token)},
		timeout_ms = httpc.LONG_TRANSFER_TIMEOUT_MS, connect_timeout_ms = httpc.DEFAULT_TIMEOUT_MS, stall_timeout_ms = stall,
	})
}

@(private = "file")
ctl_direct_send_request :: proc(req: httpc.Request) -> string {
	send := ctl_direct_send_seam if ctl_direct_send_seam != nil else httpc.send
	resp, err := send(req, context.allocator)
	defer httpc.response_destroy(&resp)
	if err != .None {
		// The request may have been sent: the outcome is unknown, as with a
		// Bridge relay failure, so this is never retried automatically.
		return ctl_direct_error("retryable_unavailable", fmt.tprintf("Hub request failed: %s", httpc.error_string(err)))
	}
	text := httpc.text(resp)
	if resp.status < 200 || resp.status >= 300 do return ctl_direct_error("hub_error", text)
	return ctl_direct_data(text)
}

@(private = "file")
ctl_direct_data :: proc(data: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"v":1,"id":"ham-ctl-agent","ok":true,"data":`)
	strings.write_string(&b, "{}" if strings.trim_space(data) == "" else data)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "file")
ctl_direct_error :: proc(code, message: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"v":1,"id":"ham-ctl-agent","ok":false,"error":{"code":"`)
	json_write_string(&b, code)
	strings.write_string(&b, `","message":"`)
	json_write_string(&b, message)
	strings.write_string(&b, `"}}`)
	return strings.to_string(b)
}
