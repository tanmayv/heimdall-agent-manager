#+build windows
package appstream

import "core:net"

// reset_close: Windows closes without the reset the Unix build sends; the program sees the
// connection end.
reset_close :: proc(socket: net.TCP_Socket) {
	net.close(socket)
}
