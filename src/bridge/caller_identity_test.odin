package main

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import agent_runtime "odin_test:lib/agent_runtime"
import local_socket "odin_test:lib/local_socket"

// Caller identity tests run against a fake process table: pids from
// CALLER_TEST_PID_BASE up are far above any kernel pid_max, so they never collide
// with real processes, and every other pid falls through to the real OS reader.
// That keeps the swapped reader harmless for tests running concurrently.

CALLER_TEST_PID_BASE :: i32(0x4000_0000)

caller_test_mutex: sync.Mutex
caller_test_table: map[i32]Caller_Process
caller_test_pid_seq: i32
// Serialises the tests that swap the anchor source or reset the refresh throttle.
caller_test_source_mutex: sync.Mutex
caller_test_sightings: [dynamic]Caller_Anchor_Sighting

caller_test_reader :: proc(pid: i32) -> (Caller_Process, bool) {
	if pid >= CALLER_TEST_PID_BASE {
		sync.mutex_lock(&caller_test_mutex)
		defer sync.mutex_unlock(&caller_test_mutex)
		p, ok := caller_test_table[pid]
		return p, ok
	}
	return caller_process_os_read(pid)
}

caller_test_install :: proc() {
	sync.mutex_lock(&caller_test_mutex)
	if caller_test_table == nil do caller_test_table = make(map[i32]Caller_Process, runtime.heap_allocator())
	sync.mutex_unlock(&caller_test_mutex)
	caller_process_reader = caller_test_reader
}

// caller_test_spawn adds a live fake process; start defaults to "after its parent".
caller_test_spawn :: proc(ppid: i32, start: i64 = -1) -> Caller_Process {
	pid := CALLER_TEST_PID_BASE + sync.atomic_add(&caller_test_pid_seq, 1)
	sync.mutex_lock(&caller_test_mutex)
	defer sync.mutex_unlock(&caller_test_mutex)
	s := start
	if s < 0 {
		s = 1000
		if parent, ok := caller_test_table[ppid]; ok do s = parent.start + 1
	}
	p := Caller_Process{pid = pid, ppid = ppid, start = s}
	caller_test_table[pid] = p
	return p
}

caller_test_set :: proc(p: Caller_Process) {
	sync.mutex_lock(&caller_test_mutex)
	defer sync.mutex_unlock(&caller_test_mutex)
	caller_test_table[p.pid] = p
}

caller_test_kill :: proc(pid: i32) {
	sync.mutex_lock(&caller_test_mutex)
	defer sync.mutex_unlock(&caller_test_mutex)
	delete_key(&caller_test_table, pid)
}

// caller_test_record adds a current agent record (launch key = sha1(token)) and
// returns its hash; caller_test_forget removes it again.
caller_test_record :: proc(instance_id, token: string) -> string {
	hash := bridge_local_hash_token(token)
	sync.mutex_lock(&bridge_local_token_mutex)
	defer sync.mutex_unlock(&bridge_local_token_mutex)
	if bridge_local_token_records == nil do bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, runtime.heap_allocator())
	heap := runtime.heap_allocator()
	append(&bridge_local_token_records, Bridge_Local_Agent_Token_Record{
		token_hash = strings.clone(hash, heap), agent_instance_id = strings.clone(instance_id, heap), instance_token = strings.clone("hit_test", heap), role = .Agent,
	})
	return hash
}

caller_test_invalidate :: proc(hash: string) {
	sync.mutex_lock(&bridge_local_token_mutex)
	defer sync.mutex_unlock(&bridge_local_token_mutex)
	for &rec in bridge_local_token_records do if rec.token_hash == hash do rec.invalidated_at_unix_ms = 1
}

caller_test_forget :: proc(instance_id: string, hashes: ..string) {
	caller_registry_drop(instance_id)
	sync.mutex_lock(&bridge_local_token_mutex)
	defer sync.mutex_unlock(&bridge_local_token_mutex)
	for i := len(bridge_local_token_records) - 1; i >= 0; i -= 1 {
		for h in hashes do if bridge_local_token_records[i].token_hash == h {
			rec := bridge_local_token_records[i]
			heap := runtime.heap_allocator()
			delete(rec.token_hash, heap); delete(rec.agent_instance_id, heap); delete(rec.instance_token, heap)
			unordered_remove(&bridge_local_token_records, i)
			break
		}
	}
	for h in hashes do delete(h)
}

