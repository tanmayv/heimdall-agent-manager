#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// Sandbox agent channels (docs/specs/sandboxed-agents.md §5.3; S1 findings).
//
// Each sandboxed instance gets ONE pre-connected socket. The bridge keeps one end
// here; the launcher (M1.2) passes the other to the box with
// `podman run --preserve-fds`. Requests on the channel are identified purely by
// the channel (Caller_Conn.transport == .Channel) and pass the deny-by-default
// capability profile below BEFORE any routing. No socket file exists, so a
// same-UID process cannot connect as the instance, and SELinux's container_t ->
// connectto denial does not apply (S1 check 2).

// SANDBOX_CHANNEL_MAX_IN_FLIGHT bounds the threads one untrusted box can make the
// bridge run at once; above it a request is answered `busy` immediately.
SANDBOX_CHANNEL_MAX_IN_FLIGHT :: 16

Sandbox_Channel :: struct {
	instance_id, token_hash, chain_id, project_id: string, // heap-owned
	sock:      local_socket.Socket,
	writer:    sandboxchan.Writer,
	// Tunnel streams (egress proxy, model endpoint; M1.5) share the channel.
	mux:       sandboxchan.Mux,
	boundary:  ^Sandbox_Boundary, // the launch's routes out; nil = none (all refused)
	closed:    bool, // registry mutex
	// `ham-ctl browser` (agent.browser.*): the target key the user's browser
	// decision was given under, kept for this launch ("" = not granted). Heap;
	// registry mutex. browser_ask serialises the question, so commands sent
	// together raise one card.
	browser_grant_key: string,
	browser_ask:       sync.Mutex,
	// refs: the reader thread plus every in-flight request. The socket is closed
	// and the struct freed only when the last one drops, so a late reply can
	// never be written to a reused fd number (it fails on writer.closed).
	refs:      int,
	in_flight: int,
}

@(private = "file")
sandbox_channels_mutex: sync.Mutex
@(private = "file")
sandbox_channels: map[string]^Sandbox_Channel

// The serving thread's channel caller, for code below the dispatcher that must
// behave differently for a box (bridge_sandbox_request_is_channel).
@(thread_local, private = "file")
sandbox_channel_current_request: bool

bridge_sandbox_request_is_channel :: proc() -> bool {
	return sandbox_channel_current_request
}

@(private = "file")
sandbox_channel_release :: proc(ch: ^Sandbox_Channel) {
	if sync.atomic_sub(&ch.refs, 1) != 1 do return
	local_socket.close(ch.sock)
	sandboxchan.mux_destroy(&ch.mux)
	bridge_sandbox_boundary_release(ch.boundary)
	heap := runtime.heap_allocator()
	delete(ch.instance_id, heap); delete(ch.token_hash, heap); delete(ch.chain_id, heap); delete(ch.project_id, heap)
	delete(ch.browser_grant_key, heap)
	free(ch, heap)
}

// sandbox_channel_retire stops a channel: no more writes, the reader sees EOF.
// The fd stays open until the last reference drops. Registry mutex held.
@(private = "file")
sandbox_channel_retire_locked :: proc(ch: ^Sandbox_Channel) {
	ch.closed = true
	// Shut the socket down FIRST: a serve thread blocked in send (a box that
	// stopped reading) then fails and releases the writer mutex, so taking it
	// below never waits on the box while the registry mutex is held.
	local_socket.shutdown(ch.sock, .Both)
	sandboxchan.writer_close(&ch.writer)
	sandboxchan.mux_fail_all(&ch.mux)
}

// bridge_sandbox_channel_open creates the channel for one launch of instance_id
// (token_hash = that launch's agent token hash) and returns the box's end, which
// the caller passes to the container and then closes. Opening a channel for an
// instance retires its previous one (a superseded launch keeps nothing).
bridge_sandbox_channel_open :: proc(instance_id, token_hash, chain_id, project_id: string, boundary: ^Sandbox_Boundary = nil) -> (box_end: local_socket.Socket, ok: bool) {
	if instance_id == "" || token_hash == "" do return local_socket.INVALID_SOCKET, false
	bridge_end, box, paired := local_socket.pair()
	if !paired do return local_socket.INVALID_SOCKET, false
	if !bridge_sandbox_channel_adopt(bridge_end, instance_id, token_hash, chain_id, project_id, boundary) {
		local_socket.close(bridge_end)
		local_socket.close(box)
		return local_socket.INVALID_SOCKET, false
	}
	return box, true
}

