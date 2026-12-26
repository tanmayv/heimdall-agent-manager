package main

import local_socket "odin_test:lib/local_socket"
import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:encoding/json"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"

Bridge_Local_Endpoint_Config :: struct {
	// Primary v1 transport is unix:${run_dir}/bridge.sock. The current portable
	// implementation exposes the same JSONL contract over loopback TCP as the
	// fallback while keeping the endpoint descriptor/permission invariant explicit
	// for wrapper launch materialization.
	unix_socket_path: string,
	loopback_host: string,
	loopback_port: u16,
}

Bridge_Local_Relay_Result :: struct {
	status: int,
	body: string,
	ok: bool,
	// err is the transport failure when ok is false (.None when the request was
	// refused locally before sending); bridge_local_relay_failure names it.
	err: httpc.Error,
}

Bridge_Wrapper_Push_Conn_Kind :: enum { TCP, Unix }
Bridge_Wrapper_Push_Conn :: struct { agent_instance_id: string, kind: Bridge_Wrapper_Push_Conn_Kind, tcp: net.TCP_Socket, unix: local_socket.Socket }
bridge_wrapper_push_mutex: sync.Mutex
bridge_wrapper_push_conns: [dynamic]Bridge_Wrapper_Push_Conn

bridge_local_endpoint_config_default :: proc(run_dir: string, loopback_port: u16) -> Bridge_Local_Endpoint_Config {
	path := strings.concatenate({strings.trim_right(run_dir, "/"), "/bridge.sock"})
	defer delete(path)
	return Bridge_Local_Endpoint_Config{
		unix_socket_path = bridge_unix_socket_bounded_path(path),
		loopback_host = "127.0.0.1",
		loopback_port = loopback_port,
	}
}

// Both descriptor forms are allocated with `allocator` (the tcp form used to be
// temp-allocated while the unix form was not, so a caller could not own either).
bridge_local_endpoint_env_value :: proc(config: Bridge_Local_Endpoint_Config, prefer_unix := true, allocator := context.allocator) -> string {
	if prefer_unix && strings.trim_space(config.unix_socket_path) != "" do return strings.concatenate({"unix:", config.unix_socket_path}, allocator)
	return fmt.aprintf("tcp:%s:%d", config.loopback_host, config.loopback_port, allocator = allocator)
}

bridge_local_endpoint_prepare_unix_socket_path :: proc(config: Bridge_Local_Endpoint_Config) -> bool {
	// Unix socket file mode invariant: 0600 owner-only before wrapper/agent env handoff.
	if strings.trim_space(config.unix_socket_path) == "" do return false
	return bridge_unix_socket_prepare_parent(config.unix_socket_path)
}

bridge_local_endpoint_start_unix :: proc(config: Bridge_Local_Endpoint_Config) -> bool {
	if !bridge_local_endpoint_prepare_unix_socket_path(config) do return false
	path := strings.trim_space(config.unix_socket_path)
	// Replaces a stale socket file; 0600 owner-only local Bridge socket on Unix.
	fd, ok := local_socket.listen(path, 16)
	if !ok do return false
	// Uid-separated remote mode (C3.4): agents (box) run ham-ctl, so the socket is 0660
	// in heimdall:box's agents dir; who is calling is still decided per process.
	if bridge_remote_uid_active() && !bridge_remote_uid_share_socket(path) {
		local_socket.close(fd)
		return false
	}
	if !bridge_os_socket_close_on_exec(i64(fd)) {
		local_socket.close(fd)
		return false
	}
	thread.run_with_poly_data(fd, bridge_local_endpoint_accept_unix_loop)
	return true
}

bridge_local_endpoint_start_loopback :: proc(config: Bridge_Local_Endpoint_Config) -> bool {
	address := net.IP4_Loopback
	listener, err := bridge_listen_tcp({address, int(config.loopback_port)})
	if err != nil do return false
	thread.run_with_poly_data(listener, bridge_local_endpoint_accept_loop)
	return true
}

bridge_local_endpoint_accept_unix_loop :: proc(listener: local_socket.Socket) {
	for {
		client, ok := local_socket.accept(listener)
		if !ok do continue
		// accept(2) does not copy the listener's close-on-exec flag (see bridge_accept_tcp).
		if !bridge_os_socket_close_on_exec(i64(client)) {
			local_socket.close(client)
			continue
		}
		thread.run_with_poly_data(client, bridge_local_endpoint_unix_client_thread)
	}
}

// BRIDGE_LOCAL_ENDPOINT_MAX_LINE_BYTES caps one buffered JSONL line (or the HTTP
// first line). The largest legitimate line is an artifact create, whose transport bound
// is ~28 MiB (ARTIFACT_MAX_REQUEST_BYTES on the Hub); a caller that streams past this
// without a newline is disconnected instead of growing the buffer without bound.
BRIDGE_LOCAL_ENDPOINT_MAX_LINE_BYTES :: 64 * 1024 * 1024

// Bridge_Line_Reader accumulates socket reads into ONE owned buffer and hands out
// complete '\n'-terminated lines as views into it.
//
// The receive loops used to do `pending = strings.concatenate({pending, chunk})` for
// every 8 KiB read and never freed the previous copy, so a single 20 MiB line copied
// and leaked ~n^2/16 KiB bytes (~22 GiB). Here the buffer grows amortized, `scan`
// remembers how far it has already searched for '\n' so a long line is scanned once,
// and consumed lines are dropped by moving `start` — compaction then copies only the
// unconsumed tail, which is never more than the last read.
//
// Views returned by peek/next/pending are valid until the next append.
Bridge_Line_Reader :: struct {
	buf:   [dynamic]u8,
	start: int, // first unconsumed byte
	scan:  int, // bytes in [start, scan) are known to contain no '\n'
}

bridge_line_reader_destroy :: proc(r: ^Bridge_Line_Reader) {
	delete(r.buf)
	r^ = {}
}

// bridge_line_reader_append adds one read. It returns false when the unconsumed data
// would exceed BRIDGE_LOCAL_ENDPOINT_MAX_LINE_BYTES; the caller should drop the client.
bridge_line_reader_append :: proc(r: ^Bridge_Line_Reader, data: []u8) -> bool {
	if r.start > 0 {
		remaining := len(r.buf) - r.start
		copy(r.buf[:], r.buf[r.start:])
		resize(&r.buf, remaining)
		r.scan -= r.start
		r.start = 0
	}
	if len(r.buf) + len(data) > BRIDGE_LOCAL_ENDPOINT_MAX_LINE_BYTES do return false
	append(&r.buf, ..data)
	return true
}

