#+build !windows
package main

// The shared browser on the hosted-process core (REQ-HP-5): the browser adapter's conformance kit run,
// the three-state identity (a slow browser is never launched over), the session ledger across a
// restart (a person's tab stays refused to agents, leaked tabs are closed) and the browser that is in
// use never being closed. A scriptable fake DevTools endpoint stands in for Chromium.

import "base:runtime"
import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"

// ── A fake DevTools endpoint ────────────────────────────────────────────────

@(private = "file")
Fake_CDP :: struct {
	listener:      net.TCP_Socket,
	port:          int,
	profile:       string, // answered as --user-data-dir
	user_agent:    string,
	targets:       []string, // page targets Target.getTargets lists
	version_delay: time.Duration, // /json/version answers after this long (a slow browser)
	mu:            sync.Mutex,
	methods:       [dynamic]string, // heap
	closed:        [dynamic]string, // Target.closeTarget targets; heap
	browser_closed: bool, // Browser.close arrived: the endpoint stops listening, like a closing browser
	stopping:      bool,
	accept:        ^thread.Thread,
}

@(private = "file")
fake_cdp_start :: proc(f: ^Fake_CDP) -> bool {
	listener, err := net.listen_tcp(net.Endpoint{net.IP4_Loopback, 0})
	if err != nil do return false
	endpoint, ep_err := net.bound_endpoint(listener)
	if ep_err != nil {
		net.close(listener)
		return false
	}
	f.listener, f.port = listener, endpoint.port
	f.methods = make([dynamic]string, runtime.heap_allocator())
	f.closed = make([dynamic]string, runtime.heap_allocator())
	f.accept = thread.create_and_start_with_data(f, proc(data: rawptr) {
		f := (^Fake_CDP)(data)
		for {
			client, _, err := net.accept_tcp(f.listener)
			if err != nil || sync.atomic_load(&f.stopping) {
				if err == nil do net.close(client)
				return
			}
			fake_cdp_serve(f, client)
			net.close(client)
			free_all(context.temp_allocator)
		}
	})
	return f.accept != nil
}

@(private = "file")
fake_cdp_stop_listening :: proc(f: ^Fake_CDP) {
	if sync.atomic_exchange(&f.stopping, true) do return
	net.close(f.listener)
	// accept_tcp on a closed listener does not wake everywhere: a connection does.
	if wake, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, f.port}); err == nil do net.close(wake)
}

@(private = "file")
fake_cdp_destroy :: proc(f: ^Fake_CDP) {
	fake_cdp_stop_listening(f)
	if f.accept != nil {
		thread.join(f.accept)
		thread.destroy(f.accept)
	}
	for m in f.methods do delete(m, runtime.heap_allocator())
	delete(f.methods)
	for c in f.closed do delete(c, runtime.heap_allocator())
	delete(f.closed)
}

@(private = "file")
fake_cdp_saw :: proc(f: ^Fake_CDP, method: string) -> int {
	sync.mutex_guard(&f.mu)
	n := 0
	for m in f.methods do if m == method do n += 1
	return n
}

@(private = "file")
fake_cdp_was_closed :: proc(f: ^Fake_CDP, target: string) -> bool {
	sync.mutex_guard(&f.mu)
	for c in f.closed do if c == target do return true
	return false
}

@(private = "file")
fake_cdp_read_exact :: proc(sock: net.TCP_Socket, out: []byte) -> bool {
	got := 0
	for got < len(out) {
		n, err := net.recv_tcp(sock, out[got:])
		if err != nil || n <= 0 do return false
		got += n
	}
	return true
}

@(private = "file")
fake_cdp_serve :: proc(f: ^Fake_CDP, sock: net.TCP_Socket) {
	request := make([dynamic]byte, context.temp_allocator)
	buf: [4096]byte
	for !strings.contains(string(request[:]), "\r\n\r\n") {
		n, err := net.recv_tcp(sock, buf[:])
		if err != nil || n <= 0 do return
		append(&request, ..buf[:n])
	}
	head := string(request[:])
	if !strings.contains(head, "Upgrade: websocket") {
		// A slow browser: hold the request (stopping still ends it).
		for waited := time.Duration(0); waited < f.version_delay && !sync.atomic_load(&f.stopping); waited += 50 * time.Millisecond {
			time.sleep(50 * time.Millisecond)
		}
		body := strings.concatenate({`{"Browser":"Fake","webSocketDebuggerUrl":"ws://127.0.0.1:`, fmt.tprint(f.port), `/devtools/browser/fakebrowser"}`}, context.temp_allocator)
		reply := fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
		_, _ = net.send_tcp(sock, transmute([]byte)reply)
		return
	}
	key := ""
	for line in strings.split_lines(head, context.temp_allocator) {
		if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "sec-websocket-key:") do key = strings.trim_space(line[len("sec-websocket-key:"):])
	}
	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]byte)strings.concatenate({key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"}, context.temp_allocator))
	digest: [sha1.DIGEST_SIZE]byte
	sha1.final(&ctx, digest[:])
	accept := base64.encode(digest[:], allocator = context.temp_allocator)
	reply := fmt.tprintf("HTTP/1.1 101 WebSocket Protocol Handshake\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n", accept)
	if _, err := net.send_tcp(sock, transmute([]byte)reply); err != nil do return
	for {
		hdr: [2]byte
		if !fake_cdp_read_exact(sock, hdr[:]) do return
		length := u64(hdr[1] & 0x7f)
		if length == 126 {
			ext: [2]byte
			if !fake_cdp_read_exact(sock, ext[:]) do return
			length = u64(ext[0]) << 8 | u64(ext[1])
		} else if length == 127 {
			return
		}
		mask: [4]byte
		if hdr[1] & 0x80 == 0 || !fake_cdp_read_exact(sock, mask[:]) do return
		payload := make([]byte, int(length), context.temp_allocator)
		if !fake_cdp_read_exact(sock, payload) do return
		for i in 0 ..< len(payload) do payload[i] ~= mask[i % 4]
		if hdr[0] & 0x0f == 8 do return
		cmd: struct {id: int, method: string, params: struct {targetId: string}}
		if json.unmarshal(payload, &cmd, allocator = context.temp_allocator) != nil do return
		{
			sync.mutex_guard(&f.mu)
			append(&f.methods, strings.clone(cmd.method, runtime.heap_allocator()))
			if cmd.method == "Target.closeTarget" do append(&f.closed, strings.clone(cmd.params.targetId, runtime.heap_allocator()))
		}
		result := `{}`
		switch cmd.method {
		case "Browser.getBrowserCommandLine":
			result = strings.concatenate({`{"arguments":["--user-data-dir=`, f.profile, `"]}`}, context.temp_allocator)
		case "Browser.getVersion":
			result = strings.concatenate({`{"userAgent":"`, f.user_agent, `"}`}, context.temp_allocator)
		case "Target.getTargets":
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, `{"targetInfos":[`)
			for t, i in f.targets {
				if i > 0 do strings.write_byte(&b, ',')
				strings.write_string(&b, strings.concatenate({`{"targetId":"`, t, `","type":"page","title":"t"}`}, context.temp_allocator))
			}
			strings.write_string(&b, `]}`)
			result = strings.to_string(b)
		}
		answer := strings.concatenate({`{"id":`, fmt.tprint(cmd.id), `,"result":`, result, `}`}, context.temp_allocator)
		if _, err := net.send_tcp(sock, browser_ws_text_frame(transmute([]byte)answer)); err != nil do return
		if cmd.method == "Browser.close" {
			sync.atomic_store(&f.browser_closed, true)
			fake_cdp_stop_listening(f)
			return
		}
	}
}