caller_test_conn :: proc(p: Caller_Process) -> Caller_Conn {
	return caller_conn_accept(.Unix, int(p.pid), true)
}

// One agent launch: root -> shell -> ham-ctl, anchored at the root.
Caller_Test_Agent :: struct {
	instance_id, token, hash: string,
	root, shell, ctl:         Caller_Process,
}

caller_test_agent :: proc(t: ^testing.T, instance_id, token: string) -> Caller_Test_Agent {
	a := Caller_Test_Agent{instance_id = instance_id, token = token}
	a.hash = caller_test_record(instance_id, token)
	a.root = caller_test_spawn(1)
	a.shell = caller_test_spawn(a.root.pid)
	a.ctl = caller_test_spawn(a.shell.pid)
	testing.expect(t, caller_registry_put(instance_id, a.hash, a.root.pid), "anchor the launch root")
	return a
}

@(test)
test_caller_identity_parse_proc_stat :: proc(t: ^testing.T) {
	// comm may hold spaces and ')' — fields come after the LAST ')'.
	line := "4242 (a) b (c)) S 77 4242 4242 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 987654 1000 10"
	p, ok := caller_process_parse_stat(4242, line)
	testing.expect(t, ok)
	testing.expect_value(t, p.pid, i32(4242))
	testing.expect_value(t, p.ppid, i32(77))
	testing.expect_value(t, p.start, i64(987654))
	_, zombie := caller_process_parse_stat(4242, "4242 (sh) Z 77 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 987654 0 0")
	testing.expect(t, !zombie, "a zombie is not a live caller")
	_, short := caller_process_parse_stat(4242, "4242 (sh) S 77")
	testing.expect(t, !short, "a truncated stat line is refused")
}

@(test)
test_caller_identity_in_tree_caller_resolves :: proc(t: ^testing.T) {
	caller_test_install()
	a := caller_test_agent(t, "inst_caller_tree_a", "hlat_caller_tree_a")
	defer caller_test_forget(a.instance_id, a.hash)

	for p in ([]Caller_Process{a.ctl, a.shell, a.root}) {
		conn := caller_test_conn(p)
		defer caller_conn_destroy(&conn)
		// No token at all: identity comes from the process.
		rec, method, ok := caller_identity_authenticate_with(&conn, "", true)
		testing.expect(t, ok, "a process in the agent's tree is that agent")
		testing.expect_value(t, method, Caller_Identity_Method.Process_Tree)
		testing.expect_value(t, rec.agent_instance_id, a.instance_id)
	}
	conn := caller_test_conn(a.ctl)
	defer caller_conn_destroy(&conn)
	instance, method, ok := caller_identity_resolve(&conn, "")
	when agent_runtime.CALLER_IDENTIFIED_BY_PROCESS {
		testing.expect(t, ok && method == .Process_Tree && instance == a.instance_id, "resolve() answers the instance")
	} else {
		testing.expect(t, !ok, "without process identity a tokenless call is refused")
	}
}

@(test)
test_caller_identity_outside_tree_refused_even_with_token :: proc(t: ^testing.T) {
	caller_test_install()
	a := caller_test_agent(t, "inst_caller_out_a", "hlat_caller_out_a")
	b := caller_test_agent(t, "inst_caller_out_b", "hlat_caller_out_b")
	defer caller_test_forget(a.instance_id, a.hash)
	defer caller_test_forget(b.instance_id, b.hash)

	// An unrelated process (parent: init) that read A's token from A's run dir.
	stranger := caller_test_spawn(1)
	conn := caller_test_conn(stranger)
	defer caller_conn_destroy(&conn)
	_, _, with_token := caller_identity_authenticate_with(&conn, a.token, true)
	testing.expect(t, !with_token, "A's token does not make an outsider A")
	_, _, without := caller_identity_authenticate_with(&conn, "", true)
	testing.expect(t, !without, "no token, no tree: refused")

	// Agent B presenting A's token is still B, never A.
	b_conn := caller_test_conn(b.ctl)
	defer caller_conn_destroy(&b_conn)
	rec, _, ok := caller_identity_authenticate_with(&b_conn, a.token, true)
	testing.expect(t, ok && rec.agent_instance_id == b.instance_id, "B is identified as B whatever token it sends")

	// Loopback TCP has no peer process.
	tcp := caller_conn_accept(.TCP, int(a.ctl.pid), true)
	defer caller_conn_destroy(&tcp)
	_, _, over_tcp := caller_identity_authenticate_with(&tcp, a.token, true)
	testing.expect(t, !over_tcp, "agent calls over TCP are refused under process identity")
	_, _, nil_conn := caller_identity_authenticate_with(nil, a.token, true)
	testing.expect(t, !nil_conn, "no connection, no identity")
}

