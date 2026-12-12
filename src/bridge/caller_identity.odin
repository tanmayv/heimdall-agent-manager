package main

// Caller identity: which agent instance is calling the bridge-local agent endpoint.
//
// On Linux and macOS (agent_runtime.CALLER_IDENTIFIED_BY_PROCESS) the answer comes
// from the calling PROCESS, never from a bearer token. Every agent runs as the same
// OS user, so a token in a run dir, an env or a prompt can be read by any other
// agent; a process's place in another agent's tree cannot be claimed that way.
//
//   1. accept: the peer pid of the unix socket (SO_PEERCRED / LOCAL_PEERPID) and
//      that process's start time are captured for the connection.
//   2. each request: the peer must still be that process (pid-reuse guard), and
//      its parent chain is walked up to a registered launch root (the anchor).
//      Every step checks that the parent started no later than its child, so a
//      recycled parent pid cannot splice a foreign tree into the chain.
//   3. the anchor names (instance, launch key); the launch key must still be the
//      instance's current local record, so a superseded launch's tree is refused.
//   4. the first identity resolved on a connection is bound to it; a later request
//      on the same connection that resolves to another instance is refused.
//   5. a miss refreshes the registry once from the PTY host's live children and
//      retries; otherwise the call is refused (fail closed). Refreshes are
//      serialised: a caller that misses while one is in flight waits for it and
//      re-matches; only NEW PTY host queries are throttled.
//
// The registry is in memory only: anchors are recorded at spawn
// (bridge_agent_remember_process, PTY and ACP) and rebuilt after a bridge restart
// from the PTY host list (each child verified against the current launch key with
// StartupLaunch), so nothing here is persisted.
//
// systemd scopes / cgroups are deliberately NOT an identity source: a same-UID
// process can move itself into another agent's scope (cgroup.procs in the delegated
// user@UID.service subtree, or AttachProcessesToUnit), so membership proves nothing.
// Loopback TCP carries no peer pid, so agent calls over TCP are refused here.
//
// Elsewhere (Windows) the per-launch local token stays the credential: a fresh token
// is issued and the previous one invalidated on every launch.

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"
import agent_runtime "odin_test:lib/agent_runtime"

Caller_Identity_Method :: enum {
	None,
	Process_Tree, // peer process walked to a registered launch root
	Token,        // per-launch local token (platforms without process identity)
}

// Caller_Process is one process as the resolver sees it. start is an OS-specific
// monotonic start stamp (Linux: clock ticks since boot; macOS: microseconds since
// the epoch); it is only ever compared with stamps from the same reader.
Caller_Process :: struct {
	pid, ppid: i32,
	start:     i64,
}

Caller_Process_Reader :: #type proc(pid: i32) -> (Caller_Process, bool)

Caller_Conn_Transport :: enum {
	Unix,
	TCP,
}

// Caller_Conn is the identity state of one accepted local-endpoint connection.
Caller_Conn :: struct {
	transport:      Caller_Conn_Transport,
	peer:           Caller_Process, // read at accept
	peer_ok:        bool,
	bound_instance: string,         // owned; first resolved identity
}

// Caller_Anchor is a launch root: the first process of one agent launch.
Caller_Anchor :: struct {
	instance_id, token_hash: string,
	root:                    Caller_Process,
	// Non-zero: a superseded run moved aside to finish (run_drain.odin). It
	// resolves to its draining record until then, beside the instance's new
	// anchor, and only for the drain allowlist.
	draining_until_ms:       i64,
}

// Caller_Anchor_Sighting is a live launch root reported by an anchor source
// (the PTY host after a bridge restart), already matched to its launch key.
Caller_Anchor_Sighting :: struct {
	instance_id, token_hash: string,
	pid:                     i32,
}

Caller_Anchor_Source :: #type proc(allocator := context.allocator) -> ([]Caller_Anchor_Sighting, bool)