// ── Shared test plumbing ────────────────────────────────────────────────────

@(private = "file")
hosted_browser_test_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/.cache/heimdall-tests/hosted-browser-%s-%d", os.get_env("HOME", context.temp_allocator), name, os.get_pid())
	vcs_test_rm(dir)
	_ = bridge_make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
	return dir
}

// One ledger entry as JSON. fmt reads braces in a format string as syntax: concatenate.
@(private = "file")
hosted_browser_entry_json :: proc(id_digit, target, owner, profile: string, port: u16, adopted := false, holder := "", agent_opened := false) -> string {
	return strings.concatenate({
		`{"session_id":"`, strings.repeat(id_digit, 32, context.temp_allocator), `","target":"`, target, `","owner":"`, owner,
		`","instance":"inst_a","run_count":1,"holder_kind":"`, holder, `","holder_id":"`, "viewer_1" if holder == "viewer" else "",
		`","adopted":`, "true" if adopted else "false", `,"agent_opened":`, "true" if agent_opened else "false",
		`,"profile":"`, profile, `","port":`, fmt.tprint(port), `}`,
	}, context.temp_allocator)
}

@(private = "file")
hosted_browser_ledger_write :: proc(path: string, entries: ..string) {
	_ = os.write_entire_file(path, transmute([]byte)strings.concatenate({`{"version":1,"sessions":[`, strings.join(entries, ",", context.temp_allocator), `]}`}, context.temp_allocator))
}

@(private = "file")
hosted_browser_launches: int

@(private = "file")
hosted_browser_launch_counted :: proc(binary, profile: string, port: u16, headless: bool) -> (Browser_Ensure, string) {
	hosted_browser_launches += 1
	return .Launch_Failed, "test: launches are counted, not run"
}

@(private = "file")
hosted_browser_idle :: proc() {}

@(private = "file")
hosted_browser_idle_start :: proc(_: ^Browser_Session) -> ^thread.Thread {
	return thread.create_and_start(hosted_browser_idle)
}

@(private = "file")
hosted_browser_owner :: proc(_: string) -> string { return "owner_1" }

@(private = "file")
hosted_browser_send :: proc(_: ^ws.Connection, _: contracts.Browser_Message) -> bool { return true }

@(private = "file")
hosted_browser_send_binary :: proc(_: ^ws.Connection, _: []byte) -> bool { return true }

// Frees every session slot (joining test workers), as a bridge process that ends.
@(private = "file")
hosted_browser_sessions_clear :: proc() {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	for &slot in browser_sessions {
		if slot == nil do continue
		if slot.worker != nil {
			thread.join(slot.worker)
			thread.destroy(slot.worker)
		}
		browser_session_free(slot)
		slot = nil
	}
}

// ── The conformance kit ─────────────────────────────────────────────────────

// The browser adapter's harness: a start is browser_hosted_launch (the launch browser_ensure makes),
// a reconcile is the app and browser passes as bridge_shell_session_reconcile_now runs them, a bridge
// restart forgets what this process knew. live_pid is the adapter's own memory of the browser.
@(private = "file")
Browser_Conformance :: struct {
	data:     string,
	fake:     ^Hosted_Fake_Daemon, // nil: a real ham-pty-host
	socket:   string,
	bin:      string,
	home:     string,
	daemon:   os.Process,
	profiles: [6]string,
	exits:    map[string]int,
}

@(private = "file")
browser_conformance: ^Browser_Conformance // the exit counter the wrapped adapter reaches

@(private = "file")
browser_conformance_harness :: proc(c: ^Browser_Conformance) -> Hosted_Conformance {
	h := Hosted_Conformance {
		data = c,
		start = proc(h: ^Hosted_Conformance, key: string, generation: int) -> (i32, string) {
			c := (^Browser_Conformance)(h.data)
			profile := ""
			for k, i in h.keys do if k == key do profile = c.profiles[i]
			env := Hosted_Env{c.data, hosted_daemon_provider()}
			// A stand-in for Chromium: the launch path is the browser's, the process anything long-lived.
			argv := browser_hosted_argv({"/bin/sleep", "300"})
			return browser_hosted_launch(&env, argv, profile, {generation = generation, gate_wait = 0, exit_wait = 0, no_kick = true})
		},
		restart_bridge = proc(h: ^Hosted_Conformance) {
			browser_hosted_forget_all()
			hosted_gate_reset()
		},
		reconcile = proc(h: ^Hosted_Conformance) -> bool {
			c := (^Browser_Conformance)(h.data)
			ctx := Browser_Hosted{c.data}
			adapter := browser_hosted_adapter(&ctx)
			// The production adapter, with its exits counted on the way.
			adapter.on_exited = proc(a: ^Hosted_Adapter, key: string, generation: int, exit: Hosted_Exit) -> (bool, int) {
				ctx := Browser_Hosted{(^Browser_Hosted)(a.data).data_dir}
				real := browser_hosted_adapter(&ctx)
				reported, g := real.on_exited(&real, key, generation, exit)
				if reported do browser_conformance.exits[key] += 1
				return reported, g
			}
			env := Hosted_Env{c.data, hosted_daemon_provider()}
			_, ok := hosted_reconcile_pass(&env, &adapter)
			hosted_gate_record(ok, !ok)
			return ok
		},
		kill = proc(h: ^Hosted_Conformance, key: string) {
			c := (^Browser_Conformance)(h.data)
			if c.fake != nil {
				_ = hosted_fake_daemon_kill(c.fake, key)
				return
			}
			for _ in 0 ..< 500 {
				reply, ok := bridge_pty_host_list(c.socket)
				if !ok do return
				alive := false
				for a in reply.agents {
					if a.instance_id != key || !a.alive do continue
					alive = true
					_ = bridge_os_kill(int(a.pid))
				}
				pty_host_reply_delete(reply)
				if !alive do return
				time.sleep(10 * time.Millisecond)
			}
		},
		restart_daemon = proc(h: ^Hosted_Conformance) {
			c := (^Browser_Conformance)(h.data)
			if c.fake != nil {
				hosted_fake_daemon_replace(c.fake)
				return
			}
			_ = os.process_kill(c.daemon)
			_, _ = os.process_wait(c.daemon)
			browser_conformance_daemon_start(c)
		},
		live_pid = proc(h: ^Hosted_Conformance, key: string) -> (i32, bool) { return browser_hosted_live_pid(key) },
		exits = proc(h: ^Hosted_Conformance, key: string) -> int { return (^Browser_Conformance)(h.data).exits[key] },
	}
	for i in 0 ..< len(c.profiles) {
		c.profiles[i] = fmt.tprintf("%s/profile-%d", c.data, i)
		h.keys[i] = browser_hosted_key(c.profiles[i])
	}
	return h
}

