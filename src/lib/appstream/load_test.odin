#+build !windows
package appstream

// Load numbers for the relay core (printed; asserted only for correctness and loose floors):
// throughput of one stream, added round-trip latency against a direct connection, and 100
// parallel connections. Everything runs in one process on loopback, so these measure the relay
// and the bridge endpoints, not the network or the WebSocket between the machines.

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

LOAD_STREAM_BYTES :: 256 * 1024 * 1024

@(private = "file")
serve_sink_source :: proc(svc: ^Service, conn: net.TCP_Socket) {
	// One byte decides: 'w' writes LOAD_STREAM_BYTES to the client, 'e' echoes.
	mode: [1]byte
	if n, _ := recv_exact(conn, mode[:]); n != 1 do return
	if mode[0] == 'e' {
		serve_echo(svc, conn)
		return
	}
	buf: [64 * 1024]byte
	pattern(buf[:], 1)
	for sent := 0; sent < LOAD_STREAM_BYTES; sent += len(buf) do if !send_all(conn, buf[:]) do return
}

@(private = "file")
throughput :: proc(c: net.TCP_Socket) -> (mb_per_s: f64, ok: bool) {
	_ = send_all(c, []byte{'w'})
	started := time.tick_now()
	buf: [256 * 1024]byte
	total := 0
	for total < LOAD_STREAM_BYTES {
		n, err := net.recv_tcp(c, buf[:])
		if err != nil || n == 0 do return 0, false
		total += n
	}
	secs := time.duration_seconds(time.tick_since(started))
	return f64(total) / (1024 * 1024) / secs, true
}

@(private = "file")
round_trips :: proc(c: net.TCP_Socket, n: int) -> (p50, p99: time.Duration, ok: bool) {
	_ = send_all(c, []byte{'e'})
	samples := make([]time.Duration, n, context.temp_allocator)
	msg: [64]byte
	back: [64]byte
	for i in 0 ..< n {
		started := time.tick_now()
		if !send_all(c, msg[:]) do return 0, 0, false
		if got, _ := recv_exact(c, back[:]); got != len(back) do return 0, 0, false
		samples[i] = time.tick_since(started)
	}
	slice.sort(samples)
	return samples[n / 2], samples[n * 99 / 100], true
}

@(test)
test_app_stream_load :: proc(t: ^testing.T) {
	svc: Service
	service_start(&svc, serve_sink_source)
	defer service_stop(&svc)
	h: Harness
	harness_start(&h, svc.port)
	defer harness_stop(&h)

	// Throughput of one stream.
	direct, _ := net.dial_tcp(net.Endpoint{net.IP4_Loopback, svc.port})
	direct_mbps, direct_ok := throughput(direct)
	net.close(direct)
	c := harness_connect(&h)
	relay_mbps, relay_ok := throughput(c)
	net.close(c)
	testing.expect(t, direct_ok && relay_ok, "a throughput run failed")
	fmt.printfln("LOAD throughput, one stream, %d MiB: direct %.0f MiB/s, through the relay %.0f MiB/s", LOAD_STREAM_BYTES / (1024 * 1024), direct_mbps, relay_mbps)
	testing.expect(t, relay_mbps > 20, "the relay moved less than 20 MiB/s on loopback")

	// Added latency: 64-byte round trips.
	ROUNDS :: 2000
	direct, _ = net.dial_tcp(net.Endpoint{net.IP4_Loopback, svc.port})
	_ = net.set_option(direct, .TCP_Nodelay, true)
	d50, d99, d_ok := round_trips(direct, ROUNDS)
	net.close(direct)
	c = harness_connect(&h)
	_ = net.set_option(c, .TCP_Nodelay, true)
	r50, r99, r_ok := round_trips(c, ROUNDS)
	net.close(c)
	testing.expect(t, d_ok && r_ok, "a latency run failed")
	fmt.printfln("LOAD round trip, 64 B x %d: direct p50 %v p99 %v; through the relay p50 %v p99 %v (added p50 %v)", ROUNDS, d50, d99, r50, r99, r50 - d50)

	// No previous stream is active. This measures opening through the B2 pumps,
	// not the production Bridge idle wait (measured separately over the LAN).
	quiet: [30]time.Duration
	empty :: proc(h: ^Harness) -> bool { return relay_count(&h.relay) == 0 }
	for &sample in quiet {
		if !testing.expect(t, wait_for(empty, &h, time.Second), "previous stream did not drain") do return
		started := time.tick_now()
		q := harness_connect(&h)
		_ = net.set_option(q, .Receive_Timeout, time.Second)
		sent := send_all(q, []byte{'e', 'q'})
		answer: [1]byte
		n, err := recv_exact(q, answer[:])
		sample = time.tick_since(started)
		net.close(q)
		if !testing.expect(t, sent && n == 1 && err == nil && answer[0] == 'q', "first answer after idle") do return
	}
	slice.sort(quiet[:])
	fmt.printfln("LOAD quiet relay connect + first answer x%d: p50 %v p99 %v", len(quiet), quiet[len(quiet)/2], quiet[len(quiet)*99/100])

	// 100 parallel connections, each echoing 2 MiB both ways at once.
	PARALLEL :: 100
	EACH :: 2 * 1024 * 1024
	Worker :: struct {h: ^Harness, ok: bool, index: int}
	workers: [PARALLEL]Worker
	threads: [PARALLEL]^thread.Thread
	started := time.tick_now()
	context.allocator = runtime.heap_allocator()
	for i in 0 ..< PARALLEL {
		workers[i] = {&h, false, i}
		threads[i] = thread.create_and_start_with_poly_data(&workers[i], proc(w: ^Worker) {
			c := harness_connect(w.h)
			defer net.close(c)
			_ = net.set_option(c, .Receive_Timeout, 60 * time.Second)
			if !send_all(c, []byte{'e'}) do return
			data := make([]byte, EACH, runtime.heap_allocator())
			defer delete(data, runtime.heap_allocator())
			pattern(data, u64(w.index))
			Pusher :: struct {c: net.TCP_Socket, data: []byte}
			p := Pusher{c, data}
			pusher := thread.create_and_start_with_poly_data(&p, proc(p: ^Pusher) {
				for off := 0; off < len(p.data); off += 32 * 1024 do if !send_all(p.c, p.data[off:min(off + 32 * 1024, len(p.data))]) do return
			})
			back := make([]byte, EACH, runtime.heap_allocator())
			defer delete(back, runtime.heap_allocator())
			got, _ := recv_exact(c, back)
			thread.join(pusher)
			thread.destroy(pusher)
			w.ok = got == EACH && string(back) == string(data)
		})
	}
	all_ok := true
	for i in 0 ..< PARALLEL {
		thread.join(threads[i])
		thread.destroy(threads[i])
		all_ok &&= workers[i].ok
	}
	secs := time.duration_seconds(time.tick_since(started))
	failed := 0
	for w in workers do if !w.ok do failed += 1
	testing.expectf(t, all_ok, "%d of %d parallel connections failed", failed, PARALLEL)
	sr := relay_stats(&h.relay)
	fmt.printfln("LOAD %d parallel connections x %d MiB echoed: %.2f s, %.0f MiB/s each way in total; Hub max unacked %d, A max buffered %d", PARALLEL, EACH / (1024 * 1024), secs, f64(PARALLEL * EACH) / (1024 * 1024) / secs, sr.max_unacked, endpoints_stats(&h.a).max_buffered)
	_ = sync.atomic_load(&h.authorized)
}
