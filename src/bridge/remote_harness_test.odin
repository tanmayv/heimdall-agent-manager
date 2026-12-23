#+build !windows
package main

// C3.1 review round 1: boot, restore, save and drain driven against a real loopback
// HTTP state server and real processes (plan rev 3 §3.1, §3.2, §3.7).

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import procs "odin_test:supervisor/procs"
import httpc "odin_test:lib/httpc"

// ---- A minimal state server (the Worker's container routes) -------------------------

@(private = "file")
Fake_Reply :: struct {
	status:   int,
	headers:  string, // extra header lines, each ending in \r\n
	body:     []byte,
	stall_ms: int,
}

@(private = "file")
Fake_Request :: struct {
	method, path, auth: string,
	body:               []byte,
}

@(private = "file")
State_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	mu:       sync.Mutex,
	replies:  [dynamic]Fake_Reply,
	requests: [dynamic]Fake_Request,
	th:       ^thread.Thread,
	stop:     bool,
}

@(private = "file")
server_start :: proc(s: ^State_Server) {
	context.allocator = runtime.heap_allocator()
	l, err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	assert(err == nil)
	s.listener = l
	ep, _ := net.bound_endpoint(l)
	s.port = ep.port
	s.replies = make([dynamic]Fake_Reply, runtime.heap_allocator())
	s.requests = make([dynamic]Fake_Request, runtime.heap_allocator())
	s.th = thread.create_and_start_with_poly_data(s, proc(s: ^State_Server) {
		context.allocator = runtime.heap_allocator()
		for {
			client, _, aerr := net.accept_tcp(s.listener)
			if aerr != nil do return
			if sync.atomic_load(&s.stop) {net.close(client); return}
			server_serve(s, client)
			free_all(context.temp_allocator)
		}
	})
}

@(private = "file")
server_serve :: proc(s: ^State_Server, client: net.TCP_Socket) {
	defer net.close(client)
	buf := make([dynamic]u8, 0, 4096)
	chunk: [8192]u8
	header_end := -1
	for header_end < 0 {
		n, err := net.recv_tcp(client, chunk[:])
		if err != nil || n == 0 do return
		append(&buf, ..chunk[:n])
		header_end = strings.index(string(buf[:]), "\r\n\r\n")
	}
	head := string(buf[:header_end])
	content_length := 0
	method, path, auth: string
	lines := strings.split(head, "\r\n", context.temp_allocator)
	parts := strings.split(lines[0], " ", context.temp_allocator)
	method, path = strings.clone(parts[0]), strings.clone(parts[1])
	for line in lines[1:] {
		colon := strings.index_byte(line, ':')
		if colon < 0 do continue
		name, value := strings.to_lower(line[:colon], context.temp_allocator), strings.trim_space(line[colon + 1:])
		if name == "content-length" do content_length, _ = strconv.parse_int(value)
		if name == "authorization" do auth = strings.clone(value)
	}
	for len(buf) - (header_end + 4) < content_length {
		n, err := net.recv_tcp(client, chunk[:])
		if err != nil || n == 0 do break
		append(&buf, ..chunk[:n])
	}
	body := make([]byte, content_length)
	copy(body, buf[header_end + 4:])
	sync.mutex_lock(&s.mu)
	append(&s.requests, Fake_Request{method = method, path = path, auth = auth, body = body})
	reply := Fake_Reply{status = 200, body = transmute([]byte)string("{}")}
	if len(s.replies) > 0 {reply = s.replies[0]; ordered_remove(&s.replies, 0)}
	sync.mutex_unlock(&s.mu)
	if reply.stall_ms > 0 do time.sleep(time.Duration(reply.stall_ms) * time.Millisecond)
	resp := fmt.tprintf("HTTP/1.1 %d X\r\nContent-Length: %d\r\nConnection: close\r\n%s\r\n", reply.status, len(reply.body), reply.headers)
	_, _ = net.send_tcp(client, transmute([]byte)resp)
	_, _ = net.send_tcp(client, reply.body)
}

@(private = "file")
server_reply :: proc(s: ^State_Server, r: Fake_Reply) {
	sync.mutex_lock(&s.mu)
	append(&s.replies, r)
	sync.mutex_unlock(&s.mu)
}

@(private = "file")
server_stop :: proc(s: ^State_Server) {
	sync.atomic_store(&s.stop, true)
	// Wake the accept with one connection, then close.
	if conn, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = s.port}); err == nil do net.close(conn)
	thread.join(s.th)
	thread.destroy(s.th)
	net.close(s.listener)
}

// ---- Remote-mode globals for a test ------------------------------------------------

@(private = "file")
Remote_Saved :: struct {
	boot:     Remote_Boot,
	active:   bool,
	draining: bool,
	ready:    bool,
	no_save:  bool,
	fallback: bool,
	saver:    Remote_State_Saver,
	exit:     proc(code: int),
}