@(private = "file")
browser_conformance_daemon_start :: proc(c: ^Browser_Conformance) {
	started, err := os.process_start({command = {c.bin, "daemon", "--socket", c.socket}, env = {fmt.tprintf("HOME=%s", c.home), "PATH=/usr/bin:/bin"}})
	if err != nil do return
	c.daemon = started
	for _ in 0 ..< 500 {
		if bridge_pty_host_ping(c.socket) do return
		time.sleep(10 * time.Millisecond)
	}
}

@(test)
test_browser_hosted_conformance :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hosted_gate_reset()
	defer hosted_gate_reset()
	browser_hosted_forget_all()
	defer browser_hosted_forget_all()
	dir := hosted_browser_test_dir("kit")
	defer vcs_test_rm(dir)
	fake: Hosted_Fake_Daemon
	hosted_fake_daemon_init(&fake)
	defer hosted_fake_daemon_destroy(&fake)
	previous := hosted_fake_install(&fake)
	defer hosted_fake_restore(previous)
	c := Browser_Conformance{data = dir, fake = &fake}
	c.exits = make(map[string]int, allocator = context.temp_allocator)
	browser_conformance = &c
	defer browser_conformance = nil
	h := browser_conformance_harness(&c)
	hosted_conformance_run(t, &h)

	// What the browser adds: its spawn is piped (no TTY) under its own kind and key, and only the live
	// run keeps a ledger record.
	records := hosted_ledger_load(dir, BROWSER_HOSTED_KIND)
	testing.expectf(t, len(records) == 1 && records[0].key == h.keys[4], "only the live browser has a record: %v", records)
	sync.mutex_lock(&fake.mu)
	for e in fake.entries do if e.key == h.keys[4] {
		testing.expect(t, strings.contains(e.meta, `"hosted_kind":"browser"`), e.meta)
	}
	sync.mutex_unlock(&fake.mu)
}

// A real ham-pty-host. Opt in with -define and a daemon binary in HEIMDALL_HAM_PTY_HOST_BIN.
when #config(HEIMDALL_PTY_LIVENESS_LIVE_TEST, false) {
	@(test)
	test_browser_hosted_conformance_live :: proc(t: ^testing.T) {
		sync.mutex_lock(&bridge_test_config_mutex)
		defer sync.mutex_unlock(&bridge_test_config_mutex)
		bin := os.get_env("HEIMDALL_HAM_PTY_HOST_BIN", context.temp_allocator)
		if !testing.expect(t, os.exists(bin), "set HEIMDALL_HAM_PTY_HOST_BIN") do return
		hosted_gate_reset()
		defer hosted_gate_reset()
		browser_hosted_forget_all()
		defer browser_hosted_forget_all()
		dir := hosted_browser_test_dir("kit-live")
		defer vcs_test_rm(dir)
		run_dir := fmt.tprintf("/tmp/ham-browser-live-%d", os.get_pid())
		_ = os.make_directory(run_dir, {.Read_User, .Write_User, .Execute_User})
		defer _ = os.remove_all(run_dir)
		prev := bridge_config
		bridge_config.local_endpoint_run_dir, bridge_config.daemon_id, bridge_config.data_dir = run_dir, "brg_a", dir
		defer bridge_config = prev
		saved_events := pty_host_events_started
		pty_host_events_started = true
		defer pty_host_events_started = saved_events
		socket := pty_host_socket_path()
		defer delete(socket)
		swap := pty_host_test_install_socket(socket)
		defer pty_host_test_restore_socket(swap)
		c := Browser_Conformance{data = dir, socket = socket, bin = bin, home = run_dir}
		c.exits = make(map[string]int, allocator = context.temp_allocator)
		browser_conformance = &c
		defer browser_conformance = nil
		browser_conformance_daemon_start(&c)
		defer { _ = os.process_kill(c.daemon); _, _ = os.process_wait(c.daemon) }
		h := browser_conformance_harness(&c)
		hosted_conformance_run(t, &h)
		// The live run is a piped child of the daemon, not a terminal one.
		frame := pty_host_encode_pipe_request({kind = .List})
		pipes, listed := pty_host_request_deadline(socket, frame, 2000)
		delete(frame)
		found := false
		if listed && pipes.kind == .Pipe_List do for p in pipes.pipes do if p.instance == h.keys[4] && p.alive do found = true
		pty_host_reply_delete(pipes)
		testing.expect(t, found, "the live browser is a piped child")
		for key in h.keys do _ = bridge_pty_host_close(socket, key)
	}

	// Real Chromium under a real ham-pty-host, through browser_ensure: launched once, adopted with the
	// same pid after a bridge restart, reused (not launched again) by the next session. Also needs
	// HEIMDALL_TEST_CHROMIUM (a Chromium binary).
	@(test)
	test_browser_real_chromium_under_pty_host :: proc(t: ^testing.T) {
		sync.mutex_lock(&bridge_test_config_mutex)
		defer sync.mutex_unlock(&bridge_test_config_mutex)
		sync.mutex_lock(&browser_test_registry_mu) // one real browser at a time
		defer sync.mutex_unlock(&browser_test_registry_mu)
		chromium := os.get_env("HEIMDALL_TEST_CHROMIUM", context.temp_allocator)
		bin := os.get_env("HEIMDALL_HAM_PTY_HOST_BIN", context.temp_allocator)
		if chromium == "" do return
		if !testing.expect(t, os.exists(bin), "set HEIMDALL_HAM_PTY_HOST_BIN") do return
		hosted_gate_reset()
		defer hosted_gate_reset()
		browser_hosted_forget_all()
		defer browser_hosted_forget_all()
		dir := hosted_browser_test_dir("chromium")
		defer for _ in 0 ..< 50 { // a closing Chromium may still write to its profile
			vcs_test_rm(dir)
			if !os.exists(dir) do break
			time.sleep(100 * time.Millisecond)
		}
		run_dir := fmt.tprintf("/tmp/ham-browser-chromium-%d", os.get_pid())
		_ = os.make_directory(run_dir, {.Read_User, .Write_User, .Execute_User})
		defer _ = os.remove_all(run_dir)
		prev := bridge_config
		bridge_config.local_endpoint_run_dir, bridge_config.daemon_id, bridge_config.data_dir = run_dir, "brg_a", dir
		defer bridge_config = prev
		saved_events := pty_host_events_started
		pty_host_events_started = true
		defer pty_host_events_started = saved_events
		socket := pty_host_socket_path()
		defer delete(socket)
		swap := pty_host_test_install_socket(socket)
		defer pty_host_test_restore_socket(swap)
		c := Browser_Conformance{data = dir, socket = socket, bin = bin, home = run_dir}
		browser_conformance_daemon_start(&c)
		defer { _ = os.process_kill(c.daemon); _, _ = os.process_wait(c.daemon) }
		hosted_gate_record(true, false)
		profile := fmt.tprintf("%s/profile", dir)
		port := browser_private_port(profile, 0)
		key := browser_hosted_key(profile)
		defer _ = bridge_pty_host_close(socket, key)

		conn, ensured, problem, used := browser_ensure(profile, port, chromium, 0, true)
		if !testing.expectf(t, ensured == .Ready && used == port, "%v %s", ensured, problem) do return
		httpc.websocket_close(&conn)
		launched, live := browser_hosted_live_pid(key)
		testing.expect(t, live && launched > 0, "launched under the daemon")
		daemon_pid := i32(0)
		if reply, ok := bridge_pty_host_list(socket); ok {
			for a in reply.agents do if a.instance_id == key && a.alive do daemon_pid = a.pid
			pty_host_reply_delete(reply)
		}
		testing.expectf(t, daemon_pid == launched, "the daemon runs it: %d vs %d", daemon_pid, launched)

		// The bridge restarts: the pass adopts the very same browser, and the next session reuses it.
		browser_hosted_forget_all()
		hosted_gate_reset()
		testing.expect(t, bridge_hosted_reconcile_browser(dir))
		hosted_gate_record(true, false)
		adopted, adopted_live := browser_hosted_live_pid(key)
		testing.expectf(t, adopted_live && adopted == launched, "adopted %d, launched %d", adopted, launched)
		conn, ensured, problem, used = browser_ensure(profile, port, chromium, 0, true)
		testing.expectf(t, ensured == .Ready && used == port, "%v %s", ensured, problem)
		again := i32(0)
		if reply, ok := bridge_pty_host_list(socket); ok {
			for a in reply.agents do if a.instance_id == key && a.alive do again = a.pid
			pty_host_reply_delete(reply)
		}
		testing.expect_value(t, again, launched)
		// Closed over CDP, its exit reaches the core: the next pass reports it and drops its record.
		testing.expect(t, browser_close_verified(&conn, port, profile))
		for _ in 0 ..< 200 {
			if alive, known := browser_hosted_alive(hosted_daemon_provider(), profile); known && !alive do break
			time.sleep(50 * time.Millisecond)
		}
		testing.expect(t, bridge_hosted_reconcile_browser(dir))
		_, recorded := hosted_ledger_get(dir, BROWSER_HOSTED_KIND, key)
		testing.expect(t, !recorded, "no record once the browser exited")
		_, still := browser_hosted_live_pid(key)
		testing.expect(t, !still)
	}
}