CALLER_CHAIN_MAX_DEPTH :: 64
CALLER_REFRESH_MIN_INTERVAL_NS :: i64(250 * time.Millisecond)

// The registry outlives any one request, so it lives on the heap allocator.
caller_registry_mutex: sync.Mutex
caller_registry: [dynamic]Caller_Anchor
// caller_refresh_mutex serialises refreshes; caller_refresh_generation counts the
// completed ones, so a caller that waited can tell one finished meanwhile.
caller_refresh_mutex: sync.Mutex
caller_refresh_generation: u64
caller_registry_last_refresh_ns: i64

// Seams for tests: the OS process reader and the restart-recovery anchor source.
caller_process_reader: Caller_Process_Reader = caller_process_os_read
caller_anchor_source: Caller_Anchor_Source = caller_anchor_source_pty_host

// ---- connection ------------------------------------------------------------------

// caller_conn_accept captures the peer of a freshly accepted connection. TCP has
// no peer pid; peer_pid is ignored for it.
caller_conn_accept :: proc(transport: Caller_Conn_Transport, peer_pid: int, has_peer: bool) -> Caller_Conn {
	conn := Caller_Conn{transport = transport}
	if transport != .Unix || !has_peer || peer_pid <= 0 || peer_pid > int(max(i32)) do return conn
	conn.peer, conn.peer_ok = caller_process_reader(i32(peer_pid))
	return conn
}

caller_conn_destroy :: proc(conn: ^Caller_Conn) {
	if conn == nil do return
	if conn.bound_instance != "" do delete(conn.bound_instance)
	conn.bound_instance = ""
}

// ---- interface -------------------------------------------------------------------

// caller_identity_resolve names the agent instance calling on conn.
caller_identity_resolve :: proc(conn: ^Caller_Conn, token: string) -> (instance_id: string, method: Caller_Identity_Method, ok: bool) {
	rec: Bridge_Local_Agent_Token_Record
	rec, method, ok = caller_identity_authenticate(conn, token)
	return rec.agent_instance_id, method, ok
}

// caller_identity_authenticate is what the local endpoint uses: the caller's current
// local record (instance, Hub credential, launch key, role). token is consulted only
// where the platform has no process identity.
caller_identity_authenticate :: proc(conn: ^Caller_Conn, token: string) -> (Bridge_Local_Agent_Token_Record, Caller_Identity_Method, bool) {
	return caller_identity_authenticate_with(conn, token, agent_runtime.CALLER_IDENTIFIED_BY_PROCESS)
}

caller_identity_authenticate_with :: proc(conn: ^Caller_Conn, token: string, by_process: bool) -> (Bridge_Local_Agent_Token_Record, Caller_Identity_Method, bool) {
	if !by_process {
		rec, ok := bridge_agent_token_verify_or_draining(token)
		return rec, .Token if ok else .None, ok
	}
	if conn == nil || conn.transport != .Unix || !conn.peer_ok do return {}, .None, false
	// The connection's peer must still be the process that connected: a recycled
	// pid holding an inherited descriptor is someone else.
	now, alive := caller_process_reader(conn.peer.pid)
	if !alive || now.start != conn.peer.start do return {}, .None, false
	seen := sync.atomic_load(&caller_refresh_generation)
	rec, found := caller_registry_match(now)
	if !found {
		// Always re-match after the refresh returns: it may have been another
		// caller's (in flight when we missed), which anchored us too.
		caller_registry_refresh(seen)
		rec, found = caller_registry_match(now)
	}
	if !found do return {}, .None, false
	if conn.bound_instance == "" {
		conn.bound_instance = strings.clone(rec.agent_instance_id)
	} else if conn.bound_instance != rec.agent_instance_id {
		return {}, .None, false
	}
	return rec, .Process_Tree, true
}