@(test)
test_caller_identity_pid_reuse_is_refused :: proc(t: ^testing.T) {
	caller_test_install()
	a := caller_test_agent(t, "inst_caller_reuse_a", "hlat_caller_reuse_a")
	defer caller_test_forget(a.instance_id, a.hash)

	// The connecting process exited and its pid now belongs to someone else that
	// holds the inherited descriptor: the start time no longer matches.
	conn := caller_test_conn(a.ctl)
	defer caller_conn_destroy(&conn)
	caller_test_set(Caller_Process{pid = a.ctl.pid, ppid = 1, start = a.ctl.start + 500})
	_, _, ok := caller_identity_authenticate_with(&conn, "", true)
	testing.expect(t, !ok, "a recycled peer pid is not the process that connected")

	// A process whose recorded parent pid was recycled by a younger process: the
	// "parent" started after the child, so the chain is broken there.
	young_parent := caller_test_spawn(a.root.pid, start = 10_000)
	orphan := caller_test_spawn(young_parent.pid, start = 5_000)
	orphan_conn := caller_test_conn(orphan)
	defer caller_conn_destroy(&orphan_conn)
	_, _, spliced := caller_identity_authenticate_with(&orphan_conn, "", true)
	testing.expect(t, !spliced, "a parent younger than its child is a recycled pid")

	// The anchor itself was recycled: same pid, different start.
	caller_test_set(Caller_Process{pid = a.root.pid, ppid = 1, start = a.root.start + 1})
	shell_conn := caller_test_conn(a.shell)
	defer caller_conn_destroy(&shell_conn)
	_, _, reused_root := caller_identity_authenticate_with(&shell_conn, "", true)
	testing.expect(t, !reused_root, "a recycled launch-root pid anchors nothing")
}

@(test)
test_caller_identity_connection_is_bound :: proc(t: ^testing.T) {
	caller_test_install()
	a := caller_test_agent(t, "inst_caller_bind_a", "hlat_caller_bind_a")
	b := caller_test_agent(t, "inst_caller_bind_b", "hlat_caller_bind_b")
	defer caller_test_forget(a.instance_id, a.hash)
	defer caller_test_forget(b.instance_id, b.hash)

	conn := caller_test_conn(a.ctl)
	defer caller_conn_destroy(&conn)
	_, _, first := caller_identity_authenticate_with(&conn, "", true)
	testing.expect(t, first && conn.bound_instance == a.instance_id, "first request binds the connection")
	// Re-anchor the same peer under B (simulates any path by which the same
	// connection would later resolve elsewhere): the binding refuses it.
	caller_registry_drop(a.instance_id)
	testing.expect(t, caller_registry_put(b.instance_id, b.hash, a.root.pid))
	_, _, switched := caller_identity_authenticate_with(&conn, "", true)
	testing.expect(t, !switched, "a bound connection never changes identity")
}