// bridge_line_reader_peek returns the next complete line (without its '\n') without
// consuming it.
bridge_line_reader_peek :: proc(r: ^Bridge_Line_Reader) -> (string, bool) {
	idx := bytes.index_byte(r.buf[r.scan:], '\n')
	if idx < 0 {
		r.scan = len(r.buf)
		return "", false
	}
	r.scan += idx
	return string(r.buf[r.start:r.scan]), true
}

// bridge_line_reader_next returns and consumes the next complete line.
bridge_line_reader_next :: proc(r: ^Bridge_Line_Reader) -> (string, bool) {
	line, ok := bridge_line_reader_peek(r)
	if !ok do return "", false
	r.start = r.scan + 1
	r.scan = r.start
	return line, true
}

// bridge_line_reader_pending is every unconsumed byte, for handing the connection to
// another protocol (the HTTP proxy clones it).
bridge_line_reader_pending :: proc(r: ^Bridge_Line_Reader) -> string {
	return string(r.buf[r.start:])
}

// The connection the current thread is serving a local RPC on. A handler that parks
// for a long time (agent.run.wait) uses it to notice that its caller hung up; every
// other handler ignores it. Set by both client threads around each request.
@(thread_local) bridge_local_request_peer: local_socket.Socket
@(thread_local) bridge_local_request_peer_set: bool

bridge_local_endpoint_unix_client_thread :: proc(client: local_socket.Socket) {
	registered_instance := ""
	// Caller identity is taken from the connecting process (caller_identity.odin).
	peer_pid, has_peer := local_socket.peer_pid(client)
	caller := caller_conn_accept(.Unix, peer_pid, has_peer)
	defer caller_conn_destroy(&caller)
	// REQ-XM-4: see bridge_local_endpoint_client_thread — the proxy path takes
	// ownership of the socket and closes it itself.
	proxy_owned := false
	first_line := true
	defer {
		if registered_instance != "" do bridge_wrapper_push_drop(registered_instance)
		if !proxy_owned do local_socket.close(client)
	}
	buf: [8192]byte
	reader: Bridge_Line_Reader
	defer bridge_line_reader_destroy(&reader)
	for {
		n := local_socket.recv(client, buf[:])
		if n <= 0 do return
		if !bridge_line_reader_append(&reader, buf[:n]) do return
		// REQ-XM-4: same first-line HTTP demultiplex as the loopback listener.
		if first_line {
			if first, first_ok := bridge_line_reader_peek(&reader); first_ok {
				first_line_str := strings.trim_space(first)
				if processes := bridge_telemetry_looks_like_processes(first_line_str); processes || bridge_telemetry_looks_like_agents_count(first_line_str) {
					ctx := Bridge_Proxy_Unix_Ctx{fd = client}
					head, head_ok := bridge_proxy_read_head(bridge_line_reader_pending(&reader), bridge_proxy_recv_unix, rawptr(&ctx))
					if !head_ok do return
					defer delete(head, runtime.heap_allocator())
					resp := bridge_telemetry_local_response(head, processes, caller = &caller)
					defer delete(resp)
					_ = local_socket.send(client, transmute([]byte)resp)
					return
				}
				if bridge_config.local_proxy_enabled && bridge_proxy_looks_like_http(first_line_str) {
					bridge_local_proxy_serve_unix(client, bridge_line_reader_pending(&reader), &caller)
					proxy_owned = true
					return
				}
				first_line = false
			}
		}
		for {
			raw_line, line_ok := bridge_line_reader_next(&reader)
			if !line_ok do break
			line := strings.trim_space(raw_line)
			if line == "" do continue
			if inst, sub_ok := bridge_local_subscribe_instance(line, &caller); sub_ok { registered_instance = inst; bridge_wrapper_push_register_unix(inst, client) }
			// A sandbox wrapper turns this connection into its instance's channel
			// (sandbox_launcher.odin); the channel owns the socket from here on. A
			// failed attach closes the connection: it is never served as an
			// ordinary, unprofiled bridge.sock client.
			switch bridge_sandbox_try_attach(line, &caller, client) {
			case .Not_Attach:
			case .Attached:
				proxy_owned = true
				return
			case .Refused, .Granted:
				return
			}
			bridge_local_request_peer, bridge_local_request_peer_set = client, true
			resp := bridge_local_endpoint_handle_jsonl_line(line, &caller)
			bridge_local_request_peer_set = false
			defer delete(resp)
			resp_line := strings.concatenate({resp, "\n"})
			defer delete(resp_line)
			for sent := 0; sent < len(resp_line); {
				n := local_socket.send(client, transmute([]byte)resp_line[sent:])
				if n <= 0 do return
				sent += n
			}
		}
	}
}

bridge_local_endpoint_accept_loop :: proc(listener: net.TCP_Socket) {
	for {
		client, _, err := bridge_accept_tcp(listener)
		if err != nil do continue
		thread.run_with_poly_data(client, bridge_local_endpoint_client_thread)
	}
}

bridge_local_endpoint_client_thread :: proc(client: net.TCP_Socket) {
	registered_instance := ""
	// Loopback TCP has no peer process: agent calls here need a per-launch token,
	// which only platforms without process identity hand out (caller_identity.odin).
	caller := caller_conn_accept(.TCP, 0, false)
	defer caller_conn_destroy(&caller)
	// REQ-XM-4: once the proxy path takes the socket it owns its lifetime (the
	// response streams back asynchronously via proxy_data), so this thread must
	// NOT close it on the way out.
	proxy_owned := false
	first_line := true
	defer {
		if registered_instance != "" do bridge_wrapper_push_drop(registered_instance)
		if !proxy_owned do net.close(client)
	}
	buf: [8192]byte
	reader: Bridge_Line_Reader
	defer bridge_line_reader_destroy(&reader)
	for {
		n, err := net.recv_tcp(client, buf[:])
		if err != nil || n <= 0 do return
		if !bridge_line_reader_append(&reader, buf[:n]) do return
		// REQ-XM-4: demultiplex HTTP from JSONL on the first line only. An HTTP
		// request line means this is a /proxy/<session_id>/<path> call, which owns
		// the socket for the rest of its life; anything else is the JSONL protocol
		// and falls through completely unchanged.
		if first_line {
			if first, first_ok := bridge_line_reader_peek(&reader); first_ok {
				first_line_str := strings.trim_space(first)
				if processes := bridge_telemetry_looks_like_processes(first_line_str); processes || bridge_telemetry_looks_like_agents_count(first_line_str) {
					ctx := Bridge_Proxy_Tcp_Ctx{sock = client}
					head, head_ok := bridge_proxy_read_head(bridge_line_reader_pending(&reader), bridge_proxy_recv_tcp, rawptr(&ctx))
					if !head_ok do return
					defer delete(head, runtime.heap_allocator())
					resp := bridge_telemetry_local_response(head, processes, caller = &caller)
					defer delete(resp)
					_, _ = net.send_tcp(client, transmute([]byte)resp)
					return
				}
				if bridge_config.local_proxy_enabled && bridge_proxy_looks_like_http(first_line_str) {
					bridge_local_proxy_serve_tcp(client, bridge_line_reader_pending(&reader), &caller)
					proxy_owned = true
					return
				}
				first_line = false
			}
		}
		for {
			raw_line, line_ok := bridge_line_reader_next(&reader)
			if !line_ok do break
			line := strings.trim_space(raw_line)
			if line == "" do continue
			if inst, sub_ok := bridge_local_subscribe_instance(line, &caller); sub_ok { registered_instance = inst; bridge_wrapper_push_register_tcp(inst, client) }
			bridge_local_request_peer, bridge_local_request_peer_set = local_socket.Socket(client), true
			resp := bridge_local_endpoint_handle_jsonl_line(line, &caller)
			bridge_local_request_peer_set = false
			defer delete(resp)
			resp_line := strings.concatenate({resp, "\n"})
			defer delete(resp_line)
			for sent := 0; sent < len(resp_line); {
				n, send_err := net.send_tcp(client, transmute([]byte)resp_line[sent:])
				if n <= 0 || send_err != nil do return
				sent += n
			}
		}
	}
}

