#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// Channel transports (macOS runtime plan, REQ-SBX-MAC-2/3).
//
//   .Socketpair:           Linux. The launch wrapper's own bridge.sock connection
//                          (authenticated by process tree + launch key) becomes
//                          the channel and the box inherits it as fd 3.
//   .Stream_Authenticated: macOS. The box runs in the Podman VM, out of reach of
//                          host fds and unix sockets. The bridge opens a one-shot
//                          127.0.0.1 TCP listener for the launch; the VM-side
//                          launcher dials it, both sides prove a per-launch
//                          secret (sandboxchan handshake), and only then is the
//                          stream adopted as the channel. Everything after that
//                          (capability profile, tunnels, audit) is unchanged.
//                          M3's remote endpoint reuses this with TLS-PSK.
//
// The transport is chosen per launch on its registry entry (zero value
// .Socketpair, so Linux launches are unchanged); bridge_sandbox_stream_open
// selects .Stream_Authenticated, and an attach over the other transport is
// refused.
//
// Bounds on the listener: it lives until SANDBOX_STREAM_DEADLINE, handles one
// dialer at a time, and each handshake must finish within
// STREAM_HANDSHAKE_TIMEOUT as one absolute deadline that never extends past the
// listener's own (a dialer dripping bytes gains nothing). It gives up after
// SANDBOX_STREAM_MAX_FAILURES failed handshakes and closes for good after the
// first success, so a second connection is refused by the kernel. Every failed
// handshake is a capability_refused event; a listener that ends without a
// channel is a launch_failed event.

Sandbox_Channel_Transport :: enum {
	Socketpair,
	Stream_Authenticated,
}

SANDBOX_STREAM_DEADLINE     :: 30 * time.Second
SANDBOX_STREAM_MAX_FAILURES :: 8
@(private = "file")
SANDBOX_STREAM_POLL :: 250 * time.Millisecond

@(private = "file")
Sandbox_Stream_Listener :: struct {
	instance_id, token_hash, chain_id, project_id: string, // heap-owned
	listener:  local_socket.Socket,
	secret:    sandboxchan.Stream_Secret,
	deadline:  time.Time,
	cancelled: bool, // atomic
	failures:  int,
}

@(private = "file")
sandbox_streams_mutex: sync.Mutex
@(private = "file")
sandbox_streams: map[string]^Sandbox_Stream_Listener

// bridge_sandbox_stream_open selects the stream transport for a registered,
// pending launch (this launch key), starts its one-shot listener and returns
// the port and the secret for the VM-side launcher. The caller hands the
// secret over on the launcher's stdin and wipes its copy. Opening again for the
// same instance cancels the earlier listener. Fails when no such launch exists.
bridge_sandbox_stream_open :: proc(instance_id, token_hash, chain_id, project_id: string, deadline := SANDBOX_STREAM_DEADLINE) -> (port: int, secret: sandboxchan.Stream_Secret, ok: bool) {
	if instance_id == "" || token_hash == "" do return
	if !bridge_sandbox_select_transport(instance_id, token_hash, .Stream_Authenticated) do return
	listener, p, listening := sandboxchan.stream_listen_loopback()
	if !listening do return
	heap := runtime.heap_allocator()
	l := new(Sandbox_Stream_Listener, heap)
	l.instance_id = strings.clone(instance_id, heap)
	l.token_hash = strings.clone(token_hash, heap)
	l.chain_id = strings.clone(chain_id, heap)
	l.project_id = strings.clone(project_id, heap)
	l.listener = listener
	l.secret = sandboxchan.stream_secret_new()
	l.deadline = time.time_add(time.now(), deadline)
	secret = l.secret
	sync.mutex_lock(&sandbox_streams_mutex)
	if sandbox_streams == nil do sandbox_streams = make(map[string]^Sandbox_Stream_Listener, heap)
	if old, exists := sandbox_streams[l.instance_id]; exists {
		sync.atomic_store(&old.cancelled, true)
		delete_key(&sandbox_streams, l.instance_id)
	}
	sandbox_streams[l.instance_id] = l
	sync.mutex_unlock(&sandbox_streams_mutex)
	thread.run_with_poly_data(l, sandbox_stream_serve)
	return p, secret, true
}

