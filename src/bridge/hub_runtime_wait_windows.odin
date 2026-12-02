#+build windows
package main

import "core:time"
import ws "odin_test:lib/ws"

// Windows keeps the existing timed cadence until it has a combined socket and
// outbox readiness wait.
Bridge_Hub_Wait :: struct {}
bridge_hub_wait_init :: proc(w: ^Bridge_Hub_Wait, conn: ^ws.Connection) -> bool { return false }
bridge_hub_wait_close :: proc(w: ^Bridge_Hub_Wait) {}
bridge_hub_wait_signal :: proc(ctx: rawptr) {}
bridge_hub_wait :: proc(w: ^Bridge_Hub_Wait, delay: time.Duration) -> bool { time.sleep(delay); return false }
