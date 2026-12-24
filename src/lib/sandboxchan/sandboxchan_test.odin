#+build !windows
package sandboxchan

import "core:testing"
import local_socket "odin_test:lib/local_socket"

@(test)
test_frames_round_trip_and_reject_bad_lengths :: proc(t: ^testing.T) {
	a, b, ok := local_socket.pair()
	if !testing.expect(t, ok, "socketpair") do return
	defer local_socket.close(a)
	defer local_socket.close(b)
	w := Writer{sock = a}
	testing.expect(t, write_frame(&w, 7, `{"v":1,"id":"x","method":"agent.lease.next"}`), "write")
	testing.expect(t, write_frame(&w, 8, ""), "empty payload")
	id, p, rok := read_frame(b)
	testing.expect(t, rok && id == 7 && p == `{"v":1,"id":"x","method":"agent.lease.next"}`, "first frame")
	delete(p)
	id2, p2, rok2 := read_frame(b)
	testing.expect(t, rok2 && id2 == 8 && p2 == "", "second frame")
	delete(p2)
	// A frame whose length is below the stream-id header is refused.
	bad: [8]byte
	put_u32(bad[0:4], 2)
	testing.expect(t, send_all(a, bad[:]), "send bad header")
	_, _, bad_ok := read_frame(b)
	testing.expect(t, !bad_ok, "undersized frame refused")
}
