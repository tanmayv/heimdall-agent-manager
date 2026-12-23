// Remote mode (C3.1, plan docs/plans/c3-remote-bridge-runtime-increments.md rev 3 §3.1,
// §3.2, §3.7): the unchanged ham-bridge running in the per-user Cloudflare container.
//
// The container's entrypoint is `ham-bridge remote-entry` (PID 1). The Worker passes
// the bootstrap values as HEIMDALL_* environment variables (deploy/cloudflare README).
// remote-entry reads them, overwrites them in its own environment block, and forks the
// bridge with a CLEAN environment: the values go to the bridge over an inherited pipe
// (fd 3, HEIMDALL_REMOTE_BOOT_FD=3), which the bridge reads once and closes. So no
// process the bridge or an agent spawns inherits them, and the bridge's
// /proc/<pid>/environ never holds them. PID 1 forwards SIGTERM/SIGINT to the bridge,
// reaps children, and exits with the bridge's status.
//
// In the bridge, remote mode restores the state blob before anything reads config,
// saves it after every credential publication (bridge_refresh_after_publish) and on
// drain, and drains on SIGTERM: stop taking work, stop agents (SIGTERM, SIGKILL at
// 5 s), save state, exit 0, inside the Worker's 30 s deadline.
package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import procs "odin_test:supervisor/procs"
import httpc "odin_test:lib/httpc"

// REMOTE_BOOT_VARS and remote_boot_is_bootstrap_name: remote_boot_names.odin (portable).
REMOTE_BOOT_FD_ENV :: "HEIMDALL_REMOTE_BOOT_FD"
REMOTE_BOOT_FD :: 3
REMOTE_BOOT_MAX_BYTES :: 16 * 1024
// The first boot's re-exec (remote_enroll.odin bridge_remote_reexec) hands the values
// on a descriptor at or above this number, never on fd 3: the enroll-only runtime's
// threads still run until execve, and one of them may own (read, or close) whatever
// descriptor number 3 is in that process.
// The re-exec asks for >= REMOTE_BOOT_FD_REEXEC_MIN; when RLIMIT_NOFILE cannot reach
// it, a descriptor >= REMOTE_BOOT_FD_REEXEC_FLOOR (still a FRESH one: F_DUPFD returns a
// free number, which no thread owns; only dup2 onto a used number was the problem).
REMOTE_BOOT_FD_REEXEC_MIN :: 1000
REMOTE_BOOT_FD_REEXEC_FLOOR :: 64
REMOTE_BOOT_FD_REEXEC_LIMIT :: 4096

// remote_boot_fd_valid: fd 3 (remote-entry's fork) or a re-exec's fresh descriptor.
remote_boot_fd_valid :: proc(fd: int) -> bool {
	return fd == REMOTE_BOOT_FD || (fd >= REMOTE_BOOT_FD_REEXEC_FLOOR && fd < REMOTE_BOOT_FD_REEXEC_LIMIT)
}

Remote_Boot :: struct {
	owner, hub_url, state_url, state_token, boot_token, start_id, state_secret, pair_code, pair_salt: string,
}

// bridge_remote: set once at start in remote mode (heap strings, never logged).
bridge_remote: Remote_Boot
bridge_remote_active: bool
bridge_remote_saver: Remote_State_Saver
bridge_remote_root: string
// Set once a drain starts: agent launches are refused from then on.
bridge_remote_draining: bool
// The served generation was older than the newest (fallback restore).
bridge_remote_fallback_restore: bool
bridge_remote_first_boot: bool
// Set once the saved state is restored (or this is a first boot): before that a drain
// must not save, or it would overwrite the good state with an empty one.
bridge_remote_state_ready: bool
// Set after a final credential rejection: nothing more is saved (the blob would hold
// no credential and a re-enrol marker, so every later start would park).
bridge_remote_no_save: bool
// Held by the credential renewal worker around each attempt in remote mode; the drain
// takes it to stop renewals and wait for a rotation in flight (remote_drain_stop_renewals).
bridge_remote_rotation_mu: sync.Mutex
// Process exit (tests replace it).
bridge_remote_exit: proc(code: int) = proc(code: int) {os.exit(code)}

bridge_remote_mode_active :: proc() -> bool {
	return sync.atomic_load(&bridge_remote_active)
}