// bridge_sandbox_channel_adopt makes an already connected socket the channel of
// one launch of instance_id (the wrapper's own bridge connection, which the box
// inherits as fd 3). The channel owns the socket from here on.
// boundary (may be nil) is retained by the channel.
bridge_sandbox_channel_adopt :: proc(sock: local_socket.Socket, instance_id, token_hash, chain_id, project_id: string, boundary: ^Sandbox_Boundary = nil) -> bool {
	if instance_id == "" || token_hash == "" do return false
	// Heap-owned: the channel outlives the caller's context and is freed by
	// whichever thread drops the last reference.
	heap := runtime.heap_allocator()
	ch := new(Sandbox_Channel, heap)
	ch.instance_id = strings.clone(instance_id, heap)
	ch.token_hash = strings.clone(token_hash, heap)
	ch.chain_id = strings.clone(chain_id, heap)
	ch.project_id = strings.clone(project_id, heap)
	ch.sock = sock
	ch.writer = sandboxchan.Writer{sock = sock}
	sandboxchan.mux_init(&ch.mux, &ch.writer, accept_opens = true)
	bridge_sandbox_boundary_retain(boundary)
	ch.boundary = boundary
	ch.refs = 1 // the reader
	sync.mutex_lock(&sandbox_channels_mutex)
	if sandbox_channels == nil do sandbox_channels = make(map[string]^Sandbox_Channel, heap)
	if old, exists := sandbox_channels[ch.instance_id]; exists {
		sandbox_channel_retire_locked(old)
		// The map key is the old channel's string: drop it before inserting ours.
		delete_key(&sandbox_channels, ch.instance_id)
	}
	sandbox_channels[ch.instance_id] = ch
	sync.mutex_unlock(&sandbox_channels_mutex)
	thread.run_with_poly_data(ch, bridge_sandbox_channel_reader)
	return true
}

// bridge_sandbox_channel_close ends an instance's channel (stop, destroy).
bridge_sandbox_channel_close :: proc(instance_id: string) {
	sync.mutex_lock(&sandbox_channels_mutex)
	defer sync.mutex_unlock(&sandbox_channels_mutex)
	if ch, exists := sandbox_channels[instance_id]; exists {
		sandbox_channel_retire_locked(ch)
		delete_key(&sandbox_channels, instance_id)
	}
}

// bridge_sandbox_channel_scope returns the chain and project the channel was
// opened for (the scope recall/search are confined to).
bridge_sandbox_channel_scope :: proc(instance_id, token_hash: string) -> (chain_id, project_id: string, ok: bool) {
	sync.mutex_lock(&sandbox_channels_mutex)
	defer sync.mutex_unlock(&sandbox_channels_mutex)
	ch, exists := sandbox_channels[instance_id]
	if !exists || ch.closed || ch.token_hash != token_hash do return "", "", false
	return strings.clone(ch.chain_id, context.temp_allocator), strings.clone(ch.project_id, context.temp_allocator), true
}

// bridge_sandbox_channel_method_enabled: the channel's launch profile enables
// method (one of SANDBOX_CHANNEL_OPTIONAL_METHODS listed in ham_ctl.allow). The
// profile is the bridge's copy from the host checkout; nothing the box sends
// can change it. Lock order: channels mutex, then the boundary's.
bridge_sandbox_channel_method_enabled :: proc(instance_id, token_hash, method: string) -> bool {
	sync.mutex_lock(&sandbox_channels_mutex)
	defer sync.mutex_unlock(&sandbox_channels_mutex)
	ch, exists := sandbox_channels[instance_id]
	if !exists || ch.closed || ch.token_hash != token_hash do return false
	return bridge_sandbox_method_enabled(ch.boundary, method)
}

// bridge_sandbox_channel_live: the instance has an open channel.
bridge_sandbox_channel_live :: proc(instance_id: string) -> bool {
	sync.mutex_lock(&sandbox_channels_mutex)
	defer sync.mutex_unlock(&sandbox_channels_mutex)
	ch, exists := sandbox_channels[instance_id]
	return exists && !ch.closed
}

Sandbox_Channel_Request :: struct {
	ch:        ^Sandbox_Channel,
	stream_id: u32,
	line:      string, // heap-owned
}

