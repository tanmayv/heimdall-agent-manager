#+build !windows
package main

import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// The bridge's side of app streams: a listener connection becomes an open for the generation the
// registry holds, and a stream from the Hub reaches only a running process of that run, on the port
// its session records. Run ids are unique per test: the registry and the stream table are global,
// and the tests take streams_test_mutex because one of them ends every stream (a Hub disconnect).

@(private = "file")
streams_test_mutex: sync.Mutex

@(private = "file")
outbox_texts :: proc() -> []string {
	e := app_streams()
	sync.mutex_guard(&e.out_mu)
	out := make([dynamic]string, context.temp_allocator)
	for item in e.out do append(&out, strings.clone(string(item.bytes), context.temp_allocator) if !item.binary else "<data>")
	return out[:]
}

@(private = "file")
wait_outbox :: proc(needle: string) -> bool {
	started := time.tick_now()
	for time.tick_since(started) < 5 * time.Second {
		for text in outbox_texts() do if strings.contains(text, needle) do return true
		time.sleep(2 * time.Millisecond)
	}
	return false
}

// pair returns both ends of a loopback connection: what a listener's accept would hand over.
@(private = "file")
pair :: proc() -> (client, accepted: net.TCP_Socket) {
	l, _ := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	defer net.close(l)
	bound, _ := net.bound_endpoint(l)
	client, _ = net.dial_tcp(net.Endpoint{net.IP4_Loopback, bound.port})
	accepted, _, _ = net.accept_tcp(l)
	return
}

@(test)
test_app_streams_from_a_listener :: proc(t: ^testing.T) {
	RUN :: "run_streams_listener"
	sync.mutex_guard(&app_registry_test_mutex) // a prune elsewhere would forget the snapshot
	sync.mutex_guard(&streams_test_mutex)
	app_streams_connected()
	// The registry does not know db yet: the program's connection is reset, nothing goes to the Hub.
	c, accepted := pair()
	app_streams_open_from_listener(accepted, RUN, "db")
	_ = net.set_option(c, .Receive_Timeout, 5 * time.Second)
	buf: [8]byte
	n, recv_err := net.recv_tcp(c, buf[:])
	testing.expectf(t, n == 0 && recv_err != nil && recv_err != .Timeout, "expected a reset, got %d %v", n, recv_err)
	net.close(c)
	for text in outbox_texts() do testing.expect(t, !strings.contains(text, RUN), "an open went out")

	// Ready at generation 7: the stream opens for exactly that generation.
	taken, _ := app_registry_apply({run_id = RUN, revision = 1, services = {{"db", "brg_other", "tcp", "ready", 7}}})
	testing.expect(t, taken)

	// No Hub connection: the program's connection to the ready service is reset at once, not left
	// waiting for an answer, and nothing is queued for the Hub.
	app_streams_disconnected()
	c, accepted = pair()
	_ = net.set_option(c, .Receive_Timeout, 5 * time.Second)
	started := time.tick_now()
	app_streams_open_from_listener(accepted, RUN, "db")
	n, recv_err = net.recv_tcp(c, buf[:])
	testing.expectf(t, n == 0 && recv_err != nil && recv_err != .Timeout, "expected a reset without the Hub, got %d %v", n, recv_err)
	testing.expectf(t, time.tick_since(started) < time.Second, "the reset took %v", time.tick_since(started))
	net.close(c)
	for text in outbox_texts() do testing.expect(t, !strings.contains(text, RUN), "an open went out without the Hub")

	// The Hub is back: a new connection opens a stream.
	app_streams_connected()
	c, accepted = pair()
	app_streams_open_from_listener(accepted, RUN, "db")
	testing.expect(t, wait_outbox(`"run_id":"run_streams_listener","service":"db","generation":7`), "no open for generation 7")
	net.close(c)
	// The table is shared with the other test: end only this stream (its open times out otherwise).
	for text in outbox_texts() {
		if !strings.contains(text, RUN) do continue
		id := strings.split(strings.split(text, `"stream_id":"`, context.temp_allocator)[1], `"`, context.temp_allocator)[0]
		_ = app_streams_hub_text(strings.concatenate({`{"type":"app_stream_close","stream_id":"`, id, `","reason":"reset"}`}, context.temp_allocator))
	}
}