// caller_identity_exported_token is the agent token as handed to an agent (shim,
// env, starter prompt): nothing where the bridge identifies callers by process.
caller_identity_exported_token :: proc(token: string) -> string {
	when agent_runtime.CALLER_IDENTIFIED_BY_PROCESS {
		return ""
	} else {
		return token
	}
}

// ---- registry --------------------------------------------------------------------

// caller_registry_put records pid as the launch root of (instance, launch key),
// replacing the instance's previous anchor (an agent restart).
caller_registry_put :: proc(instance_id, token_hash: string, pid: i32) -> bool {
	if instance_id == "" || token_hash == "" || pid <= 0 do return false
	root, alive := caller_process_reader(pid)
	if !alive do return false
	sync.mutex_lock(&caller_registry_mutex)
	defer sync.mutex_unlock(&caller_registry_mutex)
	for &anchor in caller_registry {
		if anchor.instance_id != instance_id || anchor.draining_until_ms != 0 do continue
		if anchor.token_hash != token_hash {
			delete(anchor.token_hash, runtime.heap_allocator())
			anchor.token_hash = strings.clone(token_hash, runtime.heap_allocator())
		}
		anchor.root = root
		return true
	}
	if caller_registry == nil do caller_registry = make([dynamic]Caller_Anchor, runtime.heap_allocator())
	append(&caller_registry, Caller_Anchor{
		instance_id = strings.clone(instance_id, runtime.heap_allocator()),
		token_hash = strings.clone(token_hash, runtime.heap_allocator()),
		root = root,
	})
	return true
}

// caller_registry_drop forgets the instance's anchor (stop, invalidation). A
// draining anchor stays until its window ends (caller_registry_drop_draining).
caller_registry_drop :: proc(instance_id: string) {
	caller_registry_remove(instance_id, draining = false)
}

// caller_registry_drop_draining forgets the instance's draining anchors.
caller_registry_drop_draining :: proc(instance_id: string) {
	caller_registry_remove(instance_id, draining = true)
}

@(private = "file")
caller_registry_remove :: proc(instance_id: string, draining: bool) {
	sync.mutex_lock(&caller_registry_mutex)
	defer sync.mutex_unlock(&caller_registry_mutex)
	for i := len(caller_registry) - 1; i >= 0; i -= 1 {
		if caller_registry[i].instance_id != instance_id || (caller_registry[i].draining_until_ms != 0) != draining do continue
		delete(caller_registry[i].instance_id, runtime.heap_allocator())
		delete(caller_registry[i].token_hash, runtime.heap_allocator())
		unordered_remove(&caller_registry, i)
	}
}

// caller_registry_drain marks the instance's current anchor as draining until
// until_ms: the moved-aside run keeps resolving while a new launch anchors anew.
caller_registry_drain :: proc(instance_id: string, until_ms: i64) {
	sync.mutex_lock(&caller_registry_mutex)
	defer sync.mutex_unlock(&caller_registry_mutex)
	for &anchor in caller_registry {
		if anchor.instance_id == instance_id && anchor.draining_until_ms == 0 {
			anchor.draining_until_ms = until_ms
			return
		}
	}
}

// caller_registry_reset empties the registry (tests, and nothing else).
caller_registry_reset :: proc() {
	sync.mutex_lock(&caller_registry_mutex)
	defer sync.mutex_unlock(&caller_registry_mutex)
	for anchor in caller_registry {
		delete(anchor.instance_id, runtime.heap_allocator())
		delete(anchor.token_hash, runtime.heap_allocator())
	}
	clear(&caller_registry)
	sync.atomic_store(&caller_registry_last_refresh_ns, 0)
}