@(private = "file")
remote_begin :: proc(port: int, pair := true) -> Remote_Saved {
	saved := Remote_Saved{boot = bridge_remote, active = bridge_remote_active, draining = bridge_remote_draining, ready = bridge_remote_state_ready, no_save = bridge_remote_no_save, fallback = bridge_remote_fallback_restore, saver = bridge_remote_saver, exit = bridge_remote_exit}
	bridge_remote = Remote_Boot{owner = "usr_h", hub_url = "https://hub.example", state_url = fmt.aprintf("http://127.0.0.1:%d/v1/c/usr_h/state", port), state_token = "statetok-h"}
	if pair {bridge_remote.pair_code = "PAIR"; bridge_remote.pair_salt = "salt"}
	bridge_remote_saver = {}
	sync.atomic_store(&bridge_remote_active, true)
	sync.atomic_store(&bridge_remote_draining, false)
	sync.atomic_store(&bridge_remote_state_ready, false)
	sync.atomic_store(&bridge_remote_no_save, false)
	bridge_remote_fallback_restore = false
	return saved
}

@(private = "file")
remote_end :: proc(saved: Remote_Saved) {
	remote_state_saver_stop(&bridge_remote_saver)
	time.sleep(50 * time.Millisecond) // the saver thread sees stopping and returns
	bridge_remote = saved.boot
	sync.atomic_store(&bridge_remote_active, saved.active)
	sync.atomic_store(&bridge_remote_draining, saved.draining)
	sync.atomic_store(&bridge_remote_state_ready, saved.ready)
	sync.atomic_store(&bridge_remote_no_save, saved.no_save)
	bridge_remote_fallback_restore = saved.fallback
	bridge_remote_saver = saved.saver
	bridge_remote_exit = saved.exit
}

@(private = "file")
h_root :: proc(tag: string) -> string {
	return fmt.aprintf("%s/.cache/heimdall-tests/remote-h-%s-%d-%d", os.get_env("HOME", context.temp_allocator), tag, os.get_pid(), time.to_unix_nanoseconds(time.now()))
}

@(private = "file")
h_blob :: proc(files: [][2]string) -> []byte {
	src := h_root("blob")
	defer os.remove_all(src)
	for kv in files {
		rel, content := kv[0], kv[1]
		path, _ := filepath.join({src, rel}, context.temp_allocator)
		_ = bridge_retry_atomic_write(path, transmute([]byte)content)
	}
	blob, _, _ := remote_state_pack(src)
	return blob
}

@(private = "file")
gen_headers :: proc(served, next: int) -> string {
	return fmt.aprintf("X-Heimdall-Generation: %d\r\nX-Heimdall-Next-Generation: %d\r\n", served, next)
}

// ---- Restore ------------------------------------------------------------------------

@(test)
remote_harness_restore_against_a_state_server :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	srv: State_Server
	server_start(&srv); defer server_stop(&srv)
	blob := h_blob({{".config/heimdall/bridges/h/bridge-token.refresh", "hbf_g7"}, {".config/heimdall/config.toml", "cfg"}})
	Case :: struct {name: string, replies: []Fake_Reply, pair: bool, want: Remote_Boot_Outcome, fallback: bool}
	cases := []Case{
		{"200 newest", {{status = 200, headers = gen_headers(3, 4), body = blob}}, true, .Restored, false},
		{"200 fallback", {{status = 200, headers = gen_headers(2, 4), body = blob}}, false, .Restored, true},
		{"404 with pair", {{status = 404, body = transmute([]byte)string(`{"error":"no_state"}`)}}, true, .First_Boot, false},
		{"404 without pair", {{status = 404, body = transmute([]byte)string(`{"error":"no_state"}`)}}, false, .Report_And_Exit, false},
		{"410", {{status = 410, body = transmute([]byte)string(`{"error":"state_lost"}`)}}, true, .Report_And_Exit, false},
		{"5xx then 200", {{status = 503}, {status = 200, headers = gen_headers(3, 4), body = blob}}, false, .Restored, false},
		{"bad blob", {{status = 200, headers = gen_headers(3, 4), body = transmute([]byte)string("HRBS-garbage")}}, false, .Report_And_Exit, false},
		{"401", {{status = 401}}, false, .Exit, false},
	}
	for c in cases {
		for r in c.replies do server_reply(&srv, r)
		saved := remote_begin(srv.port, c.pair)
		root := h_root("restore")
		got := bridge_remote_restore_at_start(root)
		testing.expectf(t, got == c.want, "%s: got %v", c.name, got)
		testing.expectf(t, bridge_remote_fallback_restore == c.fallback, "%s: fallback %v", c.name, bridge_remote_fallback_restore)
		if c.want == .Restored {
			bytes, _ := os.read_entire_file(fmt.tprintf("%s/.config/heimdall/bridges/h/bridge-token.refresh", root), context.temp_allocator)
			testing.expectf(t, string(bytes) == "hbf_g7", "%s: credential restored", c.name)
			testing.expect_value(t, bridge_remote_saver.next_gen, i64(4))
			testing.expect(t, sync.atomic_load(&bridge_remote_state_ready), "ready after restore")
		}
		if c.want == .First_Boot do testing.expect(t, !sync.atomic_load(&bridge_remote_state_ready), "not ready on first boot until the first-boot save (nothing to save before the pin)")
		if c.want == .Report_And_Exit || c.want == .Exit do testing.expect(t, !sync.atomic_load(&bridge_remote_state_ready), "not ready")
		remote_end(saved)
		os.remove_all(root)
	}
	sync.mutex_lock(&srv.mu)
	for r in srv.requests {
		testing.expect(t, r.method == "GET" && r.path == "/v1/c/usr_h/state" && r.auth == "Bearer statetok-h", r.path)
	}
	sync.mutex_unlock(&srv.mu)
	// No absolute HOME: refuse, never unpack relative to the working directory.
	saved := remote_begin(srv.port)
	testing.expect_value(t, bridge_remote_restore_at_start(""), Remote_Boot_Outcome.Exit)
	testing.expect_value(t, bridge_remote_restore_at_start("relative/home"), Remote_Boot_Outcome.Exit)
	remote_end(saved)
}