bridge_remote_is_draining :: proc() -> bool {
	return sync.atomic_load(&bridge_remote_draining)
}

@(private = "file")
remote_boot_field :: proc(b: ^Remote_Boot, name: string) -> ^string {
	switch name {
	case "HEIMDALL_REMOTE_OWNER":  return &b.owner
	case "HEIMDALL_HUB_URL":       return &b.hub_url
	case "HEIMDALL_STATE_URL":     return &b.state_url
	case "HEIMDALL_STATE_TOKEN":   return &b.state_token
	case "HEIMDALL_BOOT_TOKEN":    return &b.boot_token
	case "HEIMDALL_START_ID":      return &b.start_id
	case "HEIMDALL_STATE_SECRET":  return &b.state_secret
	case "HEIMDALL_PAIR_CODE":     return &b.pair_code
	case "HEIMDALL_PAIR_SALT":     return &b.pair_salt
	}
	return nil
}

// remote_boot_valid: the values remote mode needs (pairing values only on first boot).
remote_boot_valid :: proc(b: Remote_Boot) -> bool {
	return b.owner != "" && b.hub_url != "" && b.state_url != "" && b.state_token != ""
}

// remote_boot_encode: "NAME=value\n" lines (values never contain a newline or NUL).
remote_boot_encode :: proc(b: Remote_Boot, allocator := context.allocator) -> (out: []byte, ok: bool) {
	sb := strings.builder_make(allocator)
	bb := b
	for name in REMOTE_BOOT_VARS {
		v := remote_boot_field(&bb, name)^
		if v == "" do continue
		if strings.contains_any(v, "\n\x00") {strings.builder_destroy(&sb); return nil, false}
		fmt.sbprintf(&sb, "%s=%s\n", name, v)
	}
	return sb.buf[:], true
}

// remote_boot_decode parses remote_boot_encode's output (strings cloned to allocator).
remote_boot_decode :: proc(data: []byte, allocator := context.allocator) -> (b: Remote_Boot, ok: bool) {
	if len(data) > REMOTE_BOOT_MAX_BYTES do return {}, false
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if line == "" do continue
		eq := strings.index_byte(line, '=')
		if eq <= 0 do return {}, false
		field := remote_boot_field(&b, line[:eq])
		if field == nil do return {}, false
		field^ = strings.clone(line[eq + 1:], allocator)
	}
	return b, remote_boot_valid(b)
}

// remote_boot_from_env reads the bootstrap values from an environment list ("K=V").
remote_boot_from_env :: proc(env: []string, allocator := context.allocator) -> (b: Remote_Boot) {
	for entry in env {
		eq := strings.index_byte(entry, '=')
		if eq <= 0 do continue
		if field := remote_boot_field(&b, entry[:eq]); field != nil do field^ = strings.clone(entry[eq + 1:], allocator)
	}
	return
}

// remote_entry_child_env: the bridge's environment, the parent's minus every bootstrap
// name, plus the boot fd marker.
remote_entry_child_env :: proc(env: []string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, 0, len(env) + 1, allocator)
	for entry in env {
		eq := strings.index_byte(entry, '=')
		name := entry[:eq] if eq > 0 else entry
		if remote_boot_is_bootstrap_name(name) || name == REMOTE_BOOT_FD_ENV do continue
		append(&out, entry)
	}
	append(&out, fmt.aprintf("%s=%d", REMOTE_BOOT_FD_ENV, REMOTE_BOOT_FD, allocator = allocator))
	return out[:]
}

Remote_Boot_Load :: enum u8 {
	Not_Remote, // no marker: a normal (local) bridge
	Remote,
	Invalid,    // a marker but no usable values: the caller must exit, never run as local
}

// ---- State HTTP (the Worker's container routes) -------------------------------------

@(private = "file")
remote_state_request :: proc(method: httpc.Method, generation: i64, body: []byte, timeout_ms := 20_000, cancel: ^bool = nil) -> (resp: httpc.Response, err: httpc.Error) {
	url, perr := httpc.parse_url(bridge_remote.state_url, context.temp_allocator)
	if perr != .None do return {}, perr
	path: []string
	if generation > 0 do path = []string{fmt.tprintf("%d", generation)}
	req := httpc.Request {
		method        = method,
		url           = url,
		path          = path,
		headers       = []httpc.Header{{name = "Authorization", value = fmt.tprintf("Bearer %s", bridge_remote.state_token)}},
		timeout_ms    = timeout_ms,
		cancel        = cancel,
		max_redirects = 0,
		max_response_bytes = REMOTE_STATE_MAX_BYTES + 1024 * 1024,
	}
	if body != nil do req.body = httpc.raw_body("application/octet-stream", body)
	return httpc.send(req, context.temp_allocator)
}