@(private = "file")
bridge_sandbox_channel_reader :: proc(ch: ^Sandbox_Channel) {
	heap := runtime.heap_allocator()
	for {
		stream_id, payload, ok := sandboxchan.read_frame(ch.sock, heap, sandboxchan.MAX_REQUEST_BYTES)
		if !ok do break
		if sandboxchan.is_tunnel(stream_id) {
			st, kind := sandboxchan.mux_dispatch(&ch.mux, stream_id, payload, heap)
			delete(payload, heap)
			if st != nil {
				// A new egress/model stream: served on its own thread, holding a
				// channel reference (bounded by the mux's stream limit).
				t := new(Sandbox_Tunnel_Serve, heap)
				t^ = {ch = ch, st = st, kind = kind}
				sync.atomic_add(&ch.refs, 1)
				thread.run_with_poly_data(t, bridge_sandbox_tunnel_serve)
			}
			continue
		}
		if sync.atomic_add(&ch.in_flight, 1) >= SANDBOX_CHANNEL_MAX_IN_FLIGHT {
			sync.atomic_sub(&ch.in_flight, 1)
			id := bridge_local_extract_json_string(payload, "id", "")
			busy := bridge_local_response_error(id, "busy", "too many concurrent sandbox requests")
			bridge_local_free_extracted(id)
			_ = sandboxchan.write_frame(&ch.writer, stream_id, busy)
			delete(busy)
			delete(payload, heap)
			continue
		}
		req := new(Sandbox_Channel_Request, heap)
		req^ = {ch = ch, stream_id = stream_id, line = payload}
		sync.atomic_add(&ch.refs, 1)
		// One thread per request (bounded above): a long poll on one stream never
		// blocks another, as with one connection per call today.
		thread.run_with_poly_data(req, bridge_sandbox_channel_serve_one)
	}
	// Drop the registry entry if it is still this channel, then the reader's ref.
	sync.mutex_lock(&sandbox_channels_mutex)
	if cur, exists := sandbox_channels[ch.instance_id]; exists && cur == ch {
		sandbox_channel_retire_locked(ch)
		delete_key(&sandbox_channels, ch.instance_id)
	}
	sync.mutex_unlock(&sandbox_channels_mutex)
	sandbox_channel_release(ch)
}

@(private = "file")
bridge_sandbox_channel_serve_one :: proc(req: ^Sandbox_Channel_Request) {
	heap := runtime.heap_allocator()
	defer {
		delete(req.line, heap)
		sync.atomic_sub(&req.ch.in_flight, 1)
		sandbox_channel_release(req.ch)
		free(req, heap)
	}
	conn := Caller_Conn{transport = .Channel, channel_instance = req.ch.instance_id, channel_token_hash = req.ch.token_hash}
	defer caller_conn_destroy(&conn)
	sandbox_channel_current_request = true
	defer sandbox_channel_current_request = false
	if sandbox_channel_serve_hook != nil do sandbox_channel_serve_hook()
	reply := bridge_local_endpoint_handle_jsonl_line(req.line, &conn)
	defer delete(reply)
	_ = bridge_sandbox_channel_reply(req.ch, req.stream_id, reply)
}

Sandbox_Tunnel_Serve :: struct {
	ch:   ^Sandbox_Channel,
	st:   ^sandboxchan.Tunnel_Stream,
	kind: string, // heap
}

@(private = "file")
bridge_sandbox_tunnel_serve :: proc(t: ^Sandbox_Tunnel_Serve) {
	heap := runtime.heap_allocator()
	defer {
		sandboxchan.stream_release(t.st)
		sandbox_channel_release(t.ch)
		delete(t.kind, heap)
		free(t, heap)
		free_all(context.temp_allocator)
	}
	switch t.kind {
	case sandboxchan.TUNNEL_KIND_EGRESS:
		bridge_sandbox_egress_serve(t.ch, t.st)
	case sandboxchan.TUNNEL_KIND_MODEL:
		bridge_sandbox_model_serve(t.ch, t.st)
	case sandboxchan.TUNNEL_KIND_BROWSER:
		bridge_sandbox_local_serve(t.ch, t.st, SANDBOX_BROWSER_RESOURCE, SANDBOX_BROWSER_TARGET, "127.0.0.1", int(browser_proxy_bound_port()))
	case:
		if strings.has_prefix(t.kind, sandboxchan.TUNNEL_KIND_SERVICE_PREFIX) {
			name := t.kind[len(sandboxchan.TUNNEL_KIND_SERVICE_PREFIX):]
			host, port, declared := bridge_sandbox_service_lookup(t.ch.boundary, name)
			if !declared {
				sandboxchan.stream_reset(t.st)
				bridge_sandbox_channel_event(t.ch, "capability_refused", "refused", fmt.tprintf("service %q is not declared in .ninjy/sandbox.json services", name))
				return
			}
			// The target (card, key) names the address too: a remembered allow does
			// not follow the name if the policy later points it elsewhere.
			bridge_sandbox_local_serve(t.ch, t.st, "service", fmt.tprintf("%s (%s:%d)", name, host, port), host, port)
			return
		}
		sandboxchan.stream_reset(t.st)
		bridge_sandbox_channel_event(t.ch, "egress_deny", "deny", "tunnel stream of an unknown kind refused")
	}
}