// caller_registry_anchor_of returns the (instance, launch key) whose root is p,
// temp-allocated.
@(private = "file")
caller_registry_anchor_of :: proc(p: Caller_Process) -> (instance_id, token_hash: string, draining, found: bool) {
	sync.mutex_lock(&caller_registry_mutex)
	defer sync.mutex_unlock(&caller_registry_mutex)
	for anchor in caller_registry {
		if anchor.root.pid == p.pid && anchor.root.start == p.start {
			return strings.clone(anchor.instance_id, context.temp_allocator), strings.clone(anchor.token_hash, context.temp_allocator), anchor.draining_until_ms != 0, true
		}
	}
	return "", "", false, false
}

// caller_registry_match walks from peer up its parent chain to a registered launch
// root and returns that launch's current local record.
caller_registry_match :: proc(peer: Caller_Process) -> (Bridge_Local_Agent_Token_Record, bool) {
	cur := peer
	for _ in 0..<CALLER_CHAIN_MAX_DEPTH {
		if instance_id, token_hash, draining, anchored := caller_registry_anchor_of(cur); anchored {
			if draining do return bridge_agent_token_draining(instance_id, token_hash)
			return bridge_agent_token_current(instance_id, token_hash)
		}
		if cur.ppid <= 1 do return {}, false
		parent, alive := caller_process_reader(cur.ppid)
		// A parent always starts no later than its child; anything else is a
		// recycled pid, not this process's parent.
		if !alive || parent.pid != cur.ppid || parent.start > cur.start do return {}, false
		cur = parent
	}
	return {}, false
}

// caller_registry_refresh rebuilds anchors from the anchor source (bridge restart,
// PTY host restart of a child). seen is the refresh generation the caller observed
// before its miss. Refreshes are serialised: when one completed while this caller
// waited for the lock, it returns at once (the caller re-matches against its
// result). New PTY host queries start at most once per
// CALLER_REFRESH_MIN_INTERVAL_NS, so an unidentified caller cannot make every
// request a round of them. Returns whether it queried the source.
caller_registry_refresh :: proc(seen: u64) -> bool {
	sync.mutex_lock(&caller_refresh_mutex)
	defer sync.mutex_unlock(&caller_refresh_mutex)
	if sync.atomic_load(&caller_refresh_generation) != seen do return false
	now := time.to_unix_nanoseconds(time.now())
	last := sync.atomic_load(&caller_registry_last_refresh_ns)
	if last != 0 && now - last < CALLER_REFRESH_MIN_INTERVAL_NS do return false
	source := caller_anchor_source
	if source == nil do return false
	sightings, listed := source(context.temp_allocator)
	sync.atomic_store(&caller_registry_last_refresh_ns, time.to_unix_nanoseconds(time.now()))
	defer sync.atomic_add(&caller_refresh_generation, 1)
	if !listed do return true
	for s in sightings {
		if _, current := bridge_agent_token_current(s.instance_id, s.token_hash); !current do continue
		_ = caller_registry_put(s.instance_id, s.token_hash, s.pid)
	}
	return true
}

// caller_anchor_source_pty_host lists the PTY host's live children and keeps those
// whose spawn spec carries the instance's current launch key (StartupLaunch), with
// the pid the daemon reports for it.
caller_anchor_source_pty_host :: proc(allocator := context.allocator) -> ([]Caller_Anchor_Sighting, bool) {
	socket := bridge_pty_liveness_socket()
	defer delete(socket)
	if socket == "" do return nil, false
	reply, listed := bridge_pty_host_list(socket)
	if !listed do return nil, false
	defer pty_host_reply_delete(reply)
	out := make([dynamic]Caller_Anchor_Sighting, allocator)
	for agent in reply.agents {
		if !agent.alive || agent.instance_id == "" do continue
		hash := bridge_agent_token_current_hash(agent.instance_id, allocator)
		if hash == "" do continue
		pid, verified := bridge_pty_host_startup_launch(socket, agent.instance_id, hash)
		if !verified || pid <= 0 do continue
		append(&out, Caller_Anchor_Sighting{instance_id = strings.clone(agent.instance_id, allocator), token_hash = hash, pid = pid})
	}
	return out[:], true
}