// caller is the connection's identity state; nil (tests of the control-token
// paths) identifies no agent.
bridge_local_endpoint_handle_jsonl_line :: proc(line: string, caller: ^Caller_Conn = nil) -> string {
	started := time.tick_now()
	// The four request fields are owned here and freed on return: every handler answers
	// synchronously and builds its response in a fresh buffer. (They used to leak on every
	// local request; the supervisor's gate polls this endpoint every second while it waits.)
	request_id := bridge_local_extract_json_string(line, "id", "")
	defer bridge_local_free_extracted(request_id)
	if bridge_local_extract_json_int(line, "v", 0) != 1 do return bridge_local_response_error(request_id, "bad_version", "local endpoint protocol version must be 1")
	token := bridge_local_extract_json_string(line, "token", "")
	defer bridge_local_free_extracted(token)
	method := bridge_local_extract_json_string(line, "method", "")
	defer bridge_local_free_extracted(method)
	params, params_owned := jsonx.extract_raw_object(line, "params", false)
	defer if params_owned do delete(params)
	if !params_owned do params = "{}"
	if bridge_local_spoofable_params(params) do return bridge_local_response_error(request_id, "forbidden", "local callers cannot spoof owner, sender, instance, or Hub credentials")
	// A sandboxed instance's channel passes the deny-by-default capability profile
	// before any routing (docs/specs/sandboxed-agents.md §5.3).
	if caller != nil && caller.transport == .Channel {
		admitted, refused, why := bridge_sandbox_channel_admit(caller, method, params)
		if refused do return bridge_local_response_error(request_id, "capability_refused", why)
		if admitted != params {
			if params_owned do delete(params)
			params_owned = false
			params = admitted
		}
	}
	// The supervisor's agent gate: its own control token, never an agent token.
	if strings.has_prefix(method, "supervisor.") do return bridge_supervisor_control_handle(request_id, method, token)
	// The desktop app's browser relay: its own control token (browser_desktop.odin).
	if strings.has_prefix(method, "desktop.") do return bridge_desktop_control_handle(request_id, method, token, params)
	rec, _, ok := caller_identity_authenticate(caller, token)
	if !ok do return bridge_local_response_error(request_id, "unauthenticated", "caller is not a current Heimdall agent (not in a live agent's process tree, or the local agent token is invalid or rotated)")
	if !bridge_local_method_allowed(method, rec.role) do return bridge_local_response_error(request_id, "forbidden", "method is not allowed for this local token role")
	if strings.has_prefix(method, "wrapper.") do return bridge_local_handle_wrapper_method(request_id, method, params, rec)
	if strings.has_prefix(method, "agent.") {
		if method != "agent.recall" && method != "agent.search" do return bridge_local_handle_agent_method(request_id, method, params, rec)
		// Opt-in recall telemetry reuses this request's start tick, so it adds
		// one clock read per query, and none while telemetry is off.
		recall_telemetry_begin()
		reply: string
		if recall_timing_enabled() {
			trace := Recall_Timing{endpoint = time.tick_since(started)}
			reply = bridge_local_handle_agent_method(request_id, method, params, rec, timing = &trace)
			recall_timing_log(trace, method, time.tick_since(started))
		} else {
			reply = bridge_local_handle_agent_method(request_id, method, params, rec)
		}
		recall_telemetry_observe(.Recall if method == "agent.recall" else .Search, started, reply)
		return reply
	}
	return bridge_local_response_error(request_id, "forbidden", "method is not allowlisted")
}

bridge_local_spoofable_params :: proc(params: string) -> bool {
	// Identity/credential fields a local caller must never set: the bridge injects
	// the caller's REAL identity (caller_identity.odin: its process, or its verified
	// token), and every agent-action handler derives the acting instance from it
	// (inst.agent_instance_id),
	// never from the request body. So these keys in the payload are spoof attempts.
	//
	// NOTE: "agent_instance_id" is intentionally NOT blocked. It is required inside
	// task targeting fields (legacy assignee_ref / reviewer_refs objects) to point at OTHER agents,
	// and the hub never treats a body-level agent_instance_id as the acting
	// identity (that always comes from caller identity). The genuine spoofing vector is
	// "sender_agent_instance_id"/"owner_user_id"/credentials, which stay blocked.
	blocked := [?]string{"owner_user_id", "sender_agent_instance_id", "hub_url", "Authorization", "authorization", "hub_token", "bridge_token", "token", "access_token"}
	for key in blocked {
		// Temp: this runs on every local request (a heap copy here leaked 9 strings per call).
		if strings.contains(params, strings.concatenate({"\"", key, "\""}, context.temp_allocator)) do return true
	}
	return false
}

bridge_local_subscribe_instance :: proc(line: string, caller: ^Caller_Conn = nil) -> (string, bool) {
	if bridge_local_extract_json_string(line, "method", "") != "wrapper.notifications.subscribe" do return "", false
	if bridge_local_extract_json_int(line, "v", 0) != 1 do return "", false
	params := bridge_local_extract_json_object(line, "params")
	if bridge_local_spoofable_params(params) do return "", false
	token := bridge_local_extract_json_string(line, "token", "")
	rec, _, ok := caller_identity_authenticate(caller, token)
	if !ok || rec.role != .Wrapper do return "", false
	return rec.agent_instance_id, rec.agent_instance_id != ""
}

