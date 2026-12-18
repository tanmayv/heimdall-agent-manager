#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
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

Sandbox_Channel :: struct {
	instance_id, token_hash, chain_id, project_id: string, // owned
	sock:   local_socket.Socket,
	writer: sandboxchan.Writer,
	closed: bool,
	// refs: the reader thread plus every in-flight request; freed at zero.
	refs:   int,
}

@(private = "file")
sandbox_channel_release :: proc(ch: ^Sandbox_Channel) {
	if sync.atomic_sub(&ch.refs, 1) != 1 do return
	heap := runtime.heap_allocator()
	delete(ch.instance_id, heap); delete(ch.token_hash, heap); delete(ch.chain_id, heap); delete(ch.project_id, heap)
	free(ch, heap)
}

@(private = "file")
sandbox_channels_mutex: sync.Mutex
@(private = "file")
sandbox_channels: map[string]^Sandbox_Channel

// bridge_sandbox_channel_open creates the channel for one launch of instance_id
// (token_hash = that launch's agent token hash) and returns the box's end, which
// the caller passes to the container and then closes. Opening a channel for an
// instance closes its previous one (a superseded launch keeps nothing).
bridge_sandbox_channel_open :: proc(instance_id, token_hash, chain_id, project_id: string) -> (box_end: local_socket.Socket, ok: bool) {
	if instance_id == "" || token_hash == "" do return local_socket.INVALID_SOCKET, false
	bridge_end, box, paired := local_socket.pair()
	if !paired do return local_socket.INVALID_SOCKET, false
	// Heap-owned: the channel outlives the caller's context and is freed by
	// whichever thread drops the last reference.
	heap := runtime.heap_allocator()
	ch := new(Sandbox_Channel, heap)
	ch.instance_id = strings.clone(instance_id, heap)
	ch.token_hash = strings.clone(token_hash, heap)
	ch.chain_id = strings.clone(chain_id, heap)
	ch.project_id = strings.clone(project_id, heap)
	ch.sock = bridge_end
	ch.writer = sandboxchan.Writer{sock = bridge_end}
	ch.refs = 1 // the reader
	sync.mutex_lock(&sandbox_channels_mutex)
	if sandbox_channels == nil do sandbox_channels = make(map[string]^Sandbox_Channel, heap)
	if old, exists := sandbox_channels[ch.instance_id]; exists {
		old.closed = true
		local_socket.shutdown(old.sock, .Both)
		// The map key is the old channel's string: drop it before inserting ours.
		delete_key(&sandbox_channels, ch.instance_id)
	}
	sandbox_channels[ch.instance_id] = ch
	sync.mutex_unlock(&sandbox_channels_mutex)
	thread.run_with_poly_data(ch, bridge_sandbox_channel_reader)
	return box, true
}

// bridge_sandbox_channel_close ends an instance's channel (stop, destroy).
bridge_sandbox_channel_close :: proc(instance_id: string) {
	sync.mutex_lock(&sandbox_channels_mutex)
	defer sync.mutex_unlock(&sandbox_channels_mutex)
	if ch, exists := sandbox_channels[instance_id]; exists {
		ch.closed = true
		local_socket.shutdown(ch.sock, .Both)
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

@(private = "file")
Sandbox_Channel_Request :: struct {
	ch:        ^Sandbox_Channel,
	stream_id: u32,
	line:      string, // owned
}

@(private = "file")
bridge_sandbox_channel_reader :: proc(ch: ^Sandbox_Channel) {
	for {
		stream_id, payload, ok := sandboxchan.read_frame(ch.sock, runtime.heap_allocator())
		if !ok do break
		req := new(Sandbox_Channel_Request, runtime.heap_allocator())
		req^ = {ch = ch, stream_id = stream_id, line = payload}
		sync.atomic_add(&ch.refs, 1)
		// One thread per request: a long poll (events.next, run.wait) on one
		// stream never blocks another, as with one connection per call today.
		thread.run_with_poly_data(req, bridge_sandbox_channel_serve_one)
	}
	// Drop the registry entry if it is still this channel, then the reader's ref.
	sync.mutex_lock(&sandbox_channels_mutex)
	if cur, exists := sandbox_channels[ch.instance_id]; exists && cur == ch do delete_key(&sandbox_channels, ch.instance_id)
	sync.mutex_unlock(&sandbox_channels_mutex)
	local_socket.close(ch.sock)
	sandbox_channel_release(ch)
}

@(private = "file")
bridge_sandbox_channel_serve_one :: proc(req: ^Sandbox_Channel_Request) {
	heap := runtime.heap_allocator()
	defer { delete(req.line, heap); sandbox_channel_release(req.ch); free(req, heap) }
	conn := Caller_Conn{transport = .Channel, channel_instance = req.ch.instance_id, channel_token_hash = req.ch.token_hash}
	defer caller_conn_destroy(&conn)
	reply := bridge_local_endpoint_handle_jsonl_line(req.line, &conn)
	_ = sandboxchan.write_frame(&req.ch.writer, req.stream_id, reply)
}

// ---- capability profile (deny by default) --------------------------------------

// SANDBOX_CHANNEL_METHODS is everything a sandboxed agent may call (spec §5.3).
// Anything not listed is refused with capability_refused, so a verb added to the
// bridge later is refused here until it is deliberately allowed.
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

sandbox_channel_method_allowed :: proc(method: string) -> bool {
	for m in SANDBOX_CHANNEL_METHODS do if m == method do return true
	return false
}

// bridge_sandbox_channel_admit applies the profile to one request. It returns the
// params to use (possibly rewritten) or a refusal.
bridge_sandbox_channel_admit :: proc(conn: ^Caller_Conn, method, params: string) -> (out_params: string, refused: bool, message: string) {
	if !sandbox_channel_method_allowed(method) do return "", true, "this method is not available to sandboxed agents"
	switch method {
	case "agent.review.post":
		// A boxed agent never records a verdict for the user (spec §2/§5.3).
		if strings.contains(params, `"on_behalf_of"`) do return "", true, "sandboxed agents cannot post a review on behalf of the user"
	case "agent.recall", "agent.search":
		return sandbox_channel_scope_query(conn, params)
	}
	return params, false, ""
}

// sandbox_channel_scope_query confines recall/search to the channel's own project
// (or, without one, its own chain), whatever the agent asks for.
@(private = "file")
sandbox_channel_scope_query :: proc(conn: ^Caller_Conn, params: string) -> (string, bool, string) {
	chain_id, project_id, ok := bridge_sandbox_channel_scope(conn.channel_instance, conn.channel_token_hash)
	if !ok || (chain_id == "" && project_id == "") do return "", true, "sandbox channel has no chain or project scope"
	ta := context.temp_allocator
	value, err := json.parse(transmute([]byte)params, json.DEFAULT_SPECIFICATION, true, ta)
	object, is_object := value.(json.Object)
	if err != .None || !is_object do return "", true, "params must be a JSON object"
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