// ── A slow browser is never launched over ───────────────────────────────────

@(test)
test_browser_slow_version_does_not_launch_a_second_browser :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	dir := hosted_browser_test_dir("slow")
	defer vcs_test_rm(dir)
	profile := fmt.tprintf("%s/profile", dir)
	saved_hook := browser_launch_hook
	browser_launch_hook = hosted_browser_launch_counted
	defer browser_launch_hook = saved_hook
	hosted_browser_launches = 0

	// /json/version answers after 5 s: past both the 500 ms probe and the 3 s second look.
	slow := Fake_CDP{profile = profile, version_delay = 5 * time.Second}
	if !testing.expect(t, fake_cdp_start(&slow)) do return
	defer fake_cdp_destroy(&slow)
	_, identity := stream_cdp_verified(u16(slow.port), profile)
	testing.expect_value(t, identity, Stream_Identity.Unknown)
	_, ensured, problem, _ := browser_ensure(profile, u16(slow.port), "/bin/sh", 0, true)
	testing.expect_value(t, ensured, Browser_Ensure.Unresponsive)
	testing.expect(t, strings.contains(problem, "not launching another"), problem)
	testing.expect_value(t, hosted_browser_launches, 0)

	// The control: a port nobody listens on is absent, and that one is launched.
	closed := Fake_CDP{profile = profile}
	if !testing.expect(t, fake_cdp_start(&closed)) do return
	port := u16(closed.port)
	fake_cdp_destroy(&closed)
	_, identity = stream_cdp_verified(port, profile)
	testing.expect_value(t, identity, Stream_Identity.Absent)
	_, ensured, _, _ = browser_ensure(profile, port, "/bin/sh", 0, true)
	testing.expect_value(t, ensured, Browser_Ensure.Launch_Failed)
	testing.expect_value(t, hosted_browser_launches, 1)
}

// A hosted browser whose port does not answer is not launched over, and not closed for a launch.
@(test)
test_browser_hosted_launch_never_replaces_a_live_browser :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hosted_gate_reset()
	defer hosted_gate_reset()
	browser_hosted_forget_all()
	defer browser_hosted_forget_all()
	dir := hosted_browser_test_dir("live")
	defer vcs_test_rm(dir)
	fake: Hosted_Fake_Daemon
	hosted_fake_daemon_init(&fake)
	defer hosted_fake_daemon_destroy(&fake)
	profile := fmt.tprintf("%s/profile", dir)
	key := browser_hosted_key(profile)
	meta := hosted_meta_json(BROWSER_HOSTED_KIND, 3, "d")
	defer delete(meta)
	hosted_fake_daemon_hold(&fake, key, 4_400_001, true, meta)
	// This bridge launched it before it restarted: its record names the daemon.
	testing.expect(t, hosted_ledger_save(dir, {BROWSER_HOSTED_KIND, key, 3, "d", {pid = 4_400_001}, fake.id, .Running, ""}))
	env := Hosted_Env{dir, hosted_fake_daemon(&fake)}
	hosted_gate_record(true, false)
	pid, code := browser_hosted_launch(&env, {"/bin/sleep", "300"}, profile, {generation = -1, gate_wait = 0, exit_wait = 300 * time.Millisecond, no_kick = true})
	testing.expect_value(t, code, "browser_running")
	testing.expect_value(t, pid, i32(4_400_001))
	testing.expect_value(t, fake.spawns, 0)
	testing.expect_value(t, fake.closes, 0)
	still, alive := hosted_fake_daemon_pid(&fake, key)
	testing.expect(t, alive && still == 4_400_001, "the live browser is untouched")
	// And the reconcile pass adopts it rather than closing it.
	ctx := Browser_Hosted{dir}
	adapter := browser_hosted_adapter(&ctx)
	_, ok := hosted_reconcile_pass(&env, &adapter)
	testing.expect(t, ok)
	adopted, live := browser_hosted_live_pid(key)
	testing.expect(t, live && adopted == 4_400_001, "adopted by the pass")
	testing.expect_value(t, fake.closes, 0)
	// Once it exited, the next launch replaces its tombstone with a new generation.
	_ = hosted_fake_daemon_kill(&fake, key)
	pid, code = browser_hosted_launch(&env, {"/bin/sleep", "300"}, profile, {generation = -1, gate_wait = 0, exit_wait = 0, no_kick = true})
	testing.expect(t, code == "" && pid > 0 && pid != 4_400_001, code)
	testing.expect_value(t, fake.spawns, 1)
	r, recorded := hosted_ledger_get(dir, BROWSER_HOSTED_KIND, key)
	testing.expect(t, recorded && r.generation == 4, fmt.tprint(r)) // the adopted run's generation, plus one
	// No daemon: nothing is launched here (the caller launches the browser directly).
	sync.mutex_lock(&fake.mu)
	fake.reachable = false
	sync.mutex_unlock(&fake.mu)
	_, code = browser_hosted_launch(&env, {"/bin/sleep", "300"}, profile, {generation = -1, no_kick = true})
	testing.expect_value(t, code, "pty_host_unreachable")
}