@(test)
test_caller_identity_agent_restart_refuses_old_tree :: proc(t: ^testing.T) {
	caller_test_install()
	old := caller_test_agent(t, "inst_caller_restart", "hlat_caller_restart_run1")
	// Restart: the old launch's record is invalidated, a new launch is recorded
	// and its root anchored at spawn (bridge_agent_remember_process).
	caller_test_invalidate(old.hash)
	new_hash := caller_test_record(old.instance_id, "hlat_caller_restart_run2")
	defer caller_test_forget(old.instance_id, old.hash, new_hash)
	new_root := caller_test_spawn(1)
	new_ctl := caller_test_spawn(new_root.pid)
	testing.expect(t, caller_registry_put(old.instance_id, new_hash, new_root.pid))

	old_conn := caller_test_conn(old.ctl)
	defer caller_conn_destroy(&old_conn)
	_, _, old_ok := caller_identity_authenticate_with(&old_conn, old.token, true)
	testing.expect(t, !old_ok, "the superseded launch's tree is refused")

	new_conn := caller_test_conn(new_ctl)
	defer caller_conn_destroy(&new_conn)
	rec, _, new_ok := caller_identity_authenticate_with(&new_conn, "", true)
	testing.expect(t, new_ok && rec.token_hash == new_hash, "the new launch's tree is the instance, on its new record")

	// An anchor whose launch key is no longer current (stop invalidated it
	// before the anchor was dropped) identifies nothing.
	caller_test_invalidate(new_hash)
	again := caller_test_conn(new_ctl)
	defer caller_conn_destroy(&again)
	_, _, stopped := caller_identity_authenticate_with(&again, "", true)
	testing.expect(t, !stopped, "a stopped launch is refused")
}

caller_test_fake_source :: proc(allocator := context.allocator) -> ([]Caller_Anchor_Sighting, bool) {
	out := make([]Caller_Anchor_Sighting, len(caller_test_sightings), allocator)
	copy(out, caller_test_sightings[:])
	return out, true
}

@(test)
test_caller_identity_bridge_restart_rebuilds_from_pty_host_list :: proc(t: ^testing.T) {
	caller_test_install()
	sync.mutex_lock(&caller_test_source_mutex)
	defer sync.mutex_unlock(&caller_test_source_mutex)

	// Agents launched before the restart: their trees are alive under the PTY
	// host, their records are on disk, but the in-memory registry is empty.
	a_hash := caller_test_record("inst_caller_rebuild_a", "hlat_caller_rebuild_a")
	stale_hash := caller_test_record("inst_caller_rebuild_b", "hlat_caller_rebuild_b_old")
	caller_test_invalidate(stale_hash)
	defer caller_test_forget("inst_caller_rebuild_a", a_hash)
	defer caller_test_forget("inst_caller_rebuild_b", stale_hash)
	a_root := caller_test_spawn(1)
	a_ctl := caller_test_spawn(caller_test_spawn(a_root.pid).pid)
	b_root := caller_test_spawn(1)
	b_ctl := caller_test_spawn(b_root.pid)
	// The faked PTY host list: A on its current launch key, B on a superseded one.
	caller_test_sightings = make([dynamic]Caller_Anchor_Sighting, runtime.heap_allocator())
	append(&caller_test_sightings,
		Caller_Anchor_Sighting{instance_id = "inst_caller_rebuild_a", token_hash = a_hash, pid = a_root.pid},
		Caller_Anchor_Sighting{instance_id = "inst_caller_rebuild_b", token_hash = stale_hash, pid = b_root.pid})
	// Swap the source in only once the fake list is complete; restore it before
	// the list (and the hashes it borrows) is freed. Defers run in reverse order.
	defer { delete(caller_test_sightings); caller_test_sightings = nil }
	saved := caller_anchor_source
	caller_anchor_source = caller_test_fake_source
	defer caller_anchor_source = saved

	sync.atomic_store(&caller_registry_last_refresh_ns, 0)
	conn := caller_test_conn(a_ctl)
	defer caller_conn_destroy(&conn)
	rec, method, ok := caller_identity_authenticate_with(&conn, "", true)
	testing.expect(t, ok && method == .Process_Tree && rec.agent_instance_id == "inst_caller_rebuild_a", "a miss refreshes from the PTY host list and retries once")

	sync.atomic_store(&caller_registry_last_refresh_ns, 0)
	b_conn := caller_test_conn(b_ctl)
	defer caller_conn_destroy(&b_conn)
	_, _, b_ok := caller_identity_authenticate_with(&b_conn, "", true)
	testing.expect(t, !b_ok, "a PTY host child on a superseded launch key is not re-anchored")

	// The refresh is throttled: right after one, a second miss does not query again.
	stranger := caller_test_spawn(1)
	s_conn := caller_test_conn(stranger)
	defer caller_conn_destroy(&s_conn)
	testing.expect(t, !caller_registry_refresh(), "refresh is throttled")
	_, _, s_ok := caller_identity_authenticate_with(&s_conn, "", true)
	testing.expect(t, !s_ok)
}

