#+build !linux
package main

import "core:time"

recall_telemetry_tick_now :: proc "contextless" () -> time.Tick {
	return time.tick_now()
}