// ── A browser in use is never closed ────────────────────────────────────────

// A browser another bridge launched (outside the daemon) in the other mode: it is used where it runs
// while a session or a restored tab needs it, and closed to relaunch only when nobody does.
@(test)
test_browser_external_in_use_is_never_closed :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	browser_ledger_reset()
	defer browser_ledger_reset()
	dir := hosted_browser_test_dir("external")
	defer vcs_test_rm(dir)
	profile := fmt.tprintf("%s/profile", dir)
	saved_hook := browser_launch_hook
	browser_launch_hook = hosted_browser_launch_counted
	defer browser_launch_hook = saved_hook
	hosted_browser_launches = 0
	ext := Fake_CDP{profile = profile, user_agent = "Mozilla/5.0 HeadlessChrome/140.0"} // headless; headed is configured
	if !testing.expect(t, fake_cdp_start(&ext)) do return
	defer fake_cdp_destroy(&ext)
	port := u16(ext.port)

	// 1. A session uses it.
	user := Browser_Session{cdp_port = port, cdp_profile = profile}
	slot := -1
	sync.mutex_lock(&browser_mu)
	for s, i in browser_sessions do if s == nil { slot = i; break }
	if slot >= 0 do browser_sessions[slot] = &user
	sync.mutex_unlock(&browser_mu)
	if !testing.expect(t, slot >= 0) do return
	conn, ensured, _, used := browser_ensure(profile, port, "/bin/sh", 0, headless = false)
	testing.expect_value(t, ensured, Browser_Ensure.Ready)
	testing.expect_value(t, used, port)
	httpc.websocket_close(&conn)
	sync.mutex_lock(&browser_mu)
	browser_sessions[slot] = nil
	sync.mutex_unlock(&browser_mu)

	// 2. A tab of the previous bridge process is pending (not yet taken back).
	ledger := fmt.tprintf("%s/browser-sessions.json", dir)
	hosted_browser_ledger_write(ledger, hosted_browser_entry_json("a", "TABPENDING1", "owner_1", "", 0))
	browser_ledger_init(ledger)
	conn, ensured, _, used = browser_ensure(profile, port, "/bin/sh", 0, headless = false)
	testing.expect_value(t, ensured, Browser_Ensure.Ready)
	httpc.websocket_close(&conn)
	testing.expect_value(t, fake_cdp_saw(&ext, "Browser.close"), 0)
	testing.expect_value(t, hosted_browser_launches, 0)

	// 3. The control: nobody uses it, so it is closed and relaunched in the configured mode.
	browser_ledger_reset()
	_, ensured, _, _ = browser_ensure(profile, port, "/bin/sh", 0, headless = false)
	testing.expect_value(t, fake_cdp_saw(&ext, "Browser.close"), 1)
	testing.expect_value(t, hosted_browser_launches, 1)
}

// ── The session ledger across a restart ─────────────────────────────────────