// bridge_sandbox_channel_event reports a boundary event for the channel's instance.
// Refusals (any decision but allow/ok) pass a per-box rate gate; the dropped
// ones are reported as one summary event once the minute rolls over.
bridge_sandbox_channel_event :: proc(ch: ^Sandbox_Channel, kind, decision, detail: string) {
	if kind == "search" {
		emit, suppressed := bridge_sandbox_search_event_gate(ch.boundary, bridge_sandbox_now_ms())
		if suppressed > 0 {
			bridge_sandbox_event_emit("search", ch.instance_id, ch.chain_id, ch.project_id, "ok", fmt.tprintf("%d further searches in the previous minute were not reported individually", suppressed))
		}
		if !emit do return
	} else if decision != "allow" && decision != "ok" {
		emit, suppressed := bridge_sandbox_deny_event_gate(ch.boundary, bridge_sandbox_now_ms())
		if suppressed > 0 {
			// The gate is shared by all refusal kinds; the summary takes the kind
			// of the refusal that rolled the minute over.
			bridge_sandbox_event_emit(kind, ch.instance_id, ch.chain_id, ch.project_id, decision, fmt.tprintf("%d further refusals in the previous minute were not reported individually", suppressed))
		}
		if !emit do return
	}
	bridge_sandbox_event_emit(kind, ch.instance_id, ch.chain_id, ch.project_id, decision, detail)
}

// bridge_sandbox_channel_reply writes one reply; false once the channel is
// retired (the reply is dropped rather than risk a reused fd).
bridge_sandbox_channel_reply :: proc(ch: ^Sandbox_Channel, stream_id: u32, reply: string) -> bool {
	return sandboxchan.write_frame(&ch.writer, stream_id, reply)
}

// ---- capability profile (deny by default) --------------------------------------

// SANDBOX_CHANNEL_METHODS is everything a sandboxed agent may call (spec §5.3
// table, kept in sync). Anything not listed is refused with capability_refused,
// so a verb added to the bridge later is refused here until deliberately allowed.
SANDBOX_CHANNEL_METHODS :: []string{
	"agent.start_success", "agent.activity.report",
	"agent.extension.event", "agent.extension.status",
	"agent.lease.next", "agent.lease.claim", "agent.lease.heartbeat", "agent.lease.submit",
	"agent.lease.handoff", "agent.lease.block", "agent.lease.switch", "agent.lease.withdraw",
	"agent.task.show", "agent.task.fetch", "agent.task.comment", "agent.task.comments", "agent.task.readiness",
	"agent.review.post",
	"agent.chat.send", "agent.chat.read", "agent.chat.prepare_reply",
	"agent.events.next", "agent.events.ack",
	"agent.context.get",
	"agent.vault.status", "agent.vault.seal", "agent.vault.open", "agent.vault.call",
	"agent.recall", "agent.search",
}

// Recall/search scopes a sandboxed agent may use: chain work and conversation
// only. Memories (which can be global), topics and Hub-wide scopes are refused.
SANDBOX_RECALL_SCOPES :: []string{"task-chain", "task", "comment", "message"}

// Params that name a host path or a host checkout. A box never chooses where the
// bridge runs git (spec §5.4 C1): they are removed on every lease verb, and the
// lease VCS enrichment is skipped for channel callers (agent_taskv2_vcs.odin).
SANDBOX_LEASE_HOST_PATH_PARAMS :: []string{"cwd", "workdir", "placement_workdir", "vcs", "vcs_base", "repo", "repo_path", "project_path", "path"}

// json_has_key_deep reports whether key appears as an object key at any depth.
// The hub reads some params with a nested lookup (jsonx.find_value), so a key
// hidden under another object must count (review finding).
json_has_key_deep :: proc(v: json.Value, key: string) -> bool {
	#partial switch x in v {
	case json.Object:
		if key in x do return true
		for _, child in x do if json_has_key_deep(child, key) do return true
	case json.Array:
		for child in x do if json_has_key_deep(child, key) do return true
	}
	return false
}

