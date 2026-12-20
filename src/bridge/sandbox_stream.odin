#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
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
// Apple container runtime (REQ-SBX-APL-4/5): the same .Stream_Authenticated
// transport with the roles of the TCP ends reversed. The box listens on a unix
// socket that `container run --publish-socket` relays to a host path in a
// bridge-owned 0700 directory; bridge_sandbox_stream_dial_open dials it and
// runs the client side of the same handshake. The box never sees a host fd.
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
	dial_path, secret_file: string, // heap-owned; dialer mode only (Apple runtime)
	verify_container, verify_digest: string, // heap-owned; dialer: the box must run this image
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
	sandbox_stream_register(l)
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
		// The dialer no longer owns the path once it is unregistered: remove
		// its secret file here, while no newer launch can have written it.
		if l.secret_file != "" do _ = os.remove(l.secret_file)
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
	sandbox_stream_finish(l)
}

// sandbox_stream_finish wipes the secret, removes a dialer's secret file and
// frees the entry.
@(private = "file")
sandbox_stream_finish :: proc(l: ^Sandbox_Stream_Listener) {
	sandboxchan.stream_secret_wipe(&l.secret)
	sandbox_stream_remove_secret_owned(l)
	sandbox_stream_forget(l)
	heap := runtime.heap_allocator()
	delete(l.instance_id, heap); delete(l.token_hash, heap); delete(l.chain_id, heap); delete(l.project_id, heap)
	delete(l.dial_path, heap); delete(l.secret_file, heap)
	delete(l.verify_container, heap); delete(l.verify_digest, heap)
	free(l, heap)
}

// sandbox_stream_remove_secret_owned removes a dialer's secret file only while
// that dialer is still the instance's registered entry. The path is per
// instance: a newer launch (which replaced this entry and wrote its own file
// under the same mutex) must never lose its secret to an older dialer ending.
@(private = "file")
sandbox_stream_remove_secret_owned :: proc(l: ^Sandbox_Stream_Listener) {
	if l.secret_file == "" do return
	sync.mutex_lock(&sandbox_streams_mutex)
	defer sync.mutex_unlock(&sandbox_streams_mutex)
	if cur, exists := sandbox_streams[l.instance_id]; exists && cur == l do _ = os.remove(l.secret_file)
}

// sandbox_stream_register replaces (cancels) any earlier entry of the instance.
@(private = "file")
sandbox_stream_register :: proc(l: ^Sandbox_Stream_Listener) {
	sync.mutex_lock(&sandbox_streams_mutex)
	defer sync.mutex_unlock(&sandbox_streams_mutex)
	sandbox_stream_register_locked(l)
}

@(private = "file")
sandbox_stream_register_locked :: proc(l: ^Sandbox_Stream_Listener) {
	if sandbox_streams == nil do sandbox_streams = make(map[string]^Sandbox_Stream_Listener, runtime.heap_allocator())
	if old, exists := sandbox_streams[l.instance_id]; exists {
		sync.atomic_store(&old.cancelled, true)
		delete_key(&sandbox_streams, l.instance_id)
	}
	sandbox_streams[l.instance_id] = l
}

SANDBOX_STREAM_DIAL_RETRY :: 100 * time.Millisecond

// sandbox_stream_verifier checks the running box's image before adoption
// (fake in tests).
sandbox_stream_verifier: proc(container, digest: string) -> bool = bridge_sandbox_apple_container_image_matches

// sandbox_stream_box_stopper stops a box that failed the image check (fake in
// tests). The wrapper then sees its client exit and finishes the box.
sandbox_stream_box_stopper: proc(container: string) = bridge_sandbox_apple_stop_box