@(test)
remote_harness_boot_fd_other_than_3_is_invalid_not_local :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	posix.setenv(REMOTE_BOOT_FD_ENV, "7", true)
	testing.expect_value(t, bridge_remote_boot_load(), Remote_Boot_Load.Invalid)
	testing.expect_value(t, os.get_env(REMOTE_BOOT_FD_ENV, context.temp_allocator), "")
	testing.expect_value(t, bridge_remote_boot_load(), Remote_Boot_Load.Not_Remote)
}

// ---- Save over HTTP -------------------------------------------------------------------

@(test)
remote_harness_put_lands_with_the_state_token :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	srv: State_Server
	server_start(&srv); defer server_stop(&srv)
	saved := remote_begin(srv.port); defer remote_end(saved)
	root := h_root("put"); defer os.remove_all(root)
	_ = bridge_retry_atomic_write(fmt.tprintf("%s/.config/heimdall/config.toml", root), transmute([]byte)string("cfg"))
	bridge_remote_root = root
	s := Remote_State_Saver{next_gen = 4, put = remote_state_http_put, snapshot = remote_state_snapshot_root, sleep = proc(ctx: rawptr, ms: int) {}}
	server_reply(&srv, {status = 200, body = transmute([]byte)string(`{"generation":4,"repeated":false}`)})
	remote_state_saver_mark_dirty(&s)
	testing.expect_value(t, remote_state_save(&s), Remote_Save_Result.Saved)
	testing.expect_value(t, s.next_gen, i64(5))
	sync.mutex_lock(&srv.mu); defer sync.mutex_unlock(&srv.mu)
	testing.expect_value(t, len(srv.requests), 1)
	r := srv.requests[0]
	testing.expect(t, r.method == "PUT" && r.path == "/v1/c/usr_h/state/4" && r.auth == "Bearer statetok-h", r.path)
	entries, err := remote_state_decode(r.body)
	testing.expect(t, err == "" && len(entries) == 1 && entries[0].path == ".config/heimdall/config.toml", "the blob of the root")
}

@(test)
remote_harness_drain_save_is_bounded_by_its_budget :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	srv: State_Server
	server_start(&srv); defer server_stop(&srv)
	saved := remote_begin(srv.port); defer remote_end(saved)
	root := h_root("stall"); defer os.remove_all(root)
	_ = bridge_retry_atomic_write(fmt.tprintf("%s/.config/heimdall/config.toml", root), transmute([]byte)string("cfg"))
	bridge_remote_root = root
	for _ in 0 ..< 4 do server_reply(&srv, {status = 200, stall_ms = 8_000, body = transmute([]byte)string(`{"generation":1}`)})
	s := Remote_State_Saver{next_gen = 1, put = remote_state_http_put, snapshot = remote_state_snapshot_root, sleep = proc(ctx: rawptr, ms: int) {time.sleep(time.Duration(ms) * time.Millisecond)}}
	// The saver thread is in the middle of a long sequence when the drain starts.
	busy := thread.create_and_start_with_poly_data(&s, proc(s: ^Remote_State_Saver) {
		remote_state_saver_mark_dirty(s)
		_ = remote_state_save(s)
	})
	time.sleep(300 * time.Millisecond)
	started := time.tick_now()
	ok := remote_drain_save(&s, 2_000)
	elapsed := time.tick_since(started)
	testing.expect(t, !ok, "a stalled store does not save")
	testing.expectf(t, elapsed < 3 * time.Second, "bounded by its 2 s budget (took %v), taking over the saver's sequence", elapsed)
	thread.join(busy); thread.destroy(busy)
}

// ---- Drain with real processes ----------------------------------------------------------

@(private = "file")
spawn_sh :: proc(script: string) -> posix.pid_t {
	c_script := strings.clone_to_cstring(script, context.temp_allocator)
	argv := []cstring{"/bin/sh", "-c", c_script, nil}
	pid := posix.fork()
	if pid == 0 {
		posix.setpgid(0, 0)
		posix.execv("/bin/sh", raw_data(argv))
		posix._exit(127)
	}
	return pid
}

