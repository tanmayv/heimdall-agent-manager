#+build !windows
package main

import "core:net"
import "core:os"
import "core:sys/posix"
import "core:testing"

@(private = "file")
fd_close_on_exec :: proc(socket: net.TCP_Socket) -> bool {
	flags := posix.fcntl(posix.FD(socket), .GETFD)
	return flags >= 0 && flags & i32(posix.FD_CLOEXEC) != 0
}

// Starts a child while `socket` listens, closes the bridge's copy, and reports
// whether the port binds again while the child still runs. An inherited
// listener keeps the port bound (the F3 restart symptom: Address_In_Use).
@(private = "file")
port_rebinds_with_child_alive :: proc(t: ^testing.T, socket: net.TCP_Socket) -> (rebinds: bool, err: net.Network_Error) {
	bound, bound_err := net.bound_endpoint(socket)
	testing.expect_value(t, bound_err, nil)
	child, spawn_err := os.process_start(os.Process_Desc{command = {"/bin/sleep", "30"}})
	if !testing.expect_value(t, spawn_err, nil) {
		net.close(socket)
		return false, nil
	}
	defer {
		_ = os.process_kill(child)
		_, _ = os.process_wait(child)
	}
	net.close(socket)
	again, again_err := net.listen_tcp({address = net.IP4_Loopback, port = bound.port})
	if again_err != nil do return false, again_err
	net.close(again)
	return true, nil
}

// Control: a plain net.listen_tcp socket IS inherited, so the check below can
// tell the fixed path from the bug.
@(test)
test_net_listen_tcp_without_cloexec_is_inherited_control :: proc(t: ^testing.T) {
	socket, err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if !testing.expect_value(t, err, nil) do return
	testing.expect(t, !fd_close_on_exec(socket))
	rebinds, rebind_err := port_rebinds_with_child_alive(t, socket)
	testing.expect(t, !rebinds, "a child must hold a plain listener (control)")
	testing.expect_value(t, rebind_err, net.Network_Error(net.Bind_Error.Address_In_Use))
}

// The agent CDP proxy listener (browser_proxy_service and browser_proxy_listen
// share bridge_listen_tcp) is not inherited by a child started after it listens.
@(test)
test_browser_proxy_listener_not_inherited_by_child :: proc(t: ^testing.T) {
	server: Browser_Proxy_Server
	if !testing.expect(t, browser_proxy_listen(&server, browser_proxy_shared_upstream)) do return
	testing.expect(t, fd_close_on_exec(server.socket))
	rebinds, rebind_err := port_rebinds_with_child_alive(t, server.socket)
	testing.expect(t, rebinds, "the CDP proxy port must bind again while a child of the bridge runs")
	testing.expect_value(t, rebind_err, nil)
}

@(test)
test_bridge_listen_and_accept_tcp_are_close_on_exec :: proc(t: ^testing.T) {
	listener, err := bridge_listen_tcp({address = net.IP4_Loopback, port = 0})
	if !testing.expect_value(t, err, nil) do return
	defer net.close(listener)
	testing.expect(t, fd_close_on_exec(listener))
	bound, _ := net.bound_endpoint(listener)
	dialed, dial_err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, bound.port})
	if !testing.expect_value(t, dial_err, nil) do return
	defer net.close(dialed)
	client, _, accept_err := bridge_accept_tcp(listener)
	if !testing.expect_value(t, accept_err, nil) do return
	defer net.close(client)
	testing.expect(t, fd_close_on_exec(client))
}
