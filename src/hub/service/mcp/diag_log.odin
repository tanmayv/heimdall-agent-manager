package mcp

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:log"
import "core:os"
import "core:strings"

// diag_line emits one fixed-words MCP diagnostic line (REQ-NMU-3/4): the late
// bridge reply drop, the device_job route and the cloud bridge start/wait check
// failures. Callers pass only fixed words and id-shaped values, never a payload.
//
// The standalone Hub runs with Odin's no-op logger, so log.* calls never reach
// the journal. Like the other visible Hub diagnostics (db_slow_request,
// eventinbox nudge decisions) the line goes to stderr, with a journald priority
// prefix (<4> warning, <6> info). This touches no global logger: when a logger
// is installed (tests, embedders) the line goes to it instead.
diag_line :: proc(level: log.Level, line: string) {
	if context.logger.procedure != runtime.default_logger_proc {
		log.log(level, line)
		return
	}
	priority := 4 if level >= .Warning else 6
	w: io.Writer = strings.to_writer(diag_capture) if diag_capture != nil else os.to_writer(os.stderr)
	fmt.wprintf(w, "<%d>%s\n", priority, line)
}

// diag_capture redirects this thread's stderr diagnostic lines into a builder.
// Tests only: it proves the exact bytes the no-op-logger Hub writes.
@(thread_local)
diag_capture: ^strings.Builder
