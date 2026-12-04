#+build !windows
package main

import "core:net"
import "core:sys/posix"
import "core:testing"
import ws "odin_test:lib/ws"

@(test)
test_bridge_hub_wait_wakes_for_socket_and_outbox :: proc(t: ^testing.T) {
	fds: [2]posix.FD
	if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &fds) == .OK) do return
	defer _ = posix.close(fds[0])
	defer _ = posix.close(fds[1])
	conn := ws.Connection{connected = true, socket = net.TCP_Socket(fds[0])}
	wake: Bridge_Hub_Wait
	if !testing.expect(t, bridge_hub_wait_init(&wake, &conn)) do return
	defer bridge_hub_wait_close(&wake)

	// A producer that wins the race before poll still wakes the next turn.
	testing.expect(t, !bridge_hub_wait(&wake, 0), "nothing wakes an idle bridge")
	bridge_hub_wait_signal(&wake)
	bridge_hub_wait_signal(&wake)
	testing.expect(t, bridge_hub_wait(&wake, 0), "the queued reply wakes the bridge")
	testing.expect(t, !bridge_hub_wait(&wake, 0), "consumed notices do not keep the pipe ready")

	mark: byte = 1
	testing.expect_value(t, posix.write(fds[1], &mark, 1), 1)
	testing.expect(t, bridge_hub_wait(&wake, 0), "socket input wakes the bridge")
}