bridge_wrapper_push_register_tcp :: proc(instance_id: string, socket: net.TCP_Socket) { bridge_wrapper_push_register(Bridge_Wrapper_Push_Conn{agent_instance_id=strings.clone(instance_id),kind=.TCP,tcp=socket}) }
bridge_wrapper_push_register_unix :: proc(instance_id: string, socket: local_socket.Socket) { bridge_wrapper_push_register(Bridge_Wrapper_Push_Conn{agent_instance_id=strings.clone(instance_id),kind=.Unix,unix=socket}) }
bridge_wrapper_push_register :: proc(conn: Bridge_Wrapper_Push_Conn) {
	if bridge_wrapper_push_conns == nil do bridge_wrapper_push_conns = make([dynamic]Bridge_Wrapper_Push_Conn)
	sync.mutex_lock(&bridge_wrapper_push_mutex)
	defer sync.mutex_unlock(&bridge_wrapper_push_mutex)
	for i in 0..<len(bridge_wrapper_push_conns) { if bridge_wrapper_push_conns[i].agent_instance_id == conn.agent_instance_id { bridge_wrapper_push_conns[i] = conn; return } }
	append(&bridge_wrapper_push_conns, conn)
}
bridge_wrapper_push_drop :: proc(instance_id: string) {
	if bridge_wrapper_push_conns == nil do return
	sync.mutex_lock(&bridge_wrapper_push_mutex)
	defer sync.mutex_unlock(&bridge_wrapper_push_mutex)
	for i in 0..<len(bridge_wrapper_push_conns) { if bridge_wrapper_push_conns[i].agent_instance_id == instance_id { unordered_remove(&bridge_wrapper_push_conns, i); return } }
}
bridge_wrapper_push :: proc(instance_id, json_payload: string) -> bool {
	return bridge_wrapper_push_line(instance_id, strings.concatenate({"{\"push\":\"agent_message\",\"payload\":", json_payload, "}\n"}))
}

bridge_wrapper_push_task_nudge :: proc(instance_id, json_payload: string) -> bool {
	return bridge_wrapper_push_line(instance_id, strings.concatenate({"{\"push\":\"task_nudge\",\"payload\":", json_payload, "}\n"}))
}

bridge_wrapper_push_title_nudge :: proc(instance_id, json_payload: string) -> bool {
	return bridge_wrapper_push_line(instance_id, strings.concatenate({"{\"push\":\"title_nudge\",\"payload\":", json_payload, "}\n"}))
}

bridge_wrapper_push_startup_prompt :: proc(instance_id: string) -> bool {
	return bridge_wrapper_push_line(instance_id, "{\"push\":\"startup_prompt\"}\n")
}

bridge_wrapper_push_line :: proc(instance_id, line: string) -> bool {
	if bridge_wrapper_push_conns == nil do return false
	bytes := transmute([]byte)line
	sync.mutex_lock(&bridge_wrapper_push_mutex)
	defer sync.mutex_unlock(&bridge_wrapper_push_mutex)
	for i in 0..<len(bridge_wrapper_push_conns) {
		if bridge_wrapper_push_conns[i].agent_instance_id != instance_id do continue
		ok := false
		if bridge_wrapper_push_conns[i].kind == .TCP { _, err := net.send_tcp(bridge_wrapper_push_conns[i].tcp, bytes); ok = err == nil } else { ok = local_socket.send(bridge_wrapper_push_conns[i].unix, bytes) >= 0 }
		if !ok { unordered_remove(&bridge_wrapper_push_conns, i); return false }
		return true
	}
	return false
}

bridge_local_method_allowed :: proc(method: string, role: Bridge_Local_Token_Role) -> bool {
	switch role {
	case .Wrapper:
		return method == "wrapper.startup.report" || method == "wrapper.activity.report" || method == "wrapper.liveness.ping" || method == "wrapper.exited" || method == "wrapper.notifications.subscribe" || method == "wrapper.pane_capture.result" || method == "wrapper.bootstrap.list" || method == "wrapper.bootstrap.file"
	case .Agent:
		// Agent API v2: a single allowlist driven by the unified route table
		// (see agent_api.odin). No more 400-char `||` chain.
		return stream_local_method(method) || browser_agent_local_method(method) || secure_form_local_method(method) || bridge_agent_method_allowed(method)
	}
	return false
}