remote_state_http_put :: proc(ctx: rawptr, generation: i64, body: []byte, timeout_ms: int, cancel: ^bool) -> (int, string, bool, bool) {
	resp, err := remote_state_request(.PUT, generation, body, timeout_ms, cancel)
	if err != .None do return 0, "", resp.may_have_sent, false
	return resp.status, string(resp.body), true, true
}

remote_state_snapshot_root :: proc(ctx: rawptr, prune: bool) -> ([]byte, bool) {
	blob, _, ok := remote_state_pack(bridge_remote_root, runtime.heap_allocator(), prune_first = prune)
	return blob, ok
}

@(private = "file")
remote_state_real_sleep :: proc(ctx: rawptr, ms: int) {
	time.sleep(time.Duration(ms) * time.Millisecond)
}

@(private = "file")
header_i64 :: proc(resp: httpc.Response, name: string) -> (i64, bool) {
	for h in resp.headers do if strings.equal_fold(h.name, name) {
		v, ok := strconv.parse_i64(strings.trim_space(h.value))
		return v, ok
	}
	return 0, false
}

Remote_Boot_Outcome :: enum u8 {
	Restored,
	First_Boot,
	Report_And_Exit, // missing, lost or undecryptable state: reported (bridge_remote_boot_failed); exit non-zero
	Exit,
}

// bridge_remote_restore_at_start: before anything reads config, restore the state
// blob into root (the container's $HOME). Starts the saver on success.
bridge_remote_restore_at_start :: proc(root: string) -> Remote_Boot_Outcome {
	if root == "" || !strings.has_prefix(root, "/") {
		fmt.eprintln("bridge remote mode: HOME must be an absolute path; refusing to restore state relative to the working directory")
		return .Exit
	}
	bridge_remote_root = strings.clone(root, runtime.heap_allocator())
	bridge_remote_report_reason = .None
	for attempt in 0 ..< 4 {
		resp, err := remote_state_request(.GET, 0, nil)
		status := 0 if err != .None else resp.status
		switch remote_restore_action(status, bridge_remote.pair_code != "") {
		case .Unpack:
			served, ok1 := header_i64(resp, "X-Heimdall-Generation")
			next, ok2 := header_i64(resp, "X-Heimdall-Next-Generation")
			if !ok1 || !ok2 {fmt.eprintln("bridge remote mode: state answer without generation headers"); return .Exit}
			files, uerr := remote_state_unpack(root, resp.body)
			if uerr != "" {
				fmt.eprintln("bridge remote mode: state does not unpack:", uerr)
				bridge_remote_report_reason = .State_Undecryptable
				return .Report_And_Exit
			}
			bridge_remote_fallback_restore = remote_restore_is_fallback(served, next)
			sync.atomic_store(&bridge_remote_state_ready, true)
			if bridge_remote_fallback_restore do fmt.eprintfln("bridge remote mode: restored generation %d, newest was %d (fallback); the refresh token may be spent", served, next - 1)
			fmt.printfln("bridge remote mode: restored %d files (generation %d)", files, served)
			bridge_remote_saver_start(next)
			return .Restored
		case .First_Boot:
			bridge_remote_first_boot = true
			// Not ready until the first-boot save (remote_enroll.odin): a stop or a save
			// trigger before the root is pinned must not store an identity with no pin.
			bridge_remote_saver_start(1)
			return .First_Boot
		case .Report_Missing:
			fmt.eprintln("bridge remote mode: no saved state and no pairing values (state missing)")
			bridge_remote_report_reason = .State_Missing
			return .Report_And_Exit
		case .Report_Lost:
			fmt.eprintln("bridge remote mode: the saved state is lost (410)")
			bridge_remote_report_reason = .State_Lost
			return .Report_And_Exit
		case .Retry:
			time.sleep(time.Duration(1 << uint(attempt)) * time.Second)
			continue
		case .Fail:
			fmt.eprintfln("bridge remote mode: state restore refused (HTTP %d)", status)
			return .Exit
		}
	}
	fmt.eprintln("bridge remote mode: the state store did not answer")
	return .Exit
}