@(test)
test_app_streams_reach_only_the_running_process :: proc(t: ^testing.T) {
	RUN :: "run_streams_target"
	sync.mutex_guard(&streams_test_mutex)
	echo, _ := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	defer net.close(echo)
	bound, _ := net.bound_endpoint(echo)

	m := &bridge_shell_session_map
	s := Bridge_Shell_Session {
		session_id = "sh_streams_api", shell_id = "sh_streams_api", kind = .App, status = .Running, server_port = bound.port, run_seq = 2,
		app = {app_id = "app_s", env_id = "env_s", run_id = RUN, process = "api", commit = strings.repeat("b", 40, context.temp_allocator)},
	}
	copy := bridge_shell_session_clone(s, bridge_shell_session_map_allocator(m))
	bridge_shell_session_register(m, &copy)
	defer {
		sync.mutex_guard(&m.mu)
		if sess, found := m.sessions["sh_streams_api"]; found {
			bridge_shell_session_free_fields(sess, bridge_shell_session_map_allocator(m))
			delete_key(&m.sessions, "sh_streams_api")
		}
	}

	// Another process, or another run, is not there to reach.
	testing.expect(t, app_streams_hub_text(`{"type":"app_stream_connect","stream_id":"h901","run_id":"run_streams_target","service":"web","generation":1,"window":65536}`))
	testing.expect(t, wait_outbox(`{"type":"app_stream_close","stream_id":"h901","reason":"service_gone"}`), "web is not running here")
	testing.expect(t, app_streams_hub_text(`{"type":"app_stream_connect","stream_id":"h902","run_id":"run_streams_other","service":"api","generation":1,"window":65536}`))
	testing.expect(t, wait_outbox(`{"type":"app_stream_close","stream_id":"h902","reason":"service_gone"}`), "another run")

	// The api that runs now is generation 3 (run_seq 2): a stream authorized for its predecessor is refused.
	testing.expect(t, app_streams_hub_text(`{"type":"app_stream_connect","stream_id":"h904","run_id":"run_streams_target","service":"api","generation":2,"window":65536}`))
	testing.expect(t, wait_outbox(`{"type":"app_stream_close","stream_id":"h904","reason":"stale_generation"}`), "an older generation reached the process")

	// The running api: dialed on its own port; bytes from the Hub reach it.
	testing.expect(t, app_streams_hub_text(`{"type":"app_stream_connect","stream_id":"h903","run_id":"run_streams_target","service":"api","generation":3,"window":65536}`))
	conn, _, accept_err := net.accept_tcp(echo)
	testing.expect(t, accept_err == nil)
	testing.expect(t, wait_outbox(`{"type":"app_stream_opened","stream_id":"h903"}`), "no opened")
	frame := contracts.app_stream_data_encode("h903", transmute([]byte)string("hello"), context.temp_allocator)
	testing.expect(t, app_streams_hub_binary(frame))
	_ = net.set_option(conn, .Receive_Timeout, 5 * time.Second)
	buf: [5]byte
	got := 0
	for got < 5 {
		n, err := net.recv_tcp(conn, buf[got:])
		if err != nil || n == 0 do break
		got += n
	}
	testing.expect_value(t, string(buf[:got]), "hello")
	// Not ours: pty frames go on to the pty path.
	testing.expect(t, !app_streams_hub_binary([]byte{contracts.PTY_WIRE_KIND_INPUT, 0, 0, 1, 'x'}))
	testing.expect(t, !app_streams_hub_text(`{"type":"shell_list"}`))
	net.close(conn)
	testing.expect(t, app_streams_hub_text(`{"type":"app_stream_close","stream_id":"h903","reason":"reset"}`))
}
