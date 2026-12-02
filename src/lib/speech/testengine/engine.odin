// Hermetic loopback fake OpenAI engine, imported only from test files.
package testengine

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Engine :: struct {
	listener: net.TCP_Socket,
	port: int,
	worker: ^thread.Thread,
	status: int,
	body, first, request: string,
	accepted, first_observed, peer_closed: bool,
	mu: sync.Mutex,
	changed: sync.Cond,
}

start :: proc(e: ^Engine, body: string, first := "", status := 200) -> bool {
	listener, err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if err != nil do return false
	bound, _ := net.bound_endpoint(listener)
	e^ = {listener = listener, port = int(bound.port), body = body, first = first, status = status}
	e.worker = thread.create_and_start_with_data(e, run)
	return true
}

stop :: proc(e: ^Engine) {
	if e.worker == nil do return
	if !sync.atomic_load(&e.accepted) {
		if conn, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = e.port}); err == nil do net.close(conn)
	}
	thread.join(e.worker)
	thread.destroy(e.worker)
	net.close(e.listener)
	e.worker = nil
}

destroy :: proc(e: ^Engine) {
	stop(e)
	delete(e.request, runtime.heap_allocator())
}

ack_first :: proc(e: ^Engine) {
	sync.mutex_guard(&e.mu)
	e.first_observed = true
	sync.cond_broadcast(&e.changed)
}

run :: proc(data: rawptr) {
	e := (^Engine)(data)
	client, _, err := net.accept_tcp(e.listener)
	sync.atomic_store(&e.accepted, true)
	if err != nil do return
	defer net.close(client)
	_ = net.set_option(client, .Receive_Timeout, 2*time.Second)
	e.request = read_request(client)
	if e.request == "" do return
	if e.first == "" {
		reply := fmt.tprintf("HTTP/1.1 %d Fixture\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", e.status, len(e.body), e.body)
		_, _ = net.send_tcp(client, transmute([]byte)reply)
		return
	}
	// For a split response, do not send the last bytes before the client
	// acknowledges seeing the first. If the second half is empty, check EOF
	// instead: cancellation must close the incomplete transfer.
	tail_len := len(e.body) if e.body != "" else 2
	head := fmt.tprintf("HTTP/1.1 %d Fixture\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", e.status, len(e.first)+tail_len, e.first)
	_, _ = net.send_tcp(client, transmute([]byte)head)
	if e.body == "" {
		buf: [1]byte
		n, re := net.recv_tcp(client, buf[:])
		e.peer_closed = re == nil && n == 0
		return
	}
	{
		sync.mutex_guard(&e.mu)
		tick := time.tick_now()
		for !e.first_observed {
			left := 2*time.Second - time.tick_since(tick)
			if left <= 0 do return
			_ = sync.cond_wait_with_timeout(&e.changed, &e.mu, left)
		}
	}
	_, _ = net.send_tcp(client, transmute([]byte)e.body)
}

read_request :: proc(client: net.TCP_Socket) -> string {
	buf: [4096]byte
	data := make([dynamic]byte)
	defer delete(data)
	for len(data) <= 6*1024*1024 {
		if i := strings.index(string(data[:]), "\r\n\r\n"); i >= 0 {
			head := string(data[:i])
			want := 0
			for line in strings.split_lines_iterator(&head) {
				if c := strings.index_byte(line, ':'); c >= 0 && strings.equal_fold(line[:c], "Content-Length") {
					want, _ = strconv.parse_int(strings.trim_space(line[c+1:]))
				}
			}
			if len(data)-i-4 >= want do return strings.clone(string(data[:]), runtime.heap_allocator())
		}
		n, err := net.recv_tcp(client, buf[:])
		if err != nil || n <= 0 do break
		append(&data, ..buf[:n])
	}
	return ""
}

// PCM16 WAV containing deterministic silence.
wav :: proc(seconds: int, rate := 8000, channels := 1) -> []byte {
	align := 2*channels
	n := align*seconds*rate
	data := make([]byte, 44+n, context.temp_allocator)
	copy(data[:], transmute([]byte)string("RIFF"))
	put_u32(data[4:], 36+n)
	copy(data[8:], transmute([]byte)string("WAVEfmt "))
	put_u32(data[16:], 16)
	data[20], data[22] = 1, byte(channels)
	put_u32(data[24:], rate)
	put_u32(data[28:], align*rate)
	data[32], data[34] = byte(align), 16
	copy(data[36:], transmute([]byte)string("data"))
	put_u32(data[40:], n)
	return data
}

put_u32 :: proc(dest: []byte, n: int) {
	for i in 0..<4 do dest[i] = byte(n>>uint(8*i))
}

// One 20 ms Opus silence packet, with a minimal OpusHead and OpusTags page.
ogg :: proc() -> []byte {
	head := "OpusHead\x01\x01\x00\x00\x80\xbb\x00\x00\x00\x00\x00"
	tags := "OpusTags\x00\x00\x00\x00\x00\x00\x00\x00"
	packet := "\xf8\xff\xfe"
	out := make([dynamic]byte, context.temp_allocator)
	for value, i in ([3]string{head, tags, packet}) {
		page: [28]byte
		copy(page[:], transmute([]byte)string("OggS"))
		page[5] = 2 if i == 0 else (4 if i == 2 else 0)
		if i == 2 do put_u32(page[6:], 960)
		page[14] = 1
		page[18] = byte(i)
		page[26], page[27] = 1, byte(len(value))
		append(&out, ..page[:])
		append(&out, ..transmute([]byte)value)
	}
	return out[:]
}

// Two Opus silence packets in MediaRecorder-style WebM, with unknown-size
// Segment and first Cluster and no Duration element.
webm :: proc(second_stamp_ms: u16 = 1000) -> []byte {
	prefix :: "\x1a\x45\xdf\xa3\x87\x42\x82\x84webm" +
		"\x18\x53\x80\x67\xff\x16\x54\xae\x6b\x90\xae\x8e" +
		"\xd7\x81\x01\x83\x81\x02\x86\x86A_OPUS" +
		"\x1f\x43\xb6\x75\xff\xe7\x81\x00" +
		"\xa3\x87\x81\x00\x00\x80\xf8\xff\xfe" +
		"\x1f\x43\xb6\x75\x8d\xe7\x82"
	tail :: "\xa3\x87\x81\x00\x14\x80\xf8\xff\xfe"
	out := make([]byte,len(prefix)+2+len(tail),context.temp_allocator)
	copy(out,prefix)
	out[len(prefix)],out[len(prefix)+1]=byte(second_stamp_ms>>8),byte(second_stamp_ms&0xff)
	copy(out[len(prefix)+2:],tail)
	return out
}