@(private = "file")
Drain_Ctx :: struct {
	targets: []procs.Target,
	saver:   ^Remote_State_Saver,
}

@(test)
remote_harness_sigterm_drain_stops_agents_saves_and_exits_0_within_budget :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	srv: State_Server
	server_start(&srv); defer server_stop(&srv)
	saved := remote_begin(srv.port); defer remote_end(saved)
	root := h_root("drain"); defer os.remove_all(root)
	_ = bridge_retry_atomic_write(fmt.tprintf("%s/.config/heimdall/config.toml", root), transmute([]byte)string("cfg"))
	bridge_remote_root = root
	sync.atomic_store(&bridge_remote_state_ready, true)
	// Two fake agents: one stops on SIGTERM, one ignores it (killed at the 5 s grace).
	polite := spawn_sh(`while :; do sleep 0.1; done`)
	stubborn := spawn_sh(`trap '' TERM; while :; do sleep 0.1; done`)
	time.sleep(200 * time.Millisecond)
	targets := make([dynamic]procs.Target)
	for pid in ([]posix.pid_t{polite, stubborn}) {
		if id, ok := procs.identify(int(pid)); ok do append(&targets, procs.Target{id = id, group = true})
	}
	saver := Remote_State_Saver{next_gen = 1, put = remote_state_http_put, snapshot = remote_state_snapshot_root, sleep = proc(ctx: rawptr, ms: int) {}}
	remote_state_saver_mark_dirty(&saver)
	server_reply(&srv, {status = 200, body = transmute([]byte)string(`{"generation":1,"repeated":false}`)})
	dctx := Drain_Ctx{targets = targets[:], saver = &saver}
	started := time.tick_now()
	r := remote_drain(Remote_Drain_Deps{
		ctx = &dctx,
		stop_work = remote_drain_stop_work,
		stop_renewals = remote_drain_stop_renewals,
		stop_agents = proc(ctx: rawptr, grace_ms: int) -> (int, int) {
			res := procs.stop((^Drain_Ctx)(ctx).targets, grace_ms = grace_ms, wait_ms = 1_000)
			return res.signalled, res.survivors
		},
		save = proc(ctx: rawptr, budget_ms: int) -> bool {return remote_drain_save((^Drain_Ctx)(ctx).saver, budget_ms)},
	})
	elapsed := time.tick_since(started)
	for pid in ([]posix.pid_t{polite, stubborn}) {status: c.int; posix.waitpid(pid, &status, {})}
	testing.expect(t, r.stopped == 2 && r.survivors == 0, fmt.tprintf("agents stopped %d, survivors %d", r.stopped, r.survivors))
	testing.expect(t, r.saved && remote_drain_exit_code(r) == 0, "state saved, exit 0")
	testing.expect(t, bridge_remote_refuses_new_work(), "new work refused from step 1")
	testing.expectf(t, elapsed >= 5 * time.Second && elapsed < 8 * time.Second, "SIGKILL at the 5 s grace, well inside 30 s (took %v)", elapsed)
	sync.mutex_lock(&srv.mu)
	testing.expect(t, len(srv.requests) == 1 && srv.requests[0].method == "PUT", "the final PUT landed")
	sync.mutex_unlock(&srv.mu)
	// Before the state is restored a drain saves nothing (it would overwrite good state).
	sync.atomic_store(&bridge_remote_state_ready, false)
	h_saved_before_restore = false // a flag, not a panic (see the fallback-restore test)
	r2 := remote_drain(Remote_Drain_Deps{ctx = &dctx, stop_work = remote_drain_stop_work, stop_renewals = remote_drain_stop_renewals,
		stop_agents = proc(ctx: rawptr, grace_ms: int) -> (int, int) {return 0, 0},
		save = proc(ctx: rawptr, budget_ms: int) -> bool {h_saved_before_restore = true; return true}})
	testing.expect(t, r2.skipped_save && !h_saved_before_restore && remote_drain_exit_code(r2) == 0, "nothing to save, exit 0")
}

// ---- PID 1 -------------------------------------------------------------------------