bridge_local_handle_wrapper_method :: proc(request_id, method, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	if method == "wrapper.startup.report" {
		phase := bridge_local_extract_json_string(params, "phase", "startup_unknown")
		pane_id := bridge_local_extract_json_string(params, "pane_id", "")
		if pane_id != "" do bridge_runtime_update_launch_pane(rec.agent_instance_id, pane_id)
		runtime := "starting"
		// Wrapper "ready" only means the child process was launched. The agent is
		// not running from Heimdall's perspective until explicit start-success.
		if phase == "startup_failed" {
			// A startup classification from a surviving wrapper is not proof
			// that the provider exited. Preserve an already-ready runtime.
			sync.mutex_lock(&bridge_runtime_mutex)
			now := bridge_runtime_now_ms()
			inst, found := bridge_runtime_instance_snapshot_locked(rec.agent_instance_id)
			if !bridge_runtime_stop_intent_active_locked(rec.agent_instance_id, now) &&
			   (!found || (inst.stopped_intent_unix_ms == 0 && inst.process_exit.pid <= 0)) {
				if !inst.start_success_seen {
					bridge_runtime_set_status_locked(rec.agent_instance_id, "blocked", "idle", now, true, .wrapper_startup_failed)
				}
				fmt.eprintfln("agent_startup_report instance=%q phase=startup_failed action=%q", rec.agent_instance_id, "preserve_ready" if inst.start_success_seen else "blocked")
			}
			sync.mutex_unlock(&bridge_runtime_mutex)
			return bridge_local_response_data(request_id, "{\"accepted\":true}")
		}
		// A startup probe that classifies the pane as blocked (e.g. an interactive
		// prompt the wrapper could not auto-dismiss) surfaces as a distinct "blocked"
		// runtime state: active-but-not-ready, so it neither expires as stale nor
		// counts as ready. It is projected to startup_status "startup_blocked" upstream.
		if phase == "startup_blocked" do runtime = "blocked"
		if runtime == "starting" { bridge_runtime_note_wrapper_signal(rec.agent_instance_id, "idle") } else { bridge_runtime_set_status(rec.agent_instance_id, runtime, "idle") }
		return bridge_local_response_data(request_id, "{\"accepted\":true}")
	}
	if method == "wrapper.activity.report" {
		activity := bridge_local_extract_json_string(params, "status", "idle")
		// Optional source: the wrapper's harness-agnostic pane detector reports
		// source="pane_diff", which ranks above the plain wrapper heartbeat but below a
		// native agent extension. Absent/blank source keeps the legacy "wrapper" rank.
		source := bridge_local_extract_json_string(params, "source", "")
		if strings.trim_space(source) == "" {
			bridge_runtime_note_wrapper_signal(rec.agent_instance_id, activity)
		} else {
			bridge_runtime_note_agent_activity(rec.agent_instance_id, activity, source)
		}
		return bridge_local_response_data(request_id, "{\"accepted\":true}")
	}
	if method == "wrapper.liveness.ping" {
		bridge_runtime_note_wrapper_signal(rec.agent_instance_id, "idle")
		return bridge_local_response_data(request_id, "{\"accepted\":true}")
	}
	if method == "wrapper.exited" {
		// Lose the wrapper connection, not the child. The pty-host exit
		// event is the only authority for a spontaneous process exit.
		bridge_wrapper_push_drop(rec.agent_instance_id)
		return bridge_local_response_data(request_id, "{\"accepted\":true}")
	}
	if method == "wrapper.notifications.subscribe" {
		// Subscription itself is a live signal. This is the bridge-restart recovery
		// path: a ham-wrapper that outlived the bridge can reconnect with its
		// persisted wrapper token and rehydrate bridge runtime state before the next
		// liveness tick, without implying start-success.
		bridge_runtime_note_wrapper_signal(rec.agent_instance_id, "idle")
		return bridge_local_response_data(request_id, "{\"accepted\":true,\"subscribed\":true}")
	}
	if method == "wrapper.bootstrap.list" {
		// List the finished bootstrap files for THIS wrapper's instance. The
		// instance identity comes from the authenticated wrapper token, never from
		// params (spoof-guarded upstream), so there is no instance_id argument.
		list_json, ok := bridge_bootstrap_fileset_list_json(rec.agent_instance_id)
		if !ok do return bridge_local_response_error(request_id, "not_found", "no bootstrap file set is published for this instance")
		return bridge_local_response_data(request_id, list_json)
	}
	if method == "wrapper.bootstrap.file" {
		// Return one finished file (content included) by file_id for THIS wrapper's
		// instance.
		file_id := bridge_local_extract_json_string(params, "file_id", "")
		if strings.trim_space(file_id) == "" do return bridge_local_response_error(request_id, "bad_request", "file_id is required")
		file_json, ok := bridge_bootstrap_fileset_file_json(rec.agent_instance_id, file_id)
		if !ok do return bridge_local_response_error(request_id, "not_found", "unknown bootstrap file_id for this instance")
		return bridge_local_response_data(request_id, file_json)
	}
	if method == "wrapper.pane_capture.result" {
		command_id := bridge_local_extract_json_string(params,"command_id","")
		req_id := bridge_local_extract_json_string(params,"pane_capture_request_id","")
		pending,pending_ok := bridge_pane_capture_remove_pending(command_id, req_id)
		if !pending_ok do return bridge_local_response_error(request_id,"not_found","pane capture request is no longer pending")
		ok := strings.contains(params,"\"ok\":true")
		line_count := bridge_local_extract_json_int(params,"line_count",0)
		truncated := strings.contains(params,"\"truncated\":true")
		if ok {
			output := bridge_local_extract_json_string(params,"output","")
			bridge_pane_capture_enqueue_result(bridge_pane_capture_result_json(pending,true,"","",output,line_count,truncated), command_id)
		} else {
			error_code := bridge_local_extract_json_string(params,"error_code","capture_failed")
			message := bridge_local_extract_json_string(params,"message","")
			bridge_pane_capture_enqueue_result(bridge_pane_capture_result_json(pending,false,error_code,message,"",line_count,truncated), command_id)
		}
		return bridge_local_response_data(request_id,"{\"accepted\":true}")
	}
	return bridge_local_response_error(request_id, "forbidden", "wrapper method is not allowlisted")
}