@(test)
test_caller_identity_token_mode_without_process_identity :: proc(t: ^testing.T) {
	// The Windows behaviour (by_process=false): the per-launch token is the credential.
	hash := caller_test_record("inst_caller_token_mode", "hlat_caller_token_mode")
	defer caller_test_forget("inst_caller_token_mode", hash)
	tcp := caller_conn_accept(.TCP, 0, false)
	defer caller_conn_destroy(&tcp)
	rec, method, ok := caller_identity_authenticate_with(&tcp, "hlat_caller_token_mode", false)
	testing.expect(t, ok && method == .Token && rec.agent_instance_id == "inst_caller_token_mode")
	_, _, bad := caller_identity_authenticate_with(&tcp, "hlat_caller_token_mode_wrong", false)
	testing.expect(t, !bad)
	caller_test_invalidate(hash)
	_, _, rotated := caller_identity_authenticate_with(&tcp, "hlat_caller_token_mode", false)
	testing.expect(t, !rotated, "an invalidated (previous-launch) token is refused")
}

@(test)
test_caller_identity_exported_token_and_shim :: proc(t: ^testing.T) {
	// The ham-ctl path lookup inside the shim renderer allocates; keep it temporary.
	context.allocator = context.temp_allocator
	when agent_runtime.CALLER_IDENTIFIED_BY_PROCESS {
		testing.expect_value(t, caller_identity_exported_token("hlat_x"), "")
		env := bridge_prespawn_env("/tmp/caller-identity-run", "unix:/tmp/b.sock", "hlat_secret_x", "inst_x")
		for e in env do testing.expectf(t, !strings.contains(e, "hlat_secret_x"), "env leaks the token: %s", e)
		blanked := false
		for e in env do if e == "HEIMDALL_AGENT_TOKEN=" do blanked = true
		testing.expect(t, blanked, "the token variable is set empty, masking any inherited value")
		if shim, ok := bridge_bootstrap_render_ham_ctl_shim("unix:/tmp/b.sock", "hlat_secret_x", "inst_x"); ok {
			testing.expect(t, !strings.contains(shim, "hlat_secret_x") && !strings.contains(shim, "HEIMDALL_AGENT_TOKEN"), "shim leaks the token")
			testing.expect(t, strings.contains(shim, "HEIMDALL_BRIDGE_ENDPOINT") && strings.contains(shim, "HEIMDALL_AGENT_INSTANCE_ID"))
		}
	} else {
		testing.expect_value(t, caller_identity_exported_token("hlat_x"), "hlat_x")
	}
}

@(test)
test_caller_identity_real_socket_and_proc_chain :: proc(t: ^testing.T) {
	// The real OS path, no fakes: the peer of a socketpair is this process
	// (SO_PEERCRED / LOCAL_PEERPID), and its parent chain is read from the OS.
	when !agent_runtime.CALLER_IDENTIFIED_BY_PROCESS do return
	a, b, paired := local_socket.pair()
	if !testing.expect(t, paired) do return
	defer { local_socket.close(a); local_socket.close(b) }
	pid, has_peer := local_socket.peer_pid(a)
	testing.expect_value(t, pid, os.get_pid())
	self, read := caller_process_os_read(i32(pid))
	if !testing.expect(t, has_peer && read, "this process is readable") do return

	// Anchored at our PARENT: the walk climbs one real ppid hop.
	hash := caller_test_record("inst_caller_real_proc", "hlat_caller_real_proc")
	defer caller_test_forget("inst_caller_real_proc", hash)
	parent, parent_read := caller_process_os_read(self.ppid)
	if !testing.expect(t, parent_read && parent.start <= self.start, "the real parent predates us") do return
	testing.expect(t, caller_registry_put("inst_caller_real_proc", hash, self.ppid))
	conn := caller_conn_accept(.Unix, pid, has_peer)
	defer caller_conn_destroy(&conn)
	rec, method, ok := caller_identity_authenticate(&conn, "")
	testing.expect(t, ok && method == .Process_Tree && rec.agent_instance_id == "inst_caller_real_proc", "a real descendant of the launch root is identified")
}
