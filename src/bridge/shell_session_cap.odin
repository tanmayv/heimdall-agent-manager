package main

import "base:runtime"
import "core:strings"
import "core:thread"
import "core:time"

// The wall-clock cap for a pty-host-spawned session that asked for one: today a
// kind=app SCRIPT with a timeout (app_session.odin). Moved out of the deleted
// shell_run_wait.odin, whose kind=run arming path went with the Hub run sessions;
// agent_run enforces its own cap (AGENT_RUN_HARD_TIMEOUT_MS in agent_run.odin).

// Bridge_Shell_Run_Cap_Ctx carries what the watchdog needs to identify the session
// it is capping. It holds the SESSION ID, not a process handle, because the decision
// to kill has to be re-made against the session's CURRENT state half an hour
// later — by then the run has usually finished and there is nothing to do.
Bridge_Shell_Run_Cap_Ctx :: struct {
	session_id: string,
	limit:      time.Duration,
}

// bridge_shell_cap_arm kills a session that is still live after `limit`.
bridge_shell_cap_arm :: proc(session_id: string, limit: time.Duration) {
	if session_id == "" do return
	heap := runtime.default_allocator()
	ctx := new(Bridge_Shell_Run_Cap_Ctx, heap)
	ctx.session_id = strings.clone(session_id, heap)
	ctx.limit = limit
	thread.run_with_data(rawptr(ctx), bridge_shell_run_cap_worker)
}

@(private = "file")
bridge_shell_run_cap_worker :: proc(data: rawptr) {
	ctx := (^Bridge_Shell_Run_Cap_Ctx)(data)
	heap := runtime.default_allocator()
	defer {
		delete(ctx.session_id, heap)
		free(ctx, heap)
		free_all(context.temp_allocator)
	}

	// Wake periodically rather than sleeping the full half hour in one go, so a run
	// that finishes early releases this thread promptly instead of pinning it (and
	// its stack) for thirty minutes after the work is done. The CAP itself is still
	// measured from spawn — the loop only changes how often we check.
	deadline := time.time_add(time.now(), ctx.limit)
	for {
		remaining := time.diff(time.now(), deadline)
		if remaining <= 0 do break
		step := 5 * time.Second
		if remaining < step do step = remaining
		time.sleep(step)

		sc, found := bridge_shell_session_scalars(&bridge_shell_session_map, ctx.session_id)
		if !found do return // reconciled away; nothing left to cap
		switch sc.status {
		case .Exited, .Killed, .Failed:
			return // finished on its own, which is the overwhelmingly common case
		case .Running, .Starting:
		}
	}

	// Still live at the cap. Kill it through the SAME path a user's kill takes
	// (bridge_hub_handle_shell_kill's worker), so a capped run is torn down, marked
	// and reported exactly like any other killed run rather than through a private
	// code path with its own subtly different behaviour.
	sc, found := bridge_shell_session_scalars(&bridge_shell_session_map, ctx.session_id)
	if !found do return
	switch sc.status {
	case .Exited, .Killed, .Failed:
		return
	case .Running, .Starting:
	}

	// An OWNED clone of the daemon key (shell_id, or session_id when it was never
	// recorded). The fallback lives in the accessor now, not here.
	shell_id, have_key := bridge_shell_session_shell_id(&bridge_shell_session_map, ctx.session_id)
	if !have_key do return
	defer bridge_shell_session_str_delete(&bridge_shell_session_map, shell_id)
	bridge_shell_session_update_status(&bridge_shell_session_map, ctx.session_id, .Killed, -1, false)
	// context.allocator, NOT runtime.default_allocator(), and that is the deliberate
	// choice rather than an oversight: Bridge_Shell_Kill_Ctx is freed by
	// bridge_shell_kill_worker through the implicit context.allocator, so allocating
	// it from a pinned heap here would pair a pinned alloc with an unpinned free —
	// the exact half-applied shape that makes the mismatch invisible until a context
	// carries a non-default allocator. One allocator per struct, on every path; see
	// the note on Bridge_Shell_Kill_Ctx itself.
	kctx := new(Bridge_Shell_Kill_Ctx)
	kctx.session_id = strings.clone(ctx.session_id)
	kctx.shell_id   = strings.clone(shell_id)
	thread.run_with_data(rawptr(kctx), bridge_shell_kill_worker)
}