bridge_local_handle_agent_method :: proc(request_id, method, params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch = bridge_hub_http_send, timing: ^Recall_Timing = nil) -> string {
	if stream_local_method(method) do return stream_local_call(request_id, method, params, rec)
	if browser_agent_local_method(method) do return browser_agent_local_call(request_id, method, params, rec)
	if secure_form_local_method(method) do return secure_form_local_call(request_id, method, params, rec)
	bridge_runtime_touch_liveness(rec.agent_instance_id)
	if method == "agent.activity.report" {
		activity := bridge_local_extract_json_string(params, "status", "unknown")
		source := bridge_local_extract_json_string(params, "source", "agent_extension")
		bridge_runtime_note_agent_activity(rec.agent_instance_id, activity, source)
		if inst, got := bridge_runtime_instance_snapshot(rec.agent_instance_id); got {
			b := strings.builder_make()
			strings.write_string(&b, "{\"accepted\":true,\"agent_instance_id\":\""); bridge_runtime_write_json_string(&b, inst.agent_instance_id)
			strings.write_string(&b, "\",\"runtime_status\":\""); bridge_runtime_write_json_string(&b, inst.runtime_status)
			strings.write_string(&b, "\",\"activity_status\":\""); bridge_runtime_write_json_string(&b, inst.activity_status)
			strings.write_string(&b, "\",\"activity_source\":\""); bridge_runtime_write_json_string(&b, inst.activity_source)
			strings.write_string(&b, "\",\"state_seq\":"); strings.write_string(&b, fmt.tprintf("%d", inst.state_seq))
			strings.write_string(&b, "}")
			return bridge_local_response_data(request_id, strings.to_string(b))
		}
		return bridge_local_response_data(request_id, "{\"accepted\":true}")
	}
	if method == "agent.extension.event" || method == "agent.extension.status" {
		// ham.ext.v1 ingest: identity is rec (token-verified), never the payload.
		return bridge_ext_handle_rpc(request_id, method, params, rec)
	}
	if method == "agent.extension.permission.cancel" {
		return bridge_ext_permission_cancel_rpc(request_id, params, rec)
	}
	if method == "agent.extension.permission" {
		// Blocking: relays a ham.ext.v1 permission.request to the hub and waits for
		// the user's allow/deny; "none" on timeout (the provider prompts in its TUI).
		return bridge_ext_permission_handle_rpc(request_id, params, rec)
	}
	if method == "agent.permission.request" {
		// Blocking: registers the request, mirrors it to the wrapper/UI push channel,
		// and waits for a decision (or fail-safe deny on timeout).
		decision, reason := bridge_permission_handle_request(rec.agent_instance_id, params)
		b := strings.builder_make()
		strings.write_string(&b, "{\"request_id\":\""); bridge_local_write_json_string(&b, bridge_local_extract_json_string(params, "request_id", ""))
		strings.write_string(&b, "\",\"decision\":\""); bridge_local_write_json_string(&b, decision)
		strings.write_string(&b, "\",\"reason\":\""); bridge_local_write_json_string(&b, reason)
		strings.write_string(&b, "\"}")
		return bridge_local_response_data(request_id, strings.to_string(b))
	}
	if method == "agent.permission.reply" {
		// Local resolution path: a wrapper/UI at the TTY answers an outstanding
		// permission request for this instance. The caller is identified as the agent
		// itself, so it may only refuse or withdraw: an allow (or ask) comes from the
		// user's device (sealed permission_decision), never from the agent it gates.
		req_id := bridge_local_extract_json_string(params, "request_id", "")
		decision := bridge_local_extract_json_string(params, "decision", "deny")
		reason := bridge_local_extract_json_string(params, "reason", "")
		if !bridge_permission_local_reply_allowed(decision) {
			return bridge_local_response_error(request_id, "forbidden", "an agent cannot approve its own permission request")
		}
		resolved := bridge_permission_resolve(rec.agent_instance_id, req_id, decision, reason)
		b := strings.builder_make()
		strings.write_string(&b, "{\"accepted\":"); strings.write_string(&b, "true" if resolved else "false")
		strings.write_string(&b, ",\"request_id\":\""); bridge_local_write_json_string(&b, req_id)
		strings.write_string(&b, "\"}")
		return bridge_local_response_data(request_id, strings.to_string(b))
	}
	if method == "agent.rest.request" {
		if strings.trim_space(rec.instance_token) == "" do return bridge_local_response_error(request_id, "unavailable", "Bridge-held instance token is unavailable")
		relay := bridge_local_relay_rest_request(params, rec, fetch)
		defer delete(relay.body)
		if !relay.ok do return bridge_local_relay_failure(request_id, "Hub REST relay failed", relay)
		if relay.status < 200 || relay.status >= 300 do return bridge_local_response_error(request_id, "hub_error", relay.body)
		if strings.trim_space(relay.body) == "" do return bridge_local_response_data(request_id, "{}")
		return bridge_local_response_data(request_id, relay.body)
	}
	if method == "agent.start_success" {
		accepted, newly_ready := bridge_startup_accept(rec, bridge_runtime_now_ms())
		if !accepted do return bridge_local_response_error(request_id, "stale_launch", "Startup signal does not belong to an active launch")
		if newly_ready do bridge_rollover_on_start_success(rec.agent_instance_id)
		bridge_startup_worker_ensure_started()
		key := bridge_startup_receipt_key(rec)
        defer delete(key)
        budget := bridge_retry_status(key)
        if budget.state == .Waiting_Repair || budget.state == .Exhausted || budget.state == .Cancelled {
            return bridge_local_response_error(request_id, "startup_reconciliation_stopped", fmt.tprintf("Startup reconciliation %v after %d attempts (code=%v class=%v)", budget.state, budget.attempts, budget.code, budget.class))
        }
        return bridge_local_response_data(request_id, fmt.tprintf("{{\"accepted\":true,\"reconcile\":\"%v\",\"attempts\":%d}}", budget.state, budget.attempts))
	}

	if method == "agent.chat.send" {
		// T6: during a context rollover the agent's self-addressed send is its
		// previous_context handoff; it is persisted (T5), never relayed as chat.
		if response, handled := bridge_rollover_intercept_chat_send(request_id, params, rec); handled do return response
	}

	// Agent API v2: everything else resolves through the single route table.
	route := bridge_agent_route(method, params)
	// REQ-TTU-8: the usage spent under the current claim reaches the hub before
	// a verb that changes it. Best effort and bounded; the outcome never
	// affects the verb (extension_token_flush.odin).
	if (route.kind == .Local || route.kind == .Envelope) && bridge_token_flush_method(method) {
		_ = bridge_token_flush_before_verb(rec.agent_instance_id)
	}
	if route.kind == .Local {
		return bridge_local_handle_agent_local_op(request_id, route.local_op, params, rec, fetch, timing)
	}
	if route.kind == .Envelope {
		if strings.trim_space(rec.instance_token) == "" do return bridge_local_response_error(request_id, "unavailable", "Bridge-held instance token is unavailable")
		if !sync.atomic_load(&bridge_hub_runtime_up) do return bridge_local_response_error(request_id, "hub_unreachable", "Hub is unreachable; the request was not sent")
		eff_params := bridge_agent_rewrite_params(method, params)
		if method == "agent.memory.propose" {
			sealed, valid := bridge_seal_memory_proposal(eff_params)
			if !valid do return bridge_local_response_error(request_id, "memory_proposal_not_sealed", "Memory proposal fields must be strings and the Bridge vault must be available to seal them")
			eff_params = sealed
		}
		relay := bridge_local_relay_agent_envelope_via(route.path, method, eff_params, rec, httpc.LONG_TRANSFER_TIMEOUT_MS, fetch)
		defer delete(relay.body)
		if !relay.ok do return bridge_local_relay_failure(request_id, "Hub relay failed", relay)
		if relay.status < 200 || relay.status >= 300 do return bridge_local_response_error(request_id, "hub_error", relay.body)
		if method == "agent.memory.propose" {
			data := bridge_memory_proposal_hints(relay.body, rec, fetch)
			return bridge_local_response_data(request_id, data)
		}
		if method == "agent.chat.send" && route.path[len(route.path)-1] == "send-to-user" do bridge_hint_note_reply(rec.agent_instance_id)
		bridge_report_memory_write_citations(method, eff_params, relay, instance_id = rec.agent_instance_id)
		if method == "agent.channel.read" do bridge_bot_note_read(rec.agent_instance_id, relay.body, bridge_runtime_now_ms())
		if method == "agent.channel.send" do bridge_bot_note_reply(rec.agent_instance_id, bridge_runtime_now_ms())
		if strings.trim_space(relay.body) == "" do return bridge_local_response_data(request_id, "{}")
		// F6: an agent reads only sealed message bodies when the account has a vault.
		if method == "agent.chat.read" do return bridge_local_response_data(request_id, bridge_chat_read_refuse_unsealed(relay.body))
		// F11: task prose and bot channel messages follow the same per-field policy.
		if bridge_agent_read_policy_applies(method) do return bridge_local_response_data(request_id, bridge_agent_read_apply_policy(relay.body))
		return bridge_local_response_data(request_id, relay.body)
	}
	if route.kind == .Raw {
		if strings.trim_space(rec.instance_token) == "" do return bridge_local_response_error(request_id, "unavailable", "Bridge-held instance token is unavailable")
		if !sync.atomic_load(&bridge_hub_runtime_up) do return bridge_local_response_error(request_id, "hub_unreachable", "Hub is unreachable; the request was not sent")
		body := ""
		if route.send_body { body = strings.trim_space(route.body if route.body != "" else params); if body == "" do body = "{}" }
		relay := bridge_local_relay_raw(route.http_method, route.path, route.query, body, rec, bridge_agent_relay_stall_ms(method))
		if !relay.ok do return bridge_local_relay_failure(request_id, "Hub relay failed", relay)
		if relay.status < 200 || relay.status >= 300 do return bridge_local_response_error(request_id, "hub_error", relay.body)
		if strings.trim_space(relay.body) == "" do return bridge_local_response_data(request_id, "{}")
		return bridge_local_response_data(request_id, relay.body)
	}
	if route.kind == .Bad_Request {
		// Method is known but required params are missing — return the specific
		// "which params are needed" message instead of a confusing wrong-shape body.
		return bridge_local_response_error(request_id, "bad_request", route.message)
	}
	// .Unknown: method not in the allowlist.
	return bridge_local_response_error(request_id, "bad_request", strings.concatenate({"unknown or malformed agent method: ", method}))
}