// bridge_sandbox_stream_cancel stops an instance's pending listener (agent
// stop, relaunch). A channel already adopted is closed by the channel code.
bridge_sandbox_stream_cancel :: proc(instance_id: string) {
	sync.mutex_lock(&sandbox_streams_mutex)
	defer sync.mutex_unlock(&sandbox_streams_mutex)
	if l, exists := sandbox_streams[instance_id]; exists {
		sync.atomic_store(&l.cancelled, true)
		delete_key(&sandbox_streams, instance_id)
	}
}

@(private = "file")
sandbox_stream_forget :: proc(l: ^Sandbox_Stream_Listener) {
	sync.mutex_lock(&sandbox_streams_mutex)
	defer sync.mutex_unlock(&sandbox_streams_mutex)
	if cur, exists := sandbox_streams[l.instance_id]; exists && cur == l do delete_key(&sandbox_streams, l.instance_id)
}

@(private = "file")
sandbox_stream_serve :: proc(l: ^Sandbox_Stream_Listener) {
	outcome := "the VM launcher never connected"
	for !sync.atomic_load(&l.cancelled) {
		remaining := time.diff(time.now(), l.deadline)
		if remaining <= 0 do break
		conn, ready, alive := sandboxchan.stream_accept(l.listener, min(remaining, SANDBOX_STREAM_POLL))
		if !alive {
			outcome = "the stream listener failed"
			break
		}
		if !ready do continue
		if sync.atomic_load(&l.cancelled) {
			local_socket.close(conn)
			break
		}
		// One absolute deadline for the whole handshake, never past the listener's.
		authed, why := sandboxchan.stream_handshake_server(conn, &l.secret, l.instance_id, l.token_hash, sandboxchan.stream_deadline(sandboxchan.STREAM_HANDSHAKE_TIMEOUT, l.deadline))
		if !authed {
			local_socket.close(conn)
			l.failures += 1
			sandbox_stream_event(l, "capability_refused", "refused", why)
			if l.failures >= SANDBOX_STREAM_MAX_FAILURES {
				outcome = "too many failed stream handshakes"
				break
			}
			outcome = "no dialer proved the launch secret"
			continue
		}
		// One-shot: stop listening before the channel exists, so nothing else
		// can connect while (or after) it is adopted.
		local_socket.close(l.listener)
		l.listener = local_socket.INVALID_SOCKET
		// A stop or relaunch may have landed during the handshake. forget_launch
		// removes the launch before cancelling, so claim_attach below also refuses.
		if sync.atomic_load(&l.cancelled) {
			local_socket.close(conn)
			break
		}
		if bridge_sandbox_attach(conn, Bridge_Local_Agent_Token_Record{agent_instance_id = l.instance_id, token_hash = l.token_hash}, .Stream_Authenticated) {
			outcome = ""
		} else {
			local_socket.close(conn)
			outcome = "the launch was no longer pending when its stream authenticated"
		}
		break
	}
	if l.listener != local_socket.INVALID_SOCKET do local_socket.close(l.listener)
	if outcome != "" && !sync.atomic_load(&l.cancelled) do sandbox_stream_event(l, "launch_failed", "failed", outcome)
	sandboxchan.stream_secret_wipe(&l.secret)
	sandbox_stream_forget(l)
	heap := runtime.heap_allocator()
	delete(l.instance_id, heap); delete(l.token_hash, heap); delete(l.chain_id, heap); delete(l.project_id, heap)
	free(l, heap)
}

@(private = "file")
sandbox_stream_event :: proc(l: ^Sandbox_Stream_Listener, kind, decision, reason: string) {
	detail, _ := json.marshal(struct{type, transport, reason: string}{"stream_handshake", "stream_authenticated", reason}, allocator = context.temp_allocator)
	fmt.println("bridge sandbox:", kind, "for", l.instance_id, "-", reason)
	bridge_sandbox_event_emit(kind, l.instance_id, l.chain_id, l.project_id, decision, string(detail))
}