// A real remote-entry PID 1 (in a forked child of the test): a SIGTERM to it reaches
// the bridge, which exits 0, and PID 1 exits with that status while an orphan of the
// bridge is still alive. A SIGTERM that arrives before the fork is forwarded too.
@(test)
remote_harness_pid1_forwards_sigterm_and_returns_the_bridge_status :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = context.temp_allocator
	// Everything the child needs is prepared here: the forked PID 1 allocates nothing.
	payload, _ := remote_boot_encode(Remote_Boot{owner = "o", hub_url = "h", state_url = "s", state_token = "t"})
	prep := remote_entry_prepare("/bin/sh", []string{"/bin/sh", "-c", `(sleep 5 &); trap 'exit 0' TERM; while :; do sleep 0.05; done`}, []string{"PATH=/usr/bin:/bin"}, payload)
	for early in ([]bool{false, true}) {
		pid1 := posix.fork()
		if pid1 == 0 {
			remote_entry_install_forwarder()
			if early do posix.raise(.SIGTERM) // before the bridge exists: kept and forwarded
			bridge, ok := remote_entry_spawn_prepared(prep)
			if !ok do posix._exit(90)
			posix._exit(c.int(remote_entry_supervise(bridge)))
		}
		if !early {
			time.sleep(400 * time.Millisecond)
			posix.kill(pid1, .SIGTERM)
		}
		started := time.tick_now()
		status: c.int
		exited := false
		for time.tick_since(started) < 5 * time.Second {
			r := posix.waitpid(pid1, &status, {.NOHANG})
			if r == pid1 {exited = true; break}
			time.sleep(20 * time.Millisecond)
		}
		if !exited {
			posix.kill(pid1, .SIGKILL)
			posix.waitpid(pid1, &status, {})
		}
		testing.expectf(t, exited, "early=%v: PID 1 exited within 5 s (the stop was not lost)", early)
		code := int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -1
		if early {
			// A stop before the bridge set its own handler ends it by the signal: PID 1
			// reports 128+15. What matters is that it is not lost.
			testing.expectf(t, exited && (code == 0 || code == 143), "early: PID 1 exits with the bridge's status (got %d)", code)
		} else {
			testing.expectf(t, exited && code == 0, "PID 1 exits with the bridge's 0 (got %d)", code)
		}
	}
}

// ---- Rotation racing the drain ------------------------------------------------------------

@(test)
remote_harness_rotation_racing_the_drain_ends_in_the_saved_blob :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	root := h_root("rot"); defer os.remove_all(root)
	refresh := fmt.tprintf("%s/.config/heimdall/bridges/h/bridge-token.refresh", root)
	request := fmt.tprintf("%s/.config/heimdall/bridges/h/bridge-token.refresh-request-v1", root)
	_ = bridge_retry_atomic_write(refresh, transmute([]byte)string("hbf_g1"))
	Rot :: struct {refresh, request: string, hold_ms: int}
	for c in ([]struct{hold_ms, wait_ms: int, want: string}{{400, 6_000, "hbf_g2"}, {2_000, 300, "request"}}) {
		rot := Rot{refresh = refresh, request = request, hold_ms = c.hold_ms}
		// A rotation in flight: it holds the rotation lock (as the renewal worker does),
		// writes its request journal, then commits the new pair.
		ready: sync.Sema
		Arg :: struct {rot: ^Rot, ready: ^sync.Sema}
		arg := Arg{&rot, &ready}
		th := thread.create_and_start_with_poly_data(&arg, proc(a: ^Arg) {
			sync.mutex_lock(&bridge_remote_rotation_mu)
			_ = bridge_retry_atomic_write(a.rot.request, transmute([]byte)string("req-1"))
			sync.sema_post(a.ready)
			time.sleep(time.Duration(a.rot.hold_ms) * time.Millisecond)
			_ = bridge_retry_atomic_write(a.rot.refresh, transmute([]byte)string("hbf_g2"))
			os.remove(a.rot.request)
			sync.mutex_unlock(&bridge_remote_rotation_mu)
		})
		sync.sema_wait(&ready)
		quiet := remote_drain_stop_renewals(nil, c.wait_ms)
		blob, _, ok := remote_state_pack(root, context.temp_allocator)
		entries, _ := remote_state_decode(blob)
		has := make(map[string]string)
		defer delete(has)
		for e in entries do has[e.path] = string(e.bytes)
		if c.want == "hbf_g2" {
			testing.expect(t, ok && quiet && has[".config/heimdall/bridges/h/bridge-token.refresh"] == "hbf_g2", "the drain waited: the new pair is saved")
		} else {
			testing.expect(t, ok && !quiet && ".config/heimdall/bridges/h/bridge-token.refresh-request-v1" in has, "still in flight: its request journal is saved for the next start")
		}
		thread.join(th); thread.destroy(th)
		_ = bridge_retry_atomic_write(refresh, transmute([]byte)string("hbf_g1"))
	}
}

// ---- Fallback restore -------------------------------------------------------------------

@(private = "file")
h_exit_code: int
@(private = "file")
h_exit_calls: int
@(private = "file")
h_saved_after_rejection: bool
@(private = "file")
h_saved_before_restore: bool

