package main

import "core:sys/posix"
import "core:time"

// core:time reads CLOCK_MONOTONIC_RAW with a raw syscall (~0.3 us here).
// libc reads the same clock through the vDSO (~0.03 us), which keeps the
// recall telemetry hook under its 1 us budget. Same clock, so the result is
// comparable with time.tick_now ticks.
recall_telemetry_tick_now :: proc "contextless" () -> time.Tick {
	CLOCK_MONOTONIC_RAW :: posix.Clock(4)
	ts: posix.timespec
	if posix.clock_gettime(CLOCK_MONOTONIC_RAW, &ts) != .OK do return time.tick_now()
	return time.Tick{_nsec = i64(ts.tv_sec) * 1e9 + i64(ts.tv_nsec)}
}
