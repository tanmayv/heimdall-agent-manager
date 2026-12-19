package main

import "core:net"

// Every TCP socket the bridge listens on or accepts goes through these two
// helpers. core:os process_start forks and execs without closing other fds,
// so a socket without close-on-exec is inherited by every child the bridge
// starts afterwards: the long-lived ham-pty-host daemon and, through it, the
// ACP adapters and Chrome. An inherited listener keeps its port bound after
// the bridge exits, and the next bridge gets Address_In_Use while the port
// accepts connections nobody serves (iss_18f2559a2e0b7a49).

// bridge_listen_tcp is net.listen_tcp for a socket no child inherits. A socket
// that cannot be marked is closed and reported as an error, never handed out.
bridge_listen_tcp :: proc(endpoint: net.Endpoint, backlog := 1000) -> (net.TCP_Socket, net.Network_Error) {
	socket, err := net.listen_tcp(endpoint, backlog)
	if err != nil do return socket, err
	if !bridge_os_socket_close_on_exec(i64(socket)) {
		net.close(socket)
		return {}, net.Listen_Error.Unknown
	}
	return socket, nil
}

// bridge_accept_tcp is net.accept_tcp for a connection no child inherits:
// accept(2) does not copy the listener's close-on-exec flag.
bridge_accept_tcp :: proc(listener: net.TCP_Socket) -> (net.TCP_Socket, net.Endpoint, net.Accept_Error) {
	client, source, err := net.accept_tcp(listener)
	if err != nil do return client, source, err
	if !bridge_os_socket_close_on_exec(i64(client)) {
		net.close(client)
		return {}, source, .Unknown
	}
	return client, source, nil
}