// BRIDGE_EVENTS_LONG_POLL_STALL_MS is the stall guard for agent.events.next:
// the hub may stay silent for the whole long poll (contracts: wait_ms <= 30 s)
// plus its bounded overhead (eventinbox.NEXT_OVERHEAD_BUDGET, 2 s, plus at most
// two NATS requests of 1 s already in flight: 34 s worst case), so 30 s + 15 s
// margin. Every other relayed call keeps the 20 s DEFAULT_STALL_TIMEOUT_MS.
BRIDGE_EVENTS_LONG_POLL_STALL_MS :: 30_000 + 15_000

// The Hub answers a force stop once the Bridge has proved the exit, and waits up to
// 35 s for that (agent.FORCE_RESET_WAIT_MS).
BRIDGE_FORCE_RESET_STALL_MS :: 35_000 + 10_000

// bridge_agent_relay_stall_ms is the stall guard for one relayed agent method:
// only long-poll and force-stop methods may legitimately send no bytes for more than 20 s.
bridge_agent_relay_stall_ms :: proc(method: string) -> int {
	if method == "agent.events.next" do return BRIDGE_EVENTS_LONG_POLL_STALL_MS
	if method == "agent.agents.instance_force_stop" || method == "agent.agents.instance_force_restart" do return BRIDGE_FORCE_RESET_STALL_MS
	return httpc.DEFAULT_STALL_TIMEOUT_MS
}

// bridge_local_relay_failure answers a relay that got no HTTP response. The
// message names the transport cause (timed out, connect failed, ...) so an
// agent can tell a slow hub from an unreachable one; the code stays
// retryable_unavailable because the request may have been sent.
bridge_local_relay_failure :: proc(request_id, prefix: string, relay: Bridge_Local_Relay_Result) -> string {
	cause := "request was not sent (invalid relay parameters)"
	if relay.err != .None do cause = httpc.error_string(relay.err)
	return bridge_local_response_error(request_id, "retryable_unavailable", fmt.tprintf("%s: %s", prefix, cause))
}

// bridge_local_relay_agent_envelope wraps params in the agent-actions envelope
// {method, agent_instance_id, params} and POSTs it, with AC-5 retry. params must
// be a JSON object (or empty): it is parsed, never spliced, so an agent cannot
// smuggle extra envelope keys into the request. The stall guard follows the
// method (bridge_agent_relay_stall_ms), so every caller of a long-poll method
// gets the longer guard. The signature is shared with test relay hooks.
bridge_local_relay_agent_envelope :: proc(path: []string, method, params: string, rec: Bridge_Local_Agent_Token_Record, timeout_ms: int = httpc.LONG_TRANSFER_TIMEOUT_MS) -> Bridge_Local_Relay_Result {
	return bridge_local_relay_agent_envelope_via(path, method, params, rec, timeout_ms, bridge_hub_http_send)
}

// bridge_local_relay_agent_envelope_via is the envelope relay over an
// injectable transport (tests fake the hub with it).
bridge_local_relay_agent_envelope_via :: proc(path: []string, method, params: string, rec: Bridge_Local_Agent_Token_Record, timeout_ms: int, fetch: Bridge_Hub_Fetch, attempts := BRIDGE_RETRY_MAX_ATTEMPTS) -> Bridge_Local_Relay_Result {
	envelope, valid := bridge_local_agent_relay_envelope(method, params, rec.agent_instance_id)
	if !valid do return bridge_local_relay_invalid_params()
	if !bridge_task_prose_sealed(method, envelope.params) do return bridge_task_prose_relay_refusal()
	credential := bridge_credential_snapshot()
	defer delete(credential)
	headers := [?]httpc.Header{httpc.bearer(credential), {name = "X-Heimdall-Instance-Token", value = rec.instance_token}}
	resp, err := bridge_http_request_retry({
		method = .POST, url = bridge_hub_url(), path = path, headers = headers[:],
		body = httpc.json_body(envelope), timeout_ms = timeout_ms,
		connect_timeout_ms = httpc.DEFAULT_TIMEOUT_MS, stall_timeout_ms = bridge_agent_relay_stall_ms(method),
	}, max_attempts = attempts, fetch = fetch)
	defer httpc.response_destroy(&resp)
	return bridge_local_relay_result(resp, err)
}

// bridge_local_relay_raw issues a direct REST call with the instance token
// header, with AC-5 retry. body is the agent's own JSON params, forwarded
// verbatim for writes ("" = no body).
bridge_local_relay_raw :: proc(http_method: httpc.Method, path: []string, query: []httpc.Query_Param, body: string, rec: Bridge_Local_Agent_Token_Record, stall_ms := httpc.DEFAULT_STALL_TIMEOUT_MS) -> Bridge_Local_Relay_Result {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	headers := [?]httpc.Header{httpc.bearer(credential), {name = "X-Heimdall-Instance-Token", value = rec.instance_token}}
	req := httpc.Request{
		method = http_method, url = bridge_hub_url(), path = path, query = query, headers = headers[:],
		timeout_ms = httpc.LONG_TRANSFER_TIMEOUT_MS, connect_timeout_ms = httpc.DEFAULT_TIMEOUT_MS,
		stall_timeout_ms = stall_ms,
	}
	if body != "" do req.body = httpc.relay_json_body(body)
	resp, err := bridge_http_request_retry(req)
	defer httpc.response_destroy(&resp)
	return bridge_local_relay_result(resp, err)
}