bridge_remote_saver_start :: proc(next_gen: i64) {
	s := &bridge_remote_saver
	s.next_gen = next_gen
	s.put, s.snapshot, s.sleep = remote_state_http_put, remote_state_snapshot_root, remote_state_real_sleep
	thread.run_with_data(rawptr(s), proc(data: rawptr) {
		remote_state_saver_loop((^Remote_State_Saver)(data))
	})
}

// bridge_remote_state_changed: a save trigger (credential publication, enrolment, pin,
// unlock). No-op outside remote mode.
bridge_remote_state_changed :: proc() {
	if !bridge_remote_mode_active() || !sync.atomic_load(&bridge_remote_state_ready) do return
	remote_state_saver_mark_dirty(&bridge_remote_saver)
}

// bridge_remote_after_credential_start: a fallback restore may hold a spent refresh
// token, so ask for one refresh now, before the bridge takes work; a rejection ends in
// bridge_remote_on_final_rejection.
bridge_remote_after_credential_start :: proc() {
	if !bridge_remote_mode_active() || !bridge_remote_fallback_restore do return
	fmt.eprintln("bridge remote mode: fallback restore; refreshing the credential before taking work")
	bridge_credential_request_renewal("remote_fallback_restore")
}

// bridge_remote_on_final_rejection: the hub refused the refresh token for good (for
// example spent after a fallback restore). The hub revokes the family, which moves the
// remote bridge to needs_reenroll (C1.3). Save nothing more and exit once: no loop.
// bridge_remote_before_final_rejection: called before the rejection writes the
// re-enrol marker, so the saver (which checks the flag) never stores that state.
bridge_remote_before_final_rejection :: proc() {
	if bridge_remote_mode_active() do sync.atomic_store(&bridge_remote_no_save, true)
}

bridge_remote_on_final_rejection :: proc() {
	if !bridge_remote_mode_active() do return
	sync.atomic_store(&bridge_remote_no_save, true)
	fmt.eprintln("bridge remote mode: state_stale: the credential was rejected for good; exiting without saving (the hub marks this bridge for set-up again)")
	bridge_remote_exit(6)
}

// bridge_remote_refuses_new_work: drain step 1 (agent launches, lease pulls, shells).
bridge_remote_refuses_new_work :: proc() -> bool {
	return bridge_remote_mode_active() && bridge_remote_is_draining()
}

// ---- Drain on SIGTERM (§3.7; 3.1 does steps 1, 2, 5 and 6) ----------------------------

REMOTE_DRAIN_AGENT_GRACE_MS :: 5_000
REMOTE_DRAIN_SAVE_BUDGET_MS :: 8_000

// Drain budget against the Worker's 30 s hard stop (plan §3.7 plus this step):
//   stop work ~0 · rotation wait ≤ 6 s · agents ≤ 5 s grace + 1 s reap · save ≤ 8 s,
//   the takeover's wait for the saver included → worst case about 20 s.
// The 6 s rotation wait is not in the plan's §3.7 table; C3.6 (WIP commit and push,
// due to finish by t = 18 s) must budget around it.
REMOTE_DRAIN_ROTATION_WAIT_MS :: 6_000

Remote_Drain_Deps :: struct {
	ctx:         rawptr,
	stop_work:   proc(ctx: rawptr),
	// Stop credential renewals and wait (bounded) for a rotation in flight, so the final
	// snapshot holds the newest pair or its pending journal.
	stop_renewals: proc(ctx: rawptr, wait_ms: int) -> bool,
	stop_agents: proc(ctx: rawptr, grace_ms: int) -> (stopped, survivors: int),
	save:        proc(ctx: rawptr, budget_ms: int) -> bool,
}

Remote_Drain_Report :: struct {
	stopped, survivors: int,
	renewals_quiet:     bool,
	saved:              bool,
	skipped_save:       bool, // state never restored, or a final rejection: nothing to save
}