// json_remove_keys_deep deletes every occurrence of keys at any depth; it
// returns true when something was removed.
json_remove_keys_deep :: proc(v: ^json.Value, keys: []string) -> bool {
	removed := false
	#partial switch &x in v {
	case json.Object:
		for key in keys {
			if key in x {
				delete_key(&x, key)
				removed = true
			}
		}
		for _, &child in x do if json_remove_keys_deep(&child, keys) do removed = true
	case json.Array:
		for &child in x do if json_remove_keys_deep(&child, keys) do removed = true
	}
	return removed
}

sandbox_channel_method_allowed :: proc(method: string) -> bool {
	for m in SANDBOX_CHANNEL_METHODS do if m == method do return true
	return false
}

// bridge_sandbox_channel_admit applies the profile to one request. It returns the
// params to use (possibly rewritten) or a refusal. Audit (spec §5.10, M1.9):
// every refusal is a capability_refused event (rate-gated per box) and every
// admitted recall/search a search event; the query is in the sealed detail.
bridge_sandbox_channel_admit :: proc(conn: ^Caller_Conn, method, params: string) -> (out_params: string, refused: bool, message: string) {
	if browser_agent_local_method(method) {
		// Not part of the profile: the user decides, on the browser boundary card.
		// The decision is audited as boundary_access, so no capability_refused here.
		if ok, why := bridge_sandbox_browser_verb_admit(conn); !ok do return "", true, why
		return params, false, ""
	}
	out_params, refused, message = sandbox_channel_admit_profile(conn, method, params)
	if refused {
		detail, _ := json.marshal(struct{type, method, reason: string}{"capability_refused", method, message}, allocator = context.temp_allocator)
		sandbox_channel_event_for_conn(conn, "capability_refused", "refused", string(detail))
	} else if method == "agent.recall" || method == "agent.search" {
		query, scopes := sandbox_channel_query_fields(out_params)
		detail, _ := json.marshal(struct{type, method, query, scopes: string}{"search", method, query, scopes}, allocator = context.temp_allocator)
		sandbox_channel_event_for_conn(conn, "search", "ok", string(detail))
	}
	return
}