@(test)
test_browser_restart_keeps_person_tab_refused_and_closes_leaked_tabs :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	hosted_browser_sessions_clear()
	defer hosted_browser_sessions_clear()
	browser_ledger_reset()
	defer browser_ledger_reset()
	dir := hosted_browser_test_dir("ledger")
	defer vcs_test_rm(dir)
	profile := fmt.tprintf("%s/profile", dir)
	ledger := fmt.tprintf("%s/hosted/browser-sessions.json", dir)
	_ = bridge_make_directory_all(fmt.tprintf("%s/hosted", dir), {.Read_User, .Write_User, .Execute_User})
	cdp := Fake_CDP{profile = profile, targets = {"PERSONTAB01", "AGENTTAB01", "FOREIGNTAB1", "SHAREDTAB01", "UNRELATED01"}}
	if !testing.expect(t, fake_cdp_start(&cdp)) do return
	defer fake_cdp_destroy(&cdp)
	port := u16(cdp.port)
	MOUSE :: "Input.dispatchMouseEvent"

	// Before the restart: a person controls a session's tab; the bridge writes it down.
	browser_ledger_init(ledger)
	id_person := strings.repeat("1", 32, context.temp_allocator)
	s := new(Browser_Session, runtime.heap_allocator())
	s.id, s.owner = strings.clone(id_person, runtime.heap_allocator()), strings.clone("owner_1", runtime.heap_allocator())
	s.commands = make([dynamic]Browser_Command, runtime.heap_allocator())
	s.results = make([dynamic]contracts.Browser_Command_Result, runtime.heap_allocator())
	s.target = strings.clone("PERSONTAB01", runtime.heap_allocator())
	s.profile, s.port, s.endpoint_owned = strings.clone(profile, runtime.heap_allocator()), port, true
	s.opened = true
	browser_control_init(&s.control)
	sync.mutex_lock(&browser_mu)
	_ = browser_control_set_locked(s, {contracts.BROWSER_HOLDER_VIEWER, "viewer_1"})
	browser_sessions[0] = s
	sync.mutex_unlock(&browser_mu)
	testing.expect_value(t, browser_agent_command_check("PERSONTAB01", MOUSE), Browser_Agent_Verdict.Refuse)
	browser_hub_drain(nil, hosted_browser_send, hosted_browser_send_binary) // writes the ledger
	raw, read_err := os.read_entire_file(ledger, context.temp_allocator)
	testing.expect(t, read_err == nil && strings.contains(string(raw), `"target":"PERSONTAB01"`) && strings.contains(string(raw), `"holder_kind":"viewer"`), string(raw))

	// The bridge dies: its memory goes, the ledger stays. Add what else a previous process can leave:
	// an agent's tab (re-adopted too), a tab of another owner (closed), an agent's shared tab of another
	// owner (let go, never closed) and a tab that is gone (dropped).
	hosted_browser_sessions_clear()
	browser_ledger_reset()
	hosted_browser_ledger_write(ledger,
		hosted_browser_entry_json("1", "PERSONTAB01", "owner_1", profile, port, holder = "viewer"),
		hosted_browser_entry_json("2", "AGENTTAB01", "owner_1", profile, port),
		hosted_browser_entry_json("3", "FOREIGNTAB1", "owner_2", profile, port),
		hosted_browser_entry_json("4", "SHAREDTAB01", "owner_2", profile, port, adopted = true),
		hosted_browser_entry_json("5", "GONETAB0001", "owner_1", profile, port))
	browser_ledger_init(ledger) // the new bridge process starts

	// Before anything is taken back, every session tab refuses agent input; reads and other tabs pass.
	for target in ([]string{"PERSONTAB01", "AGENTTAB01", "FOREIGNTAB1", "SHAREDTAB01"}) {
		testing.expectf(t, browser_agent_command_check(target, MOUSE) == .Refuse, "%s refused while pending", target)
		testing.expectf(t, browser_agent_command_check(target, "Page.navigate") == .Refuse, "%s navigation refused", target)
	}
	testing.expect_value(t, browser_agent_command_check("PERSONTAB01", "Runtime.evaluate"), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check("UNRELATED01", MOUSE), Browser_Agent_Verdict.Pass)
	users, _ := browser_shared_users(profile)
	testing.expect_value(t, users, 5) // the pending tabs keep the browser open

	// The reconcile (on Hub connect) lists the browser's tabs.
	done, pass := browser_ledger_reconcile(hosted_browser_idle_start, hosted_browser_owner)
	testing.expect(t, !done, "the re-adopted sessions are pending until they open")
	testing.expectf(t, pass.restored == 2 && pass.closed == 1 && pass.released == 1 && pass.gone == 1, "%v", pass)
	testing.expect(t, fake_cdp_was_closed(&cdp, "FOREIGNTAB1"), "a tab nobody here can own is closed")
	testing.expect(t, !fake_cdp_was_closed(&cdp, "SHAREDTAB01"), "an agent's own shared tab is never closed")
	testing.expect(t, !fake_cdp_was_closed(&cdp, "PERSONTAB01") && !fake_cdp_was_closed(&cdp, "AGENTTAB01"))
	testing.expect_value(t, browser_agent_command_check("FOREIGNTAB1", MOUSE), Browser_Agent_Verdict.Pass) // closed: no longer a session's
	testing.expect_value(t, browser_agent_command_check("SHAREDTAB01", MOUSE), Browser_Agent_Verdict.Pass) // the agent's again

	// Taken back, still not open: the person's tab is still refused.
	testing.expect_value(t, browser_agent_command_check("PERSONTAB01", MOUSE), Browser_Agent_Verdict.Refuse)
	// The worker attached and opens the session: the gate goes from the ledger entry to the restored holder.
	sync.mutex_lock(&browser_mu)
	person := browser_find_locked(id_person)
	agent_session := browser_find_locked(strings.repeat("2", 32, context.temp_allocator))
	if person != nil && agent_session != nil {
		testing.expect(t, person.restored && person.target == "PERSONTAB01" && person.owner == "owner_1" && person.instance == "inst_a")
		testing.expect(t, person.control.holder.kind == contracts.BROWSER_HOLDER_VIEWER && person.control.holder.id == "viewer_1", "the person keeps control")
		for x in ([]^Browser_Session{person, agent_session}) {
			x.opened = true
			browser_ledger_session_opened_locked(x)
		}
	}
	sync.mutex_unlock(&browser_mu)
	if !testing.expect(t, person != nil && agent_session != nil, "both tabs were re-adopted") do return
	testing.expect_value(t, browser_agent_command_check("PERSONTAB01", MOUSE), Browser_Agent_Verdict.Refuse)
	testing.expect_value(t, browser_agent_command_check("AGENTTAB01", MOUSE), Browser_Agent_Verdict.Pass) // nobody held it
	done, _ = browser_ledger_reconcile(hosted_browser_idle_start, hosted_browser_owner)
	testing.expect(t, done, "nothing pending once both opened")

	// Nobody comes back for the person's control: it is released after the grace period.
	browser_hub_drain(nil, hosted_browser_send, hosted_browser_send_binary, time.tick_add(time.tick_now(), BROWSER_RESTORED_VIEWER_GRACE - time.Second))
	testing.expect_value(t, browser_agent_command_check("PERSONTAB01", MOUSE), Browser_Agent_Verdict.Refuse)
	browser_hub_drain(nil, hosted_browser_send, hosted_browser_send_binary, time.tick_add(time.tick_now(), BROWSER_RESTORED_VIEWER_GRACE + time.Second))
	testing.expect_value(t, browser_agent_command_check("PERSONTAB01", MOUSE), Browser_Agent_Verdict.Pass)
	raw, _ = os.read_entire_file(ledger, context.temp_allocator)
	testing.expect(t, strings.contains(string(raw), `"PERSONTAB01"`) && strings.contains(string(raw), `"AGENTTAB01"`) && !strings.contains(string(raw), "FOREIGNTAB1") && !strings.contains(string(raw), "GONETAB0001"), string(raw))
}