// remote_drain runs the drain steps in order: stop taking work and renewals, stop
// agents, save.
remote_drain :: proc(deps: Remote_Drain_Deps) -> (r: Remote_Drain_Report) {
	deps.stop_work(deps.ctx)
	r.renewals_quiet = deps.stop_renewals(deps.ctx, REMOTE_DRAIN_ROTATION_WAIT_MS)
	r.stopped, r.survivors = deps.stop_agents(deps.ctx, REMOTE_DRAIN_AGENT_GRACE_MS)
	if !sync.atomic_load(&bridge_remote_state_ready) || sync.atomic_load(&bridge_remote_no_save) {
		r.skipped_save = true
		return
	}
	r.saved = deps.save(deps.ctx, REMOTE_DRAIN_SAVE_BUDGET_MS)
	return
}

// remote_drain_exit_code: 0 when the state was saved (or there was none to save).
remote_drain_exit_code :: proc(r: Remote_Drain_Report) -> int {
	return 0 if r.saved || r.skipped_save else 1
}

// remote_drain_stop_renewals: renewals check bridge_remote_draining under the rotation
// lock; taking the lock waits for an attempt in flight (bounded).
remote_drain_stop_renewals :: proc(ctx: rawptr, wait_ms: int) -> bool {
	started := time.tick_now()
	for time.duration_milliseconds(time.tick_since(started)) < f64(wait_ms) {
		if sync.mutex_try_lock(&bridge_remote_rotation_mu) {
			sync.mutex_unlock(&bridge_remote_rotation_mu)
			return true
		}
		time.sleep(20 * time.Millisecond)
	}
	// A rotation still in flight: its request journal (.refresh-request-v1, and
	// .pending-rotation-v1 once the pair arrived) is on disk and in the snapshot, and
	// the next start finishes it (bridge_credential_recover_at_start).
	return false
}

remote_drain_stop_work :: proc(ctx: rawptr) {
	sync.atomic_store(&bridge_remote_draining, true)
}

remote_drain_stop_agents :: proc(ctx: rawptr, grace_ms: int) -> (int, int) {
	targets, _, _ := bridge_gate_end_sessions(allocator = context.temp_allocator)
	// C3.4: agents run as box, so the helper quiesces them (as box: SIGTERM, SIGKILL at
	// the grace); with uid separation on it also sweeps every box process.
	if bridge_remote_uid_active() do return remote_drain_quiesce_as_box(targets, grace_ms)
	if len(targets) == 0 do return 0, 0
	r := procs.stop(targets, grace_ms = grace_ms, wait_ms = 1_000)
	return r.signalled, r.survivors
}

// remote_drain_quiesce_as_box: drain step 2 through the uid helper. When the helper
// does not answer nothing is known to have stopped, so every target counts as a
// survivor.
remote_drain_quiesce_as_box :: proc(targets: []procs.Target, grace_ms: int) -> (stopped, survivors: int) {
	pids := make([]int, len(targets), context.temp_allocator)
	for t, i in targets do pids[i] = t.id.pid
	s, left, ok := bridge_remote_uid_quiesce(pids, grace_ms)
	if !ok {
		fmt.eprintln("bridge remote mode: the uid helper did not quiesce the agents")
		return 0, len(targets)
	}
	return s, left
}

// remote_drain_save: a forced save bounded by budget_ms (the takeover's wait included),
// taking over (aborting) any sequence the saver thread has in flight. A snapshot that
// fails (an unreadable tree) is retried while budget remains; a PUT sequence already
// spends the budget it is given.
remote_drain_save :: proc(ctx: rawptr, budget_ms: int) -> bool {
	s := (^Remote_State_Saver)(ctx) if ctx != nil else &bridge_remote_saver
	remote_state_saver_stop(s)
	started := time.tick_now()
	for {
		left := budget_ms - int(time.duration_milliseconds(time.tick_since(started)))
		if left < 200 do return false
		r := remote_state_save(s, force = true, budget_ms = left, takeover = true)
		switch r {
		case .Saved, .Clean: return true
		case .Failed:        return false
		case .Snapshot_Failed:
			fmt.eprintln("bridge remote mode: drain snapshot failed; retrying within the save budget")
			time.sleep(REMOTE_DRAIN_SNAPSHOT_RETRY_MS * time.Millisecond)
		}
	}
}

REMOTE_DRAIN_SNAPSHOT_RETRY_MS :: 100