@(private = "file")
sandbox_channel_query_fields :: proc(params: string) -> (query, scopes: string) {
	value, err := json.parse(transmute([]byte)params, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	object, is_object := value.(json.Object)
	if err != .None || !is_object do return "", ""
	if q, ok := object["query"].(json.String); ok do query = string(q)
	if sc, ok := object["scopes"].(json.String); ok do scopes = string(sc)
	return
}

// sandbox_channel_event_for_conn reports an event for the request's channel (the
// launch the caller is bound to); nothing for a caller with no live channel.
@(private = "file")
sandbox_channel_event_for_conn :: proc(conn: ^Caller_Conn, kind, decision, detail: string) {
	if conn == nil do return
	sync.mutex_lock(&sandbox_channels_mutex)
	ch, exists := sandbox_channels[conn.channel_instance]
	if !exists || ch.closed || ch.token_hash != conn.channel_token_hash {
		sync.mutex_unlock(&sandbox_channels_mutex)
		return
	}
	sync.atomic_add(&ch.refs, 1)
	sync.mutex_unlock(&sandbox_channels_mutex)
	defer sandbox_channel_release(ch)
	bridge_sandbox_channel_event(ch, kind, decision, detail)
}

@(private = "file")
sandbox_channel_admit_profile :: proc(conn: ^Caller_Conn, method, params: string) -> (out_params: string, refused: bool, message: string) {
	optional := false
	if !sandbox_channel_method_allowed(method) {
		// Beyond the M1 profile only what the project's tool profile enables
		// (ham_ctl.allow, from the host checkout; M2.1).
		if !bridge_sandbox_channel_method_enabled(conn.channel_instance, conn.channel_token_hash, method) {
			if sandbox_optional_method(method) do return "", true, "this method is not enabled by the project's sandbox profile (.ninjy/sandbox.json ham_ctl.allow)"
			return "", true, "this method is not available to sandboxed agents"
		}
		optional = true
	}
	ta := context.temp_allocator
	value, err := json.parse(transmute([]byte)params, json.DEFAULT_SPECIFICATION, true, ta)
	object, is_object := value.(json.Object)
	if err != .None || !is_object do return "", true, "params must be a JSON object"
	// No enabled verb ever acts for the user.
	if optional && json_has_key_deep(value, "on_behalf_of") do return "", true, "sandboxed agents cannot act on behalf of the user"
	if sandbox_channel_confined_method(method) {
		if why := sandbox_channel_names_foreign(conn, value); why != "" do return "", true, why
	}
	switch method {
	case "agent.memory.propose":
		// Profile-enabled (M2.1): a box proposes only for its own project, never
		// global or another project (the owner still approves every proposal).
		_, project_id, ok := bridge_sandbox_channel_scope(conn.channel_instance, conn.channel_token_hash)
		if !ok || project_id == "" do return "", true, "memory proposals from a sandbox need the channel's project"
		delete_key(&object, "scope")
		object["project_id"] = json.String(project_id)
		out, merr := json.marshal(object, allocator = ta)
		if merr != nil do return "", true, "cannot rewrite the memory proposal scope"
		return string(out), false, ""
	case "agent.review.post":
		// A boxed agent never records a verdict for the user (spec §2/§5.3). The
		// key is checked after JSON decoding, so escaped spellings are caught.
		if json_has_key_deep(value, "on_behalf_of") do return "", true, "sandboxed agents cannot post a review on behalf of the user"
	case "agent.recall", "agent.search":
		return sandbox_channel_scope_query(conn, object)
	case "agent.lease.next", "agent.lease.claim", "agent.lease.heartbeat", "agent.lease.submit",
	     "agent.lease.handoff", "agent.lease.block", "agent.lease.switch", "agent.lease.withdraw":
		// At every depth: the hub reads vcs_base/vcs with nested lookups.
		if json_remove_keys_deep(&value, SANDBOX_LEASE_HOST_PATH_PARAMS) {
			out, merr := json.marshal(value, allocator = ta)
			if merr != nil do return "", true, "cannot rewrite lease params"
			return string(out), false, ""
		}
	}
	return params, false, ""
}

// Own-chain confinement (spec §5.3, C6; M1.9). For these verbs a param that
// names another chain or instance, or any bridge, is refused here; the hub then
// checks every task and chat target against the instance's own chain (it knows
// the instance is sandboxed from its own launch-mode record, not from us).
SANDBOX_CONFINED_METHODS :: []string{
	"agent.task.show", "agent.task.fetch", "agent.task.comment", "agent.task.comments", "agent.task.readiness",
	"agent.lease.claim", "agent.lease.switch", "agent.chat.send",
}
@(private = "file")
SANDBOX_CHAIN_KEYS :: []string{"chain_id", "chain_ids", "near_chain_id"}
@(private = "file")
SANDBOX_INSTANCE_KEYS :: []string{"instance_id", "agent_instance_id", "holder_instance_id"}
@(private = "file")
SANDBOX_BRIDGE_KEYS :: []string{"bridge_id", "bridge", "bridge_ids"}

sandbox_channel_confined_method :: proc(method: string) -> bool {
	for m in SANDBOX_CONFINED_METHODS do if m == method do return true
	return false
}

// sandbox_channel_names_foreign: a refusal reason when params (at any depth)
// name a chain other than the channel's, an instance other than its own, or any
// bridge; "" otherwise.
@(private = "file")
sandbox_channel_names_foreign :: proc(conn: ^Caller_Conn, v: json.Value) -> string {
	chain_id, _, ok := bridge_sandbox_channel_scope(conn.channel_instance, conn.channel_token_hash)
	if !ok do return "sandbox channel has no live launch"
	return sandbox_names_foreign_walk(v, chain_id, conn.channel_instance)
}

@(private = "file")
sandbox_names_foreign_walk :: proc(v: json.Value, own_chain, own_instance: string) -> string {
	#partial switch x in v {
	case json.Object:
		for key, child in x {
			for k in SANDBOX_BRIDGE_KEYS do if key == k do return "sandboxed agents cannot name a bridge"
			for k in SANDBOX_CHAIN_KEYS {
				if key != k do continue
				if !sandbox_value_all_equal(child, own_chain) do return "sandboxed agents may only act within their own task chain"
			}
			for k in SANDBOX_INSTANCE_KEYS {
				if key != k do continue
				if !sandbox_value_all_equal(child, own_instance) do return "sandboxed agents cannot act for another instance"
			}
			if why := sandbox_names_foreign_walk(child, own_chain, own_instance); why != "" do return why
		}
	case json.Array:
		for child in x do if why := sandbox_names_foreign_walk(child, own_chain, own_instance); why != "" do return why
	}
	return ""
}

// sandbox_value_all_equal: a string (or comma list, or array of strings) whose
// every non-empty entry equals want. Anything else (numbers, objects) is unequal.
@(private = "file")
sandbox_value_all_equal :: proc(v: json.Value, want: string) -> bool {
	#partial switch x in v {
	case json.String:
		for part in strings.split(string(x), ",", context.temp_allocator) {
			p := strings.trim_space(part)
			if p != "" && p != want do return false
		}
		return true
	case json.Array:
		for child in x do if !sandbox_value_all_equal(child, want) do return false
		return true
	case json.Null:
		return true
	}
	return false
}