@(test)
remote_fallback_restore_with_a_spent_refresh_token_ends_in_needs_reenroll_no_loop :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	f := cs_setup("fb"); defer cs_teardown(f)
	saved := remote_begin(1); defer remote_end(saved)
	bridge_remote_fallback_restore = true
	sync.atomic_store(&bridge_remote_state_ready, true)
	h_exit_code, h_exit_calls = -1, 0
	bridge_remote_exit = proc(code: int) {h_exit_code = code; h_exit_calls += 1}
	// At start the bridge asks for one refresh at once (no waiting for expiry).
	bridge_remote_after_credential_start()
	needs, _ := bridge_credential_evaluate(cs_wall_ms(), cs_mono_ms())
	testing.expect(t, needs, "a refresh is due right after a fallback restore")
	cs_hub.mode = .Invalid_Grant // the restored refresh token was spent
	outcome, _ := cs_drive(f)
	testing.expect_value(t, outcome, Bridge_Renewal_Outcome.Final_Rejected)
	testing.expect_value(t, cs_hub.exchanges, 1)
	testing.expect(t, h_exit_calls == 1 && h_exit_code == 6, "exits once (state_stale), no loop")
	testing.expect(t, sync.atomic_load(&bridge_remote_no_save), "nothing more is saved")
	// A flag, not a panic: a panic here would leave bridge_test_config_mutex held and
	// hang the next test instead of failing this one.
	h_saved_after_rejection = false
	r := remote_drain(Remote_Drain_Deps{stop_work = remote_drain_stop_work, stop_renewals = remote_drain_stop_renewals,
		stop_agents = proc(ctx: rawptr, grace_ms: int) -> (int, int) {return 0, 0},
		save = proc(ctx: rawptr, budget_ms: int) -> bool {h_saved_after_rejection = true; return true}})
	testing.expect(t, r.skipped_save && !h_saved_after_rejection, "a drain after the rejection saves nothing")
	cs_hub.mode = .Ok
}

// ---- Drain step 1: new work refused before anything is touched -------------------------

@(private = "file")
h_fetched: bool

@(test)
remote_drain_refuses_launches_and_lease_pulls_before_anything_is_touched :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = context.temp_allocator
	saved := remote_begin(1); defer remote_end(saved)
	sync.atomic_store(&bridge_remote_draining, true)
	ok, detail, err := bridge_runtime_launch_agent("cmd_d", `{"agent_instance_id":"inst_drain"}`)
	testing.expect(t, !ok && strings.contains(detail, "stopping") && err.retry_after_ms > 0, detail)
	rec := Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_drain", instance_token = "tok"}
	h_fetched = false
	fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {h_fetched = true; return {}, .Connect}
	for method in ([]string{"agent.lease.next", "agent.lease.claim", "agent.lease.switch"}) {
		out := bridge_agent_lease_local_rpc("r1", method, []string{"api"}, "{}", rec, fetch)
		testing.expect(t, strings.contains(out, "remote_bridge_stopping"), method)
	}
	testing.expect(t, !h_fetched, "nothing sent to the hub")
	out := bridge_agent_lease_local_rpc("r2", "agent.lease.submit", []string{"api"}, "{}", rec, fetch)
	testing.expect(t, !strings.contains(out, "remote_bridge_stopping"), "submit still passes the drain gate")
}

// ---- Pruning ------------------------------------------------------------------------------

@(test)
remote_state_prune_never_touches_identity_and_keeps_files_named_like_classes :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	root := h_root("prune"); defer os.remove_all(root)
	files := []string{
		".config/heimdall/bridges/h/identity_key.previous",
		".config/heimdall/bridges/h/epoch_floor.previous",
		".local/share/heimdall/bridge/profile-secrets/runtime",
		".local/share/heimdall/bridge/cache/local-tokens.jsonl", // a namespace dir named "cache"
		".local/share/heimdall/bridge/ns/retry-journal-v1.json",
	}
	for p in files do _ = bridge_retry_atomic_write(fmt.tprintf("%s/%s", root, p), transmute([]byte)string("x"))
	blob, info, ok := remote_state_pack(root, context.temp_allocator, prune_first = true)
	entries, _ := remote_state_decode(blob)
	testing.expect(t, ok && info.pruned == 1 && len(entries) == 4, fmt.tprintf("pruned %d, kept %d", info.pruned, len(entries)))
	for e in entries do testing.expect(t, !strings.has_suffix(e.path, "retry-journal-v1.json"), e.path)
	// The saver's 413 path asks the snapshot to prune.
	bridge_remote_root = root
	pruned, _ := remote_state_snapshot_root(nil, true)
	full, _ := remote_state_snapshot_root(nil, false)
	testing.expect(t, len(pruned) < len(full), "snapshot honours prune")
	delete(pruned, runtime.heap_allocator()); delete(full, runtime.heap_allocator())
}

// ---- Review round 2 ----------------------------------------------------------------------

@(private = "file")
h_has :: proc(blob: []byte) -> map[string]string {
	entries, _ := remote_state_decode(blob)
	has := make(map[string]string, context.temp_allocator)
	for e in entries do has[e.path] = string(e.bytes)
	return has
}