// A browser that cannot be read keeps every tab pending (refused); one that is gone with its daemon
// entry releases them.
@(test)
test_browser_ledger_unreadable_browser_stays_refused :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	hosted_browser_sessions_clear()
	defer hosted_browser_sessions_clear()
	browser_ledger_reset()
	defer browser_ledger_reset()
	dir := hosted_browser_test_dir("unreadable")
	defer vcs_test_rm(dir)
	profile := fmt.tprintf("%s/profile", dir)
	slow := Fake_CDP{profile = profile, version_delay = 5 * time.Second}
	if !testing.expect(t, fake_cdp_start(&slow)) do return
	defer fake_cdp_destroy(&slow)
	ledger := fmt.tprintf("%s/browser-sessions.json", dir)
	hosted_browser_ledger_write(ledger, hosted_browser_entry_json("7", "PERSONTAB01", "owner_1", profile, u16(slow.port), holder = "viewer"))
	browser_ledger_init(ledger)
	done, pass := browser_ledger_reconcile(hosted_browser_idle_start, hosted_browser_owner)
	testing.expect(t, !done && pass.kept == 1, fmt.tprint(pass))
	testing.expect_value(t, browser_agent_command_check("PERSONTAB01", "Input.dispatchKeyEvent"), Browser_Agent_Verdict.Refuse)

	// Absent, and the daemon says no browser of the profile lives: its tabs are gone with it.
	fake_cdp_stop_listening(&slow)
	fake: Hosted_Fake_Daemon
	hosted_fake_daemon_init(&fake)
	defer hosted_fake_daemon_destroy(&fake)
	previous := hosted_fake_install(&fake)
	defer hosted_fake_restore(previous)
	meta := hosted_meta_json(BROWSER_HOSTED_KIND, 0, "d")
	defer delete(meta)
	hosted_fake_daemon_hold(&fake, browser_hosted_key(profile), 4_400_002, true, meta)
	done, pass = browser_ledger_reconcile(hosted_browser_idle_start, hosted_browser_owner)
	testing.expect(t, !done && pass.kept == 1, "a live daemon entry: maybe starting, still pending")
	_ = hosted_fake_daemon_kill(&fake, browser_hosted_key(profile))
	done, pass = browser_ledger_reconcile(hosted_browser_idle_start, hosted_browser_owner)
	testing.expect(t, done && pass.gone == 1, fmt.tprint(pass))
	testing.expect_value(t, browser_agent_command_check("PERSONTAB01", "Input.dispatchKeyEvent"), Browser_Agent_Verdict.Pass)
}

// ── Review rework: unknown owner, unreadable ledger, holder on disk ─────────

@(private = "file")
hosted_browser_no_owner :: proc(_: string) -> string { return "" }

@(private = "file")
hosted_browser_other_owner :: proc(_: string) -> string { return "owner_9" }

// An owner that cannot be read proves nothing: the tab stays open, pending and refused. Only a known,
// different owner lets the bridge close it.
@(test)
test_browser_ledger_unknown_owner_keeps_tabs :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	hosted_browser_sessions_clear()
	defer hosted_browser_sessions_clear()
	browser_ledger_reset()
	defer browser_ledger_reset()
	dir := hosted_browser_test_dir("owner")
	defer vcs_test_rm(dir)
	profile := fmt.tprintf("%s/profile", dir)
	cdp := Fake_CDP{profile = profile, targets = {"PERSONTAB01"}}
	if !testing.expect(t, fake_cdp_start(&cdp)) do return
	defer fake_cdp_destroy(&cdp)
	ledger := fmt.tprintf("%s/browser-sessions.json", dir)
	hosted_browser_ledger_write(ledger, hosted_browser_entry_json("1", "PERSONTAB01", "owner_1", profile, u16(cdp.port), holder = "viewer"))
	browser_ledger_init(ledger)

	done, pass := browser_ledger_reconcile(hosted_browser_idle_start, hosted_browser_no_owner)
	testing.expect(t, !done && pass.kept == 1 && pass.closed == 0 && pass.restored == 0, fmt.tprint(pass))
	testing.expect(t, !fake_cdp_was_closed(&cdp, "PERSONTAB01"), "an unknown owner never closes a tab")
	testing.expect_value(t, browser_agent_command_check("PERSONTAB01", "Input.dispatchMouseEvent"), Browser_Agent_Verdict.Refuse)
	sync.mutex_lock(&browser_mu)
	restored := browser_find_locked(strings.repeat("1", 32, context.temp_allocator)) != nil
	sync.mutex_unlock(&browser_mu)
	testing.expect(t, !restored, "nor re-adopts it")

	// A known, different owner: the tab is closed and decided.
	done, pass = browser_ledger_reconcile(hosted_browser_idle_start, hosted_browser_other_owner)
	testing.expect(t, done && pass.closed == 1, fmt.tprint(pass))
	testing.expect(t, fake_cdp_was_closed(&cdp, "PERSONTAB01"))
}

// An unreadable ledger is set aside (never overwritten by the next flush) and the bridge starts
// without it.
@(test)
test_browser_ledger_unreadable_file_is_set_aside :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	browser_ledger_reset()
	defer browser_ledger_reset()
	dir := hosted_browser_test_dir("corrupt")
	defer vcs_test_rm(dir)
	ledger := fmt.tprintf("%s/browser-sessions.json", dir)
	_ = os.write_entire_file(ledger, transmute([]byte)string(`{"version":1,"sessions":[{"session_id"`))
	browser_ledger_init(ledger)
	sync.mutex_lock(&browser_mu)
	pending := browser_ledger_pending_count_locked()
	sync.mutex_unlock(&browser_mu)
	testing.expect_value(t, pending, 0)
	testing.expect(t, !os.exists(ledger), "moved away")
	infos, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	kept := false
	if err == nil do for info in infos do if strings.has_prefix(info.name, "browser-sessions.json.unreadable-") do kept = true
	testing.expect(t, kept, "kept aside for a person to look at")
}

// A person taking control is on disk as soon as the Hub message was handled, not at the next drain.
@(test)
test_browser_ledger_holder_change_written_on_receive :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	hosted_browser_sessions_clear()
	defer hosted_browser_sessions_clear()
	browser_ledger_reset()
	defer browser_ledger_reset()
	dir := hosted_browser_test_dir("holder")
	defer vcs_test_rm(dir)
	ledger := fmt.tprintf("%s/browser-sessions.json", dir)
	browser_ledger_init(ledger)
	id := strings.repeat("3", 32, context.temp_allocator)
	s := new(Browser_Session, runtime.heap_allocator())
	s.id, s.owner = strings.clone(id, runtime.heap_allocator()), strings.clone("owner_1", runtime.heap_allocator())
	s.commands = make([dynamic]Browser_Command, runtime.heap_allocator())
	s.results = make([dynamic]contracts.Browser_Command_Result, runtime.heap_allocator())
	s.target = strings.clone("PERSONTAB01", runtime.heap_allocator())
	s.opened = true
	browser_control_init(&s.control)
	sync.mutex_lock(&browser_mu)
	browser_sessions[0] = s
	sync.mutex_unlock(&browser_mu)
	take := strings.concatenate({`{"type":"browser_control","protocol_version":1,"payload":{"session_id":"`, id,
		`","holder":{"kind":"viewer","id":"viewer_1"},"action":"take"}}`}, context.temp_allocator)
	testing.expect(t, browser_hub_receive(take, hosted_browser_idle_start, hosted_browser_owner))
	raw, read_err := os.read_entire_file(ledger, context.temp_allocator)
	testing.expect(t, read_err == nil && strings.contains(string(raw), `"holder_kind":"viewer"`) && strings.contains(string(raw), `"holder_id":"viewer_1"`), string(raw))
}

// ── REQ-HP-9: a restored agent session waits for the first agent pass ───────