// sandbox_channel_scope_query confines recall/search to the channel's own project
// (or, without one, its own chain), whatever the agent asks for. With a project
// the scope is the whole project (which includes the own chain), per spec §5.3.
@(private = "file")
sandbox_channel_scope_query :: proc(conn: ^Caller_Conn, object: json.Object) -> (string, bool, string) {
	object := object
	chain_id, project_id, ok := bridge_sandbox_channel_scope(conn.channel_instance, conn.channel_token_hash)
	if !ok || (chain_id == "" && project_id == "") do return "", true, "sandbox channel has no chain or project scope"
	ta := context.temp_allocator
	for key in ([]string{"project_ids", "chain_ids", "task_ids", "near_project_id", "near_chain_id", "near_task_id"}) {
		if key in object do return "", true, "sandboxed agents cannot choose a search scope; it is their own chain and project"
	}
	scopes := "task-chain,task,comment,message"
	if raw, has := object["scopes"]; has {
		s, is_string := raw.(json.String)
		if !is_string do return "", true, "scopes must be a string"
		for token in strings.split(string(s), ",", ta) {
			allowed := false
			for a in SANDBOX_RECALL_SCOPES do if strings.trim_space(token) == a do allowed = true
			if !allowed do return "", true, "this scope is not available to sandboxed agents"
		}
		scopes = string(s)
	}
	object["scopes"] = json.String(scopes)
	if project_id != "" {
		object["project_ids"] = json.String(project_id)
	} else {
		object["chain_ids"] = json.String(chain_id)
	}
	out, merr := json.marshal(object, allocator = ta)
	if merr != nil do return "", true, "cannot rewrite search scope"
	return string(out), false, ""
}

// ---- ham-ctl browser (agent.browser.*) behind the browser boundary decision -------

// The one browser target: the bridge's shared browser. The tunnel stream (raw
// CDP, in the box 127.0.0.1:9222) and the agent.browser.* verbs ask under the
// same resource and target, so one remembered chain decision answers both.
SANDBOX_BROWSER_RESOURCE :: "browser"
SANDBOX_BROWSER_TARGET   :: "shared-browser"

// Bumped by every browser revocation: a decision read before one is not kept.
@(private = "file")
sandbox_browser_revoke_epoch: int

// sandbox_channel_acquire: the live channel of the request's launch, with a
// reference the caller drops (sandbox_channel_release); nil when there is none.
@(private = "file")
sandbox_channel_acquire :: proc(conn: ^Caller_Conn) -> ^Sandbox_Channel {
	if conn == nil do return nil
	sync.mutex_lock(&sandbox_channels_mutex)
	defer sync.mutex_unlock(&sandbox_channels_mutex)
	ch, exists := sandbox_channels[conn.channel_instance]
	if !exists || ch.closed || ch.token_hash != conn.channel_token_hash do return nil
	sync.atomic_add(&ch.refs, 1)
	return ch
}

@(private = "file")
sandbox_browser_granted :: proc(ch: ^Sandbox_Channel) -> bool {
	sync.mutex_lock(&sandbox_channels_mutex)
	defer sync.mutex_unlock(&sandbox_channels_mutex)
	return ch.browser_grant_key != ""
}

// bridge_sandbox_browser_verb_admit gates one agent.browser.* call of a box
// (spec §5.12). The first call asks the user with the `browser` boundary card,
// or takes the remembered chain decision, exactly as a browser stream does. An
// allow then holds for this launch of the box: every command is its own
// request, so asking per command would be a card per click. It ends with the
// launch, or at once when the decision is revoked. A refusal is not kept: the
// next command asks again, within the question limits. message is what the box
// sees.
bridge_sandbox_browser_verb_admit :: proc(conn: ^Caller_Conn) -> (ok: bool, message: string) {
	ch := sandbox_channel_acquire(conn)
	if ch == nil do return false, "sandbox channel has no live launch"
	defer sandbox_channel_release(ch)
	if sandbox_browser_granted(ch) do return true, ""
	// Ungranted calls are bounded per box like stream opens, before any vault or
	// hub work. (No boundary: the check below refuses and audits it.)
	if ch.boundary != nil && !bridge_sandbox_egress_admit(ch.boundary, bridge_sandbox_now_ms()) {
		sandbox_access_event(ch, "deny", SANDBOX_BROWSER_RESOURCE, SANDBOX_BROWSER_TARGET, "stream open rate limit for this sandbox reached", gated = true)
		return false, "too many shared-browser requests from this sandbox in the last minute; try again shortly"
	}
	sync.mutex_lock(&ch.browser_ask)
	defer sync.mutex_unlock(&ch.browser_ask)
	if sandbox_browser_granted(ch) do return true, "" // answered while this call waited
	epoch := sync.atomic_load(&sandbox_browser_revoke_epoch)
	allowed, key, why := bridge_sandbox_access_check_ex(ch, SANDBOX_BROWSER_RESOURCE, SANDBOX_BROWSER_TARGET)
	if !allowed do return false, sandbox_browser_refusal_message(why)
	sync.mutex_lock(&sandbox_channels_mutex)
	defer sync.mutex_unlock(&sandbox_channels_mutex)
	// A revocation that landed while the decision was being read wins.
	if sync.atomic_load(&sandbox_browser_revoke_epoch) != epoch || ch.closed {
		return false, "shared-browser access was revoked while this command was being approved; run it again to ask again"
	}
	heap := runtime.heap_allocator()
	delete(ch.browser_grant_key, heap)
	ch.browser_grant_key = strings.clone(key, heap)
	return true, ""
}