// The recall embedding cache sits beside identity_key and grows to tens of thousands
// of files: it is never saved, and bulk data over the caps is dropped, never the
// identity or the credential pair.
@(test)
remote_state_a_large_recall_cache_and_bulk_data_never_stop_identity_and_credentials_saving :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	root := h_root("bulk"); defer os.remove_all(root)
	scope := ".config/heimdall/bridges/h/"
	for name in ([]string{"bridge-token", "bridge-token.refresh", "identity_key", "epoch_floor"}) {
		_ = bridge_retry_atomic_write(fmt.tprintf("%s/%s%s", root, scope, name), transmute([]byte)fmt.tprintf("v-%s", name))
	}
	for i in 0 ..< REMOTE_STATE_MAX_FILES + 200 {
		_ = bridge_retry_atomic_write(fmt.tprintf("%s/%srecall-embeddings/abc/%d", root, scope, i), transmute([]byte)string("emb"))
	}
	_ = bridge_retry_atomic_write(fmt.tprintf("%s/%sembedding/model.gguf", root, scope), transmute([]byte)string("gguf"))
	_ = bridge_retry_atomic_write(fmt.tprintf("%s/%sruntime-status.json", root, scope), transmute([]byte)string("{}"))
	// Bulk data that is saved normally, but more files than the cap allows.
	for i in 0 ..< REMOTE_STATE_MAX_FILES + 10 {
		_ = bridge_retry_atomic_write(fmt.tprintf("%s/.local/share/heimdall/bridge/inbox/m%05d.json", root, i), transmute([]byte)string("{}"))
	}
	blob, info, ok := remote_state_pack(root, context.temp_allocator)
	if !testing.expect(t, ok, "the snapshot succeeds") do return
	has := h_has(blob)
	for name in ([]string{"bridge-token", "bridge-token.refresh", "identity_key", "epoch_floor"}) {
		testing.expectf(t, has[fmt.tprintf("%s%s", scope, name)] == fmt.tprintf("v-%s", name), "%s saved", name)
	}
	for path in has {
		testing.expectf(t, !strings.contains(path, "recall-embeddings") && !strings.contains(path, "/embedding/") && !strings.has_suffix(path, "runtime-status.json"), "%s must not be saved", path)
	}
	testing.expect(t, len(has) <= REMOTE_STATE_MAX_FILES && info.dropped >= 10, fmt.tprintf("files %d dropped %d", len(has), info.dropped))
}

// A file that disappears between the listing and the read (an inbox message, a
// rotation journal removed right after its publish) is skipped, not a failed snapshot.
@(private = "file")
h_vanish_path: string

@(test)
remote_state_a_file_removed_during_the_walk_is_skipped :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	root := h_root("vanish"); defer os.remove_all(root)
	scope := fmt.tprintf("%s/.config/heimdall/bridges/h", root)
	_ = bridge_retry_atomic_write(fmt.tprintf("%s/bridge-token.refresh", scope), transmute([]byte)string("hbf"))
	h_vanish_path = fmt.aprintf("%s/bridge-token.refresh-request-v1", scope)
	defer delete(h_vanish_path)
	_ = bridge_retry_atomic_write(h_vanish_path, transmute([]byte)string("req"))
	_ = bridge_retry_atomic_write(fmt.tprintf("%s/.local/share/heimdall/bridge/inbox/gone/x.json", root), transmute([]byte)string("{}"))
	remote_state_walk_listed = proc(dir: string) {
		os.remove(h_vanish_path) // after the listing named it
		if strings.has_suffix(dir, "/inbox") do os.remove_all(fmt.tprintf("%s/gone", dir)) // a whole directory too
	}
	defer remote_state_walk_listed = nil
	blob, _, ok := remote_state_pack(root, context.temp_allocator)
	testing.expect(t, ok, "the snapshot succeeds")
	has := h_has(blob)
	testing.expect(t, has[".config/heimdall/bridges/h/bridge-token.refresh"] == "hbf", "the pair is saved")
	testing.expect(t, !(".config/heimdall/bridges/h/bridge-token.refresh-request-v1" in has), "the vanished journal is skipped")
}

// The drain retries a failed snapshot while its budget remains.
@(private = "file")
h_snap_failures: int

@(test)
remote_drain_save_retries_a_failed_snapshot_within_its_budget :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	saved := remote_begin(1); defer remote_end(saved)
	s := Remote_State_Saver{}
	h_snap_failures = 2
	s.snapshot = proc(ctx: rawptr, prune: bool) -> ([]byte, bool) {
		if h_snap_failures > 0 {h_snap_failures -= 1; return nil, false}
		return slice_clone_heap("blob"), true
	}
	s.put = proc(ctx: rawptr, gen: i64, body: []byte, timeout_ms: int, cancel: ^bool) -> (int, string, bool, bool) {return 200, `{"generation":1}`, true, true}
	s.sleep = proc(ctx: rawptr, ms: int) {}
	started := time.tick_now()
	testing.expect(t, remote_drain_save(&s, 2_000), "saved after two failed snapshots")
	testing.expect_value(t, h_snap_failures, 0)
	testing.expect(t, time.duration_milliseconds(time.tick_since(started)) < 2_000, "inside the budget")
	// Snapshots that never succeed end at the budget with false.
	h_snap_failures = 1_000_000
	started = time.tick_now()
	testing.expect(t, !remote_drain_save(&s, 600), "never saved")
	el := time.duration_milliseconds(time.tick_since(started))
	testing.expectf(t, el >= 350 && el < 1_200, "bounded by the budget (%.0f ms)", el)
	// After a final rejection the saver saves nothing, even forced.
	sync.atomic_store(&bridge_remote_no_save, true)
	h_snap_failures = 0
	puts_before := s.saves
	testing.expect_value(t, remote_state_save(&s, force = true), Remote_Save_Result.Clean)
	testing.expect_value(t, s.saves, puts_before)
}