@(private = "file")
hosted_browser_agent_live :: proc(instance: string, run_count: int) -> bool { return instance == "inst_a" && run_count == 1 }

@(private = "file")
hosted_browser_agent_stopped :: proc(_: string, _: int) -> bool { return false }

@(private = "file")
hosted_browser_session_state :: proc(id: string) -> (found: bool, end_reason: string, close_queued: bool) {
	sync.mutex_guard(&browser_mu)
	s := browser_find_locked(id)
	if s == nil do return
	found, end_reason = true, strings.clone(s.end_reason, context.temp_allocator)
	for c in s.commands do if c.action == "close" do close_queued = true
	return
}

// The drill's N1 (iss_18f295096843451d): the ledger take-back restores an agent-opened session before
// the hosted agent pass re-adopted its agent. The hub loop's sweep must not end it (and close its tab)
// for liveness then; once the pass completed it ends the sessions of agents that really stopped.
@(test)
test_browser_restored_agent_session_waits_for_the_agent_pass :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	hosted_browser_sessions_clear()
	defer hosted_browser_sessions_clear()
	browser_ledger_reset()
	defer browser_ledger_reset()
	hosted_gate_reset() // a fresh bridge process: the first hosted pass has not completed
	defer hosted_gate_reset()
	dir := hosted_browser_test_dir("agentpass")
	defer vcs_test_rm(dir)
	profile := fmt.tprintf("%s/profile", dir)
	cdp := Fake_CDP{profile = profile, targets = {"AGENTOPEN01"}}
	if !testing.expect(t, fake_cdp_start(&cdp)) do return
	defer fake_cdp_destroy(&cdp)
	ledger := fmt.tprintf("%s/browser-sessions.json", dir)
	// The PTY agent's `ham-ctl browser open`, a viewer holding control, as the previous process left it.
	hosted_browser_ledger_write(ledger, hosted_browser_entry_json("8", "AGENTOPEN01", "owner_1", profile, u16(cdp.port), holder = "viewer", agent_opened = true))
	browser_ledger_init(ledger)
	id := strings.repeat("8", 32, context.temp_allocator)

	// The take-back wins the race: the session is restored while the gate is still closed.
	done, pass := browser_ledger_reconcile(hosted_browser_idle_start, hosted_browser_owner)
	testing.expectf(t, !done && pass.restored == 1, "%v", pass)
	sync.mutex_lock(&browser_mu)
	restored := browser_find_locked(id)
	restored_ok := restored != nil && restored.agent_opened && restored.instance == "inst_a" && restored.run_count == 1
	sync.mutex_unlock(&browser_mu)
	if !testing.expect(t, restored_ok, "the agent-opened session was taken back") do return

	// Hub-loop turns before the agent pass, with the production liveness check (the agent is not
	// adopted, so not live yet): the session is kept, attaching and after it opened.
	for _ in 0 ..< 3 do stream_share_sweep()
	found, reason, close_queued := hosted_browser_session_state(id)
	testing.expect(t, found && reason == "" && !close_queued, "kept while attaching")
	sync.mutex_lock(&browser_mu)
	if s := browser_find_locked(id); s != nil {
		s.opened = true
		browser_ledger_session_opened_locked(s)
	}
	sync.mutex_unlock(&browser_mu)
	for _ in 0 ..< 3 do stream_share_sweep()
	found, reason, close_queued = hosted_browser_session_state(id)
	testing.expectf(t, found && reason == "" && !close_queued, "kept once open, before the agent pass (end_reason %q)", reason)
	testing.expect(t, !fake_cdp_was_closed(&cdp, "AGENTOPEN01"), "its tab is not closed")
	browser_ledger_flush()
	raw, _ := os.read_entire_file(ledger, context.temp_allocator)
	testing.expect(t, strings.contains(string(raw), `"AGENTOPEN01"`), string(raw))

	// The first hosted pass completes and re-adopted the agent: the session survives the sweep.
	hosted_gate_record(true, false)
	testing.expect(t, hosted_gate_open())
	stream_share_sweep(hosted_browser_agent_live)
	found, reason, close_queued = hosted_browser_session_state(id)
	testing.expect(t, found && reason == "" && !close_queued, "a live agent keeps its session after the pass")
	sync.mutex_lock(&browser_mu)
	holder_kept := false
	if s := browser_find_locked(id); s != nil do holder_kept = s.control.holder.kind == contracts.BROWSER_HOLDER_VIEWER && s.control.holder.id == "viewer_1"
	sync.mutex_unlock(&browser_mu)
	testing.expect(t, holder_kept, "the viewer keeps control")

	// After the pass, a truly stopped agent's session still ends, and its tab is asked to close.
	stream_share_sweep(hosted_browser_agent_stopped)
	found, reason, close_queued = hosted_browser_session_state(id)
	testing.expect(t, found, "the session stays findable until the hub loop frees it")
	testing.expect_value(t, reason, "instance_ended")
	testing.expect(t, close_queued, "its tab is closed")
}

// A restored session whose agent did not survive the restart: kept until the pass, ended on the first
// sweep after it with the production liveness check (no runtime record for the instance).
@(test)
test_browser_restored_session_of_a_gone_agent_ends_after_the_agent_pass :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	hosted_browser_sessions_clear()
	defer hosted_browser_sessions_clear()
	browser_ledger_reset()
	defer browser_ledger_reset()
	hosted_gate_reset()
	defer hosted_gate_reset()
	dir := hosted_browser_test_dir("agentgone")
	defer vcs_test_rm(dir)
	profile := fmt.tprintf("%s/profile", dir)
	cdp := Fake_CDP{profile = profile, targets = {"AGENTSHARE1"}}
	if !testing.expect(t, fake_cdp_start(&cdp)) do return
	defer fake_cdp_destroy(&cdp)
	ledger := fmt.tprintf("%s/browser-sessions.json", dir)
	// An agent's shared tab (`ham-ctl stream share`): adopted, so its end detaches and leaves the tab.
	hosted_browser_ledger_write(ledger, hosted_browser_entry_json("6", "AGENTSHARE1", "owner_1", profile, u16(cdp.port), adopted = true))
	browser_ledger_init(ledger)
	id := strings.repeat("6", 32, context.temp_allocator)
	_, pass := browser_ledger_reconcile(hosted_browser_idle_start, hosted_browser_owner)
	testing.expectf(t, pass.restored == 1, "%v", pass)

	stream_share_sweep()
	found, reason, _ := hosted_browser_session_state(id)
	testing.expect(t, found && reason == "", "not judged before the agent pass")

	hosted_gate_record(true, false)
	stream_share_sweep()
	found, reason, _ = hosted_browser_session_state(id)
	testing.expect(t, found, "the session stays findable until the hub loop frees it")
	testing.expect_value(t, reason, "instance_ended")
}