@(private = "file")
sandbox_browser_refusal_message :: proc(why: Sandbox_Access_Refusal) -> string {
	switch why {
	case .None:
	case .User_Deny:       return "the user denied this sandbox access to the shared browser"
	case .Remembered_Deny: return "shared-browser access is denied for this task chain (a remembered decision of the user, which only they can revoke)"
	case .Timeout:         return "the user did not answer the shared-browser access request in time; run the command again to ask again"
	case .Vault_Locked:    return "shared-browser access needs the user's approval, but the account vault is locked on this bridge, so they cannot be asked"
	case .Too_Many:        return "too many access requests from this sandbox are waiting or were made in the last minute; try again later"
	case .No_Boundary:     return "this sandbox has no boundary, so shared-browser access cannot be approved"
	case .Mismatch:        return "the approval did not name this request and was not accepted; run the command again to ask again"
	case .Not_Raised:      return "the shared-browser access request could not be raised; try again"
	case .Cancelled:       return "the sandbox stopped before the shared-browser access request was answered"
	}
	return "shared-browser access was not approved"
}

// bridge_sandbox_browser_grants_revoke drops every launch grant given under key
// (the user revoked the browser decision). It returns how many. Non-blocking:
// it runs inline on the hub reader. A command already running finishes; the
// next one asks again.
bridge_sandbox_browser_grants_revoke :: proc(key: string) -> int {
	if key == "" do return 0
	sync.atomic_add(&sandbox_browser_revoke_epoch, 1)
	Hit :: struct { instance_id, chain_id, project_id: string }
	hits := make([dynamic]Hit, context.temp_allocator)
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_channels_mutex)
	for _, ch in sandbox_channels {
		if ch.browser_grant_key != key do continue
		delete(ch.browser_grant_key, heap)
		ch.browser_grant_key = ""
		append(&hits, Hit{strings.clone(ch.instance_id, context.temp_allocator), strings.clone(ch.chain_id, context.temp_allocator), strings.clone(ch.project_id, context.temp_allocator)})
	}
	sync.mutex_unlock(&sandbox_channels_mutex)
	for h in hits {
		detail, _ := json.marshal(struct{type, resource, target, note: string}{"boundary_access", SANDBOX_BROWSER_RESOURCE, SANDBOX_BROWSER_TARGET, "decision revoked; ham-ctl browser access ended"}, allocator = context.temp_allocator)
		bridge_sandbox_event_emit("boundary_access", h.instance_id, h.chain_id, h.project_id, "revoked", string(detail))
	}
	return len(hits)
}

// ---- test seams -----------------------------------------------------------------

// sandbox_channel_serve_hook runs before each request is dispatched (tests only:
// holds requests in flight).
sandbox_channel_serve_hook: proc()

sandbox_channel_test_set_current :: proc(on: bool) { sandbox_channel_current_request = on }

sandbox_channel_test_lookup :: proc(instance_id: string) -> ^Sandbox_Channel {
	sync.mutex_lock(&sandbox_channels_mutex)
	defer sync.mutex_unlock(&sandbox_channels_mutex)
	return sandbox_channels[instance_id] or_else nil
}

sandbox_channel_test_hold :: proc(ch: ^Sandbox_Channel) { sync.atomic_add(&ch.refs, 1) }
sandbox_channel_test_drop :: proc(ch: ^Sandbox_Channel) { sandbox_channel_release(ch) }