// bridge_sandbox_stream_dial_open selects the stream transport for a pending
// launch, mints its secret, writes the box's secret file (0600, atomically;
// its directory must be bridge-owned 0700 and is mounted read-only into the
// box) and starts a dialer for the box's published socket at sock_path. The
// dialer retries until SANDBOX_STREAM_DEADLINE; peers that close without a byte
// (the relay before the box listens) are retried without counting, failed
// handshakes count toward SANDBOX_STREAM_MAX_FAILURES. The secret file is
// removed when the dialer ends, whatever the outcome.
// verify_container/verify_digest (Apple launches): before the channel is
// adopted, the named container must be running the pinned image index digest
// (the container CLI launches by name only).
bridge_sandbox_stream_dial_open :: proc(instance_id, token_hash, chain_id, project_id, sock_path, secret_file: string, deadline := SANDBOX_STREAM_DEADLINE, verify_container := "", verify_digest := "") -> bool {
	if instance_id == "" || token_hash == "" || sock_path == "" || secret_file == "" do return false
	if !local_socket.path_fits(sock_path) do return false
	if !bridge_sandbox_select_transport(instance_id, token_hash, .Stream_Authenticated) do return false
	heap := runtime.heap_allocator()
	l := new(Sandbox_Stream_Listener, heap)
	l.instance_id = strings.clone(instance_id, heap)
	l.token_hash = strings.clone(token_hash, heap)
	l.chain_id = strings.clone(chain_id, heap)
	l.project_id = strings.clone(project_id, heap)
	l.dial_path = strings.clone(sock_path, heap)
	l.secret_file = strings.clone(secret_file, heap)
	l.verify_container = strings.clone(verify_container, heap)
	l.verify_digest = strings.clone(verify_digest, heap)
	l.listener = local_socket.INVALID_SOCKET
	l.secret = sandboxchan.stream_secret_new()
	l.deadline = time.time_add(time.now(), deadline)
	// Replace any earlier entry and write this launch's file under one lock, so
	// an older dialer ending concurrently can neither see itself as the owner nor
	// remove the new file (sandbox_stream_remove_secret_owned).
	sync.mutex_lock(&sandbox_streams_mutex)
	sandbox_stream_register_locked(l)
	written := sandbox_stream_write_secret_file(l)
	if !written {
		_ = os.remove(l.secret_file) // never leave an older launch's secret behind
		delete_key(&sandbox_streams, l.instance_id)
	}
	sync.mutex_unlock(&sandbox_streams_mutex)
	if !written {
		sandbox_stream_finish(l)
		return false
	}
	thread.run_with_poly_data(l, sandbox_stream_dial_serve)
	return true
}

@(private = "file")
sandbox_stream_write_secret_file :: proc(l: ^Sandbox_Stream_Listener) -> bool {
	doc := sandboxchan.channel_secret_format(&l.secret, l.instance_id, l.token_hash, runtime.heap_allocator())
	defer {
		for &b in doc do b = 0
		delete(doc, runtime.heap_allocator())
	}
	tmp := strings.concatenate({l.secret_file, ".tmp"}, context.temp_allocator)
	_ = os.remove(tmp)
	f, err := os.open(tmp, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
	if err != nil do return false
	_, werr := os.write(f, doc)
	os.close(f)
	if werr != nil || os.rename(tmp, l.secret_file) != nil {
		_ = os.remove(tmp)
		return false
	}
	return true
}

@(private = "file")
sandbox_stream_dial_serve :: proc(l: ^Sandbox_Stream_Listener) {
	outcome := "the box never accepted the channel"
	for !sync.atomic_load(&l.cancelled) {
		if time.diff(time.now(), l.deadline) <= 0 do break
		conn, dialed := sandboxchan.stream_dial_unix(l.dial_path)
		if !dialed {
			time.sleep(SANDBOX_STREAM_DIAL_RETRY)
			continue
		}
		authed, why, spoke := sandboxchan.stream_handshake_client_ex(conn, &l.secret, l.instance_id, l.token_hash, sandboxchan.stream_deadline(sandboxchan.STREAM_HANDSHAKE_TIMEOUT, l.deadline))
		if !authed {
			local_socket.close(conn)
			if !spoke {
				// The relay's far end is not listening yet: not a failed proof.
				time.sleep(SANDBOX_STREAM_DIAL_RETRY)
				continue
			}
			l.failures += 1
			sandbox_stream_event(l, "capability_refused", "refused", why)
			if l.failures >= SANDBOX_STREAM_MAX_FAILURES {
				outcome = "too many failed stream handshakes"
				break
			}
			outcome = "no box proved the launch secret"
			continue
		}
		// The box has read the secret: remove it before the channel is adopted.
		sandbox_stream_remove_secret_owned(l)
		if sync.atomic_load(&l.cancelled) {
			local_socket.close(conn)
			break
		}
		// Apple launches: the container CLI launches by name only, so the pin is
		// enforced here. A box running any other image gets no channel and is
		// stopped at once (it must not keep the run dir, objects and /out).
		if l.verify_container != "" && !sandbox_stream_verifier(l.verify_container, l.verify_digest) {
			local_socket.close(conn)
			if sandbox_stream_box_stopper != nil do sandbox_stream_box_stopper(l.verify_container)
			outcome = "the box does not run the pinned sandbox image"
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
	if outcome != "" && !sync.atomic_load(&l.cancelled) do sandbox_stream_event(l, "launch_failed", "failed", outcome)
	sandbox_stream_finish(l)
}

@(private = "file")
sandbox_stream_event :: proc(l: ^Sandbox_Stream_Listener, kind, decision, reason: string) {
	detail, _ := json.marshal(struct{type, transport, reason: string}{"stream_handshake", "stream_authenticated", reason}, allocator = context.temp_allocator)
	fmt.println("bridge sandbox:", kind, "for", l.instance_id, "-", reason)
	bridge_sandbox_event_emit(kind, l.instance_id, l.chain_id, l.project_id, decision, string(detail))
}
