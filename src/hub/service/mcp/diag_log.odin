package mcp

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"

// diag_line emits one fixed-words MCP diagnostic line (REQ-NMU-3/4): the late
// bridge reply drop, the device_job route and the cloud bridge start/wait check
// failures. Callers pass only fixed words and id-shaped values, never a payload.
//
// The standalone Hub runs with Odin's no-op logger, so log.* calls never reach
// the journal. Like the other visible Hub diagnostics (db_slow_request,
// eventinbox nudge decisions) the line goes to stderr, with a journald priority
// prefix (<4> warning, <6> info). This touches no global logger: when a logger
// is installed (tests, embedders) the line goes to it instead.
//
// The whole line, prefix and newline included, is one write(2), so lines from
// concurrent HTTP and bridge threads never interleave.
diag_line :: proc(level: log.Level, line: string) {
	if context.logger.procedure != runtime.default_logger_proc {
		log.log(level, line)
		return
	}
	priority := 4 if level >= .Warning else 6
	full := fmt.tprintf("<%d>%s\n", priority, line)
	if diag_capture != nil {
		strings.write_string(diag_capture, full)
		return
	}
	_, _ = os.write(os.stderr, transmute([]byte)full)
}

// diag_capture redirects this thread's stderr diagnostic lines into a builder.
// Tests only: it proves the exact bytes the no-op-logger Hub writes.
@(thread_local)
diag_capture: ^strings.Builder

// Diag_Limit bounds a diagnostic line that a remote party can trigger (a late
// bridge reply is logged before any signature check). At most per_window lines
// per window_ms; the rest are counted, and the first line of the next window is
// preceded by one '<what> lines suppressed count=<n>' line.
Diag_Limit :: struct {
	mu:          sync.Mutex,
	per_window:  int,
	window_ms:   i64,
	start_ms:    i64,
	emitted:     int,
	suppressed:  int,
}

// Late bridge replies: at most 20 lines a minute for the whole hub.
DIAG_LATE_REPLY_PER_WINDOW :: 20
DIAG_LATE_REPLY_WINDOW_MS :: 60_000
diag_late_reply_limit := Diag_Limit{per_window = DIAG_LATE_REPLY_PER_WINDOW, window_ms = DIAG_LATE_REPLY_WINDOW_MS}

// diag_limited_line emits line through diag_line unless l's window is full.
// what is a fixed phrase naming the line kind for the suppressed-count line.
diag_limited_line :: proc(l: ^Diag_Limit, level: log.Level, what, line: string, now_ms: i64) {
	emit, suppressed := false, 0
	{
		sync.mutex_lock(&l.mu); defer sync.mutex_unlock(&l.mu)
		if l.start_ms == 0 || now_ms < l.start_ms || now_ms - l.start_ms >= l.window_ms {
			suppressed = l.suppressed
			l.start_ms, l.emitted, l.suppressed = now_ms, 0, 0
		}
		if l.emitted < l.per_window {
			l.emitted += 1
			emit = true
		} else {
			l.suppressed += 1
		}
	}
	if suppressed > 0 do diag_line(level, fmt.tprintf("%s lines suppressed count=%d", what, suppressed))
	if emit do diag_line(level, line)
}

// diag_limit_reset_for_test empties l's window.
diag_limit_reset_for_test :: proc(l: ^Diag_Limit) {
	sync.mutex_lock(&l.mu); defer sync.mutex_unlock(&l.mu)
	l.start_ms, l.emitted, l.suppressed = 0, 0, 0
}