// bridge_local_relay_rest_request forwards agent.rest.request: the agent names
// an HTTP method, an origin-form hub target ("/api/v1/...?...") and an optional
// JSON body. The target is validated by httpc (relay_target) and resolved under
// the hub base URL; it is never concatenated here.
bridge_local_relay_rest_request :: proc(params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch = bridge_hub_http_send) -> Bridge_Local_Relay_Result {
	http_method := bridge_local_extract_json_string(params, "http_method", "")
	if http_method == "" do http_method = bridge_local_extract_json_string(params, "method", "POST")
	method, method_ok := httpc.method_parse(http_method)
	if !method_ok do return Bridge_Local_Relay_Result{status = 0, ok = false}
	path := bridge_local_extract_json_string(params, "path", "")
	if path == "" do return Bridge_Local_Relay_Result{status = 0, ok = false}
	body := bridge_local_extract_json_string(params, "body", "")
	if body == "" do body = bridge_local_extract_json_object(params, "body")
	if body == "{}" && !strings.contains(params, "\"body\"") do body = ""
	if method != .GET && method != .HEAD && !bridge_task_prose_rest_sealed(path, body) do return bridge_task_prose_relay_refusal()

	credential := bridge_credential_snapshot()
	defer delete(credential)
	headers := [?]httpc.Header{httpc.bearer(credential), {name = "X-Heimdall-Instance-Token", value = rec.instance_token}}
	req := httpc.Request{
		method = method, url = bridge_hub_url(), relay_target = path, headers = headers[:],
		timeout_ms = httpc.LONG_TRANSFER_TIMEOUT_MS, connect_timeout_ms = httpc.DEFAULT_TIMEOUT_MS,
		stall_timeout_ms = httpc.DEFAULT_STALL_TIMEOUT_MS,
	}
	if body != "" && method != .GET && method != .HEAD do req.body = httpc.relay_json_body(body)
	// Like the envelope relays: a 429 (budgets) is retried after the Hub's
	// retry_after_ms; a POST is never repeated after it may have been applied.
	resp, err := bridge_http_request_retry(req, fetch = fetch)
	defer httpc.response_destroy(&resp)
	return bridge_local_relay_result(resp, err)
}

// bridge_local_relay_result copies what the local RPC answer needs (the body is
// a heap clone owned by the caller, as before).
bridge_local_relay_result :: proc(resp: httpc.Response, err: httpc.Error) -> Bridge_Local_Relay_Result {
	if err != .None do return Bridge_Local_Relay_Result{status = 0, ok = false, err = err}
	return Bridge_Local_Relay_Result{status = resp.status, body = strings.clone(httpc.text(resp)), ok = true}
}

// bridge_local_relay_invalid_params answers an envelope whose params are not a
// JSON object without contacting the hub.
bridge_local_relay_invalid_params :: proc() -> Bridge_Local_Relay_Result {
	return Bridge_Local_Relay_Result{status = 400, ok = true, body = strings.clone(`{"error":{"code":"validation_failed","message":"params must be a JSON object"}}`)}
}

// Bridge_Agent_Relay_Envelope is the agent-actions request body.
Bridge_Agent_Relay_Envelope :: struct {
	method:            string     `json:"method"`,
	agent_instance_id: string     `json:"agent_instance_id"`,
	params:            json.Value `json:"params"`,
}

// bridge_local_agent_relay_envelope parses params (a JSON object, "" = {}) into
// the envelope. The parsed value is temp-allocated.
bridge_local_agent_relay_envelope :: proc(method, params, agent_instance_id: string) -> (Bridge_Agent_Relay_Envelope, bool) {
	value: json.Value = json.Object{}
	if text := strings.trim_space(params); text != "" {
		parsed, perr := json.parse_string(text, .JSON, parse_integers = true, allocator = context.temp_allocator)
		if perr != .None do return {}, false
		if _, is_object := parsed.(json.Object); !is_object do return {}, false
		value = parsed
	}
	return Bridge_Agent_Relay_Envelope{method = method, agent_instance_id = agent_instance_id, params = value}, true
}

// bridge_local_agent_relay_body renders the envelope as JSON text (tests and
// logs); "" when params is not a JSON object.
bridge_local_agent_relay_body :: proc(method, params, agent_instance_id: string) -> string {
	envelope, valid := bridge_local_agent_relay_envelope(method, params, agent_instance_id)
	if !valid do return ""
	data, err := json.marshal(envelope, allocator = context.allocator)
	if err != nil do return ""
	return string(data)
}

bridge_local_response_data :: proc(id, data_json: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{\"v\":1,\"id\":\"")
	bridge_local_write_json_string(&b, id)
	strings.write_string(&b, "\",\"ok\":true,\"data\":")
	if strings.trim_space(data_json) == "" {
		strings.write_string(&b, "{}")
	} else {
		strings.write_string(&b, data_json)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

bridge_local_response_error :: proc(id, code, message: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{\"v\":1,\"id\":\"")
	bridge_local_write_json_string(&b, id)
	strings.write_string(&b, "\",\"ok\":false,\"error\":{\"code\":\"")
	bridge_local_write_json_string(&b, code)
	strings.write_string(&b, "\",\"message\":\"")
	bridge_local_write_json_string(&b, message)
	strings.write_string(&b, "\"}}")
	return strings.to_string(b)
}

// bridge_local_free_extracted frees a bridge_local_extract_json_string result (an empty
// result may be the unallocated fallback).
bridge_local_free_extracted :: proc(s: string) {
	if len(s) > 0 do delete(s)
}

bridge_local_extract_json_string :: proc(json, key, fallback: string, allocator := context.allocator) -> string {
	return jsonx.extract_string(json, key, fallback, false, allocator)
}

bridge_local_extract_json_object :: proc(json, key: string, allocator := context.allocator) -> string {
	res, ok := jsonx.extract_raw_object(json, key, false, allocator)
	if !ok do return "{}"
	return res
}

bridge_local_extract_json_bool :: proc(json, key: string, default: bool) -> bool {
	return jsonx.extract_bool(json, key, default)
}

bridge_local_extract_json_int :: proc(json, key: string, default: int) -> int {
	return jsonx.extract_int(json, key, default)
}

bridge_local_json_escaped :: proc(value: string) -> string {
	b := strings.builder_make()
	bridge_local_write_json_string(&b, value)
	return strings.to_string(b)
}

bridge_local_write_json_string :: proc(builder: ^strings.Builder, value: string) {
	logged_ctrl := false
	for i in 0..<len(value) {
		ch := value[i]
		switch ch {
		case '"': strings.write_string(builder, "\\\"")
		case '\\': strings.write_string(builder, "\\\\")
		case '\n': strings.write_string(builder, "\\n")
		case '\r': strings.write_string(builder, "\\r")
		case '\t': strings.write_string(builder, "\\t")
		case:
			if ch < 32 {
				if !logged_ctrl {
					fmt.eprintln("bridge_local_write_json_string: escaping control char(s); first=", fmt.tprintf("\\u%04x", u32(ch)), "in payload len=", len(value))
					logged_ctrl = true
				}
				strings.write_string(builder, fmt.tprintf("\\u%04x", u32(ch)))
			} else {
				strings.write_byte(builder, ch)
			}
		}
	}
}