@(private = "file")
slice_clone_heap :: proc(s: string) -> []byte {
	b := make([]byte, len(s), runtime.heap_allocator())
	copy(b, s)
	return b
}

// The REAL renewal loop holds the rotation lock around each attempt: a drain that
// starts while an exchange is in flight waits for it, and the loop then stops.
@(private = "file")
h_in_exchange: bool
@(private = "file")
h_release: bool

@(test)
remote_drain_waits_for_the_real_renewal_loop :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	f := cs_setup("loopdrain"); defer cs_teardown(f)
	saved := remote_begin(1); defer remote_end(saved)
	sync.atomic_store(&h_in_exchange, false)
	sync.atomic_store(&h_release, false)
	cs_hub.during = proc() {
		sync.atomic_store(&h_in_exchange, true)
		for !sync.atomic_load(&h_release) do time.sleep(5 * time.Millisecond)
	}
	defer cs_hub.during = nil
	bridge_credential_request_renewal("test")
	loop := thread.create_and_start_with_poly_data(f, proc(f: ^Cs_Fixture) {
		context.allocator = runtime.heap_allocator()
		bridge_credential_renewal_loop(&f.env)
	})
	deadline := time.tick_now()
	for !sync.atomic_load(&h_in_exchange) && time.duration_seconds(time.tick_since(deadline)) < 5 do time.sleep(5 * time.Millisecond)
	if !testing.expect(t, sync.atomic_load(&h_in_exchange), "the loop is exchanging") {
		sync.atomic_store(&h_release, true); sync.atomic_store(&bridge_hub_traffic_stopped, true)
		bridge_credential_request_renewal("test"); thread.join(loop); thread.destroy(loop)
		sync.atomic_store(&bridge_hub_traffic_stopped, false)
		return
	}
	remote_drain_stop_work(nil)
	releaser := thread.create_and_start(proc() {
		time.sleep(400 * time.Millisecond)
		sync.atomic_store(&h_release, true)
	})
	started := time.tick_now()
	quiet := remote_drain_stop_renewals(nil, 6_000)
	waited := time.duration_milliseconds(time.tick_since(started))
	testing.expectf(t, quiet && waited >= 300, "the drain waited for the exchange in flight (%.0f ms)", waited)
	thread.join(releaser); thread.destroy(releaser)
	// The loop sees the drain under the lock and returns (no new attempt).
	exchanges := cs_hub.exchanges
	bridge_credential_request_renewal("test")
	join_deadline := time.tick_now()
	for !thread.is_done(loop) && time.duration_seconds(time.tick_since(join_deadline)) < 5 do time.sleep(10 * time.Millisecond)
	testing.expect(t, thread.is_done(loop), "the renewal loop stopped for the drain")
	if !thread.is_done(loop) {sync.atomic_store(&bridge_hub_traffic_stopped, true); bridge_credential_request_renewal("test")}
	thread.join(loop); thread.destroy(loop)
	sync.atomic_store(&bridge_hub_traffic_stopped, false)
	testing.expect_value(t, cs_hub.exchanges, exchanges)
}

// The real signal path: SIGTERM → handler → semaphore → drain thread → exit seam.
@(private = "file")
h_sig_exit: int

@(test)
remote_sigterm_runs_the_real_drain_path_to_exit :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	saved := remote_begin(1); defer remote_end(saved)
	old_term, old_int: posix.sigaction_t
	posix.sigaction(.SIGTERM, nil, &old_term)
	posix.sigaction(.SIGINT, nil, &old_int)
	defer {posix.sigaction(.SIGTERM, &old_term, nil); posix.sigaction(.SIGINT, &old_int, nil)}
	sync.atomic_store(&h_sig_exit, -1)
	bridge_remote_exit = proc(code: int) {sync.atomic_store(&h_sig_exit, code)}
	// Not restored yet: the drain saves nothing and exits 0.
	sync.atomic_store(&bridge_remote_state_ready, false)
	bridge_remote_drain_install()
	posix.kill(posix.getpid(), .SIGTERM)
	deadline := time.tick_now()
	for sync.atomic_load(&h_sig_exit) == -1 && time.duration_seconds(time.tick_since(deadline)) < 5 do time.sleep(10 * time.Millisecond)
	testing.expect_value(t, sync.atomic_load(&h_sig_exit), 0)
	testing.expect(t, bridge_remote_refuses_new_work(), "the drain began: new work refused")
}
