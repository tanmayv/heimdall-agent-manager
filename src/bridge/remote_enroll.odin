// Remote bridge first boot, unattended unlock and the undecryptable-state report
// (C3.2, plan docs/plans/c3-remote-bridge-runtime-increments.md rev 3 §3.3, §3.4).
//
// First boot (remote mode, no saved state, PAIR_* in the boot values), in order:
//   1. identity key + persistent wrap keypair (remote_vault.odin);
//   2. pair keys from the BROWSER's S and salt (fd 3), kind remote_bridge, armed until
//      PAIR_CODE_TTL_SECONDS after this boot started;
//   3. the device grant with bridge_device_kind remote_bridge, bridge_wrap_public_key
//      and a key_mac over pair_remote_bridge_payload; no code reissue, no service
//      restart (this is not `ham-bridge enroll`);
//   4. the enroll-only socket: the root is pinned ONLY by the browser's unseal v2 with
//      a valid pair_mac (bridge_pairing_first_pin_ok, kind remote_bridge);
//   5. vault-wrap (the hub half is written with the approval commit, before the pin):
//      seal the wrap private key under K = KDF(state_secret, hub_half);
//   6. save (pin, chain proof and sealed wrap key in the first blob);
//   7. S and the pair keys are wiped from memory (never on disk or in the blob);
//   8. not approved (or never pinned) before the code expires: exit non-zero, no report.
// It then replaces its own process image (same pid, same PID 1 parent, no service
// manager): the new image restores the blob it just saved and unlocks the vault the
// way every later boot does, through the normal runtime socket.
//
// Every later boot: bridge_remote_unlock_at_start (vault-wrap, K, wrap, checks against
// the pinned root); an unlock that fails is reported and the bridge exits.
package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import cfg_lib "odin_test:lib/config"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"

REMOTE_REPORT_PATH :: [?]string{"api", "v1", "remote-bridge", "report"}
REMOTE_FIRST_SAVE_BUDGET_MS :: 20_000
REMOTE_UNLOCK_ATTEMPTS :: 4

// ── The undecryptable-state report (§3.4, bridge side) ──────────────────────

// The reasons are the hub's REPORT_REASONS, as-is.
Remote_Report_Reason :: enum u8 {
	None,
	State_Undecryptable, // the saved state does not unpack
	Unlock_Failed,       // the vault-wrap unlock failed
	State_Lost,          // the state store answered 410
	State_Missing,       // 404 with no PAIR_* values
}

remote_report_reason_text :: proc(r: Remote_Report_Reason) -> string {
	switch r {
	case .None:                return ""
	case .State_Undecryptable: return "state_undecryptable"
	case .Unlock_Failed:       return "unlock_failed"
	case .State_Lost:          return "state_lost"
	case .State_Missing:       return "state_missing"
	}
	return ""
}

// Set by bridge_remote_restore_at_start when it answers .Report_And_Exit.
bridge_remote_report_reason: Remote_Report_Reason

// Remote_Report_Wire is the report body {owner, start_id, boot_token, reason}.
Remote_Report_Wire :: struct {
	owner:      string,
	start_id:   string,
	boot_token: string,
	reason:     string,
}

// Remote_Report_Send posts one report (tests capture it). True when the hub answered.
Remote_Report_Send :: proc(api_base: string, body: Remote_Report_Wire) -> bool

bridge_remote_report_send: Remote_Report_Send = remote_report_http

remote_report_http :: proc(api_base: string, body: Remote_Report_Wire) -> bool {
	path := REMOTE_REPORT_PATH
	// Unauthenticated by design: the boot token of this start is the credential.
	resp, err := bridge_hub_http_send_alloc({
		method = .POST, url = bridge_hub_url(api_base), path = path[:],
		body = httpc.json_body(body), timeout_ms = 10_000, max_redirects = 0,
	})
	defer httpc.response_destroy(&resp)
	if err != .None do return false
	return resp.status == 200
}

// bridge_remote_report tells the hub this start cannot use its state (undecryptable,
// failed unlock, 410, or 404 without PAIR_*), so the hub moves the remote bridge to
// needs_reenroll instead of restarting it into the same failure. The boot token, the
// only credential, is never logged.
bridge_remote_report :: proc(reason: Remote_Report_Reason) -> bool {
	if !bridge_remote_mode_active() || reason == .None do return false
	text := remote_report_reason_text(reason)
	if bridge_remote.boot_token == "" {
		fmt.eprintfln("bridge remote mode: %s, but this start has no boot token; not reported", text)
		return false
	}
	api_base, ok := bridge_enroll_hub_url(bridge_remote.hub_url, context.temp_allocator)
	if !ok {
		fmt.eprintfln("bridge remote mode: %s, but the hub URL is unusable; not reported", text)
		return false
	}
	sent := bridge_remote_report_send(api_base, Remote_Report_Wire{owner = bridge_remote.owner, start_id = bridge_remote.start_id, boot_token = bridge_remote.boot_token, reason = text})
	fmt.eprintfln("bridge remote mode: reported %s to the hub (%s)", text, "answered" if sent else "no answer")
	return sent
}

// bridge_remote_boot_failed: the exit code for a start that cannot run, after the
// report (main.odin). Report_And_Exit reports bridge_remote_report_reason.
bridge_remote_boot_failed :: proc(outcome: Remote_Boot_Outcome) -> int {
	#partial switch outcome {
	case .Report_And_Exit:
		_ = bridge_remote_report(bridge_remote_report_reason)
		return 4
	}
	return 5
}

// ── Wiping S ────────────────────────────────────────────────────────────────

// bridge_remote_wipe_pairing overwrites S and the salt in place and drops the armed
// pair keys. Idempotent.
bridge_remote_wipe_pairing :: proc() {
	if len(bridge_remote.pair_code) > 0 do mem.zero_explicit(raw_data(bridge_remote.pair_code), len(bridge_remote.pair_code))
	if len(bridge_remote.pair_salt) > 0 do mem.zero_explicit(raw_data(bridge_remote.pair_salt), len(bridge_remote.pair_salt))
	bridge_remote.pair_code, bridge_remote.pair_salt = "", ""
	bridge_pairing_disarm()
}

// ── First boot ──────────────────────────────────────────────────────────────

// Remote_Enrol_Deps: the hub calls and clock of the first boot (tests fake them).
Remote_Enrol_Deps :: struct {
	ctx:        rawptr,
	now_ms:     proc(ctx: rawptr) -> i64,
	sleep_ms:   proc(ctx: rawptr, ms: int),
	derive:     proc(ctx: rawptr, code: string, c: vault.Pair_Context) -> (vault.Pair_Keys, bool),
	authorize:  proc(ctx: rawptr, api_base: string, req: Bridge_Authorize_Request) -> (resp: Bridge_Authorize_Response, status: int, ok: bool),
	poll:       proc(ctx: rawptr, api_base, device_code, verifier, epoch: string) -> (Bridge_Enroll_Poll_Status, Bridge_Enroll_Credential, int),
	// After approval and the identity commit: open the enroll-only socket and wait until
	// deadline_ms for the browser's first pin and the hub's commit. True once committed.
	complete:   proc(ctx: rawptr, cred: Bridge_Enroll_Credential, api_base: string, deadline_ms: i64) -> bool,
	vault_wrap: proc(ctx: rawptr, api_base, access_token: string) -> (status: int, body: string, ok: bool),
	save:       proc(ctx: rawptr) -> bool,
}

Remote_First_Boot_Outcome :: enum u8 {
	Enrolled,
	Not_Approved, // not approved or never pinned before the code expired: no report
	Failed,       // anything else: exit non-zero, no report (the state is not broken)
}

Remote_First_Boot_Result :: struct {
	outcome:   Remote_First_Boot_Outcome,
	bridge_id: string, // temp-allocated
	message:   string,
}

// bridge_remote_enrol_first_boot enrols this remote bridge with the browser's S (§3.3 steps
// 1-8). S and the pair keys are wiped on every path out.
bridge_remote_enrol_first_boot :: proc(deps: Remote_Enrol_Deps) -> (r: Remote_First_Boot_Result) {
	defer bridge_remote_wipe_pairing()
	defer if r.outcome != .Enrolled do bridge_remote_wrap_forget()
	fail :: proc(outcome: Remote_First_Boot_Outcome, msg: string) -> Remote_First_Boot_Result {
		fmt.eprintln("bridge remote first boot:", msg)
		return Remote_First_Boot_Result{outcome = outcome, message = msg}
	}
	started_ms := deps.now_ms(deps.ctx)
	// Step 2's deadline: the code's lifetime from this boot, whatever the hub says.
	deadline_ms := started_ms + i64(vault.PAIR_CODE_TTL_SECONDS) * 1000
	api_base, base_ok := bridge_enroll_hub_url(bridge_remote.hub_url, context.temp_allocator)
	if !base_ok || !bridge_keystore_set_hub(api_base) do return fail(.Failed, "HEIMDALL_HUB_URL is not a usable hub URL")
	if bridge_remote.pair_code == "" || !vault.valid_pair_salt_hex(bridge_remote.pair_salt) do return fail(.Failed, "the pairing values are missing or malformed")

	// Step 1: the keys. The ECDH key is this process's unseal key; the identity and
	// the wrap key are persistent (identity committed below, wrap key sealed in step 5).
	bridge_unseal_init()
	ecdh_hex := bridge_get_public_key_hex()
	identity_hex, identity_ok := bridge_unseal_identity_generate_for_enrollment()
	wrap_hex, wrap_ok := bridge_remote_wrap_generate()
	if ecdh_hex == "" || !identity_ok || !wrap_ok do return fail(.Failed, "the OS random source failed; no keys")

	// Step 2: the pair keys, from the browser's S (never drawn here).
	pair_origin, origin_ok := bridge_hub_pair_origin(api_base, context.temp_allocator)
	if !origin_ok do return fail(.Failed, "no canonical pairing origin for the hub")
	keys, keys_ok := deps.derive(deps.ctx, bridge_remote.pair_code, vault.Pair_Context{kind = "remote_bridge", hub_origin = pair_origin, pair_salt = bridge_remote.pair_salt})
	defer vault.pair_keys_wipe(&keys)
	if !keys_ok do return fail(.Failed, "the pairing code does not derive (malformed S)")

	// Step 3: the device grant, kind remote_bridge, key_mac over the remote payload.
	verifier, verifier_ok := bridge_enroll_random_token(context.temp_allocator)
	if !verifier_ok do return fail(.Failed, "the OS random source failed; no PKCE verifier")
	challenge := bridge_pkce_challenge(verifier, context.temp_allocator)
	proof, proof_ok := bridge_unseal_identity_enrollment_proof(ecdh_hex, challenge)
	payload, payload_ok := vault.pair_remote_bridge_payload(identity_hex, ecdh_hex, wrap_hex, challenge, context.temp_allocator)
	key_mac, mac_ok := vault.pair_key_mac_hex(&keys, "remote_bridge", payload, context.temp_allocator)
	if !proof_ok || !payload_ok || !mac_ok do return fail(.Failed, "could not build the pairing values")
	bridge_pairing_arm(&keys, deadline_ms)
	req := bridge_enroll_authorize_request(bridge_enroll_machine_descriptor(context.temp_allocator), ecdh_hex, challenge, identity_hex, proof, vault.pair_lookup_hex(&keys, context.temp_allocator), key_mac, bridge_remote.pair_salt, pair_origin)
	req.bridge_device_kind = "remote_bridge"
	req.bridge_wrap_public_key = wrap_hex
	authorized, status, sent := deps.authorize(deps.ctx, api_base, req)
	if !sent || status != 200 || authorized.data.device_code == "" do return fail(.Failed, fmt.tprintf("the hub refused the device grant (HTTP %d)", status))
	interval := authorized.data.interval if authorized.data.interval > 0 else BRIDGE_ENROLL_DEFAULT_INTERVAL_SECONDS

	// Poll until approved or the code's lifetime ends. No reissue: S is the browser's.
	cred: Bridge_Enroll_Credential
	poll: for {
		if deps.now_ms(deps.ctx) >= deadline_ms do return fail(.Not_Approved, "not approved before the pairing code expired")
		deps.sleep_ms(deps.ctx, interval * 1000)
		st, c, retry_after := deps.poll(deps.ctx, api_base, authorized.data.device_code, verifier, authorized.data.grant_epoch)
		switch st {
		case .Approved:
			cred = c
			break poll
		case .Pending:
		case .Slow_Down:
			interval = max(retry_after, interval + BRIDGE_ENROLL_DEFAULT_INTERVAL_SECONDS)
		case .Expired, .Code_Lost:
			return fail(.Not_Approved, "the device grant expired (or the hub lost it) before it was approved")
		case .Denied:
			return fail(.Not_Approved, "the device grant was denied")
		case .Fatal:
			return fail(.Failed, "the hub rejected the device grant poll")
		}
	}
	r.bridge_id = strings.clone(cred.bridge_id, context.temp_allocator)
	// The remote bridge is the boot owner's: an approval into another account is refused.
	if cred.owner_user_id == "" || cred.owner_user_id != bridge_remote.owner do return fail(.Failed, "the hub approved this bridge into another account than the container's owner")
	if !keystore_bridge_id_ok(cred.bridge_id) do return fail(.Failed, "the hub returned an unusable bridge id")
	if !bridge_unseal_identity_commit_enrollment(cred.bridge_id, cred.owner_user_id) do return fail(.Failed, "the identity key could not be committed")

	// Step 4: the first pin (browser unseal v2 with pair_mac) and the hub's commit.
	if !deps.complete(deps.ctx, cred, api_base, deadline_ms) || bridge_account_fingerprint(cred.bridge_id) == "" {
		outcome: Remote_First_Boot_Outcome = .Not_Approved if deps.now_ms(deps.ctx) >= deadline_ms else .Failed
		return fail(outcome, "the account root was not pinned by the approver's unseal")
	}
	bridge_remote_wipe_pairing() // step 7 (also deferred): S has done its job

	// Step 5: vault-wrap. The hub half is written in the approval's commit, which
	// precedes the pin, so it is readable now.
	// Bounded retry like every later boot, within the first boot's deadline: the user
	// has approved and the hub has committed, so one transient failure must not strand
	// the record.
	vw_status: int
	vw_body: string
	vw_sent := false
	for attempt in 0 ..< REMOTE_UNLOCK_ATTEMPTS {
		vw_status, vw_body, vw_sent = deps.vault_wrap(deps.ctx, api_base, cred.access_token)
		if vw_sent && !remote_vault_wrap_retryable(vw_status) do break
		wait := 1000 << uint(attempt)
		if attempt + 1 >= REMOTE_UNLOCK_ATTEMPTS || deps.now_ms(deps.ctx) + i64(wait) >= deadline_ms do break
		deps.sleep_ms(deps.ctx, wait)
	}
	if !vw_sent || vw_status != 200 do return fail(.Failed, fmt.tprintf("vault-wrap was not released after the approval commit (HTTP %d)", vw_status))
	vw, vw_ok := remote_vault_wrap_decode(vw_body)
	if !vw_ok do return fail(.Failed, "vault-wrap answer is malformed")
	if sealed, msg := bridge_remote_seal_wrap_key(cred.bridge_id, bridge_remote.state_secret, &vw); !sealed do return fail(.Failed, msg)
	bridge_remote_wrap_forget()

	// Step 6: save the pin, chain proof and sealed wrap key.
	if !deps.save(deps.ctx) do return fail(.Failed, "the first state save did not land")
	r.outcome = .Enrolled
	return
}

// ── First boot: the real hub calls ──────────────────────────────────────────

Remote_Enrol_Real :: struct {
	args: []string,
}

remote_enrol_real_deps :: proc(real: ^Remote_Enrol_Real) -> Remote_Enrol_Deps {
	return Remote_Enrol_Deps{
		ctx = real,
		now_ms = proc(ctx: rawptr) -> i64 {return bridge_now_unix_ms()},
		sleep_ms = proc(ctx: rawptr, ms: int) {time.sleep(time.Duration(ms) * time.Millisecond)},
		derive = proc(ctx: rawptr, code: string, c: vault.Pair_Context) -> (vault.Pair_Keys, bool) {return vault.pair_keys_derive(code, c)},
		authorize = proc(ctx: rawptr, api_base: string, req: Bridge_Authorize_Request) -> (out: Bridge_Authorize_Response, status: int, ok: bool) {
			path := BRIDGE_ENROLL_AUTHORIZE_PATH
			resp, err := bridge_hub_http_send_alloc({method = .POST, url = bridge_hub_url(api_base), path = path[:], body = httpc.json_body(req)})
			defer httpc.response_destroy(&resp)
			if err != .None do return {}, 0, false
			if resp.status == 200 && json.unmarshal(resp.body, &out, json.Specification.JSON, context.temp_allocator) != nil do return {}, resp.status, false
			return out, resp.status, true
		},
		poll = proc(ctx: rawptr, api_base, device_code, verifier, epoch: string) -> (Bridge_Enroll_Poll_Status, Bridge_Enroll_Credential, int) {
			return bridge_enroll_poll_once(api_base, device_code, verifier, epoch, context.temp_allocator)
		},
		complete = proc(ctx: rawptr, cred: Bridge_Enroll_Credential, api_base: string, deadline_ms: i64) -> bool {
			real := (^Remote_Enrol_Real)(ctx)
			// Every bridge grant is minted pending (REQ-EA): the credential authenticates
			// only the enroll-only socket until the pin is acknowledged and committed.
			if !cred.enrollment_pending {
				fmt.eprintln("bridge remote first boot: the hub did not mint a pending enrolment; refusing")
				return false
			}
			token_file := bridge_enroll_token_file_from_args(real.args, api_base, cred.bridge_id, context.temp_allocator)
			config_path := cfg_lib.config_path_from_args(real.args)
			if token_file == "" do return false
			return bridge_enroll_atomic_run(real.args, cred, token_file, config_path, api_base) && bridge_enroll_atomic_state() == .Committed
		},
		vault_wrap = remote_vault_wrap_http,
		save = proc(ctx: rawptr) -> bool {
			// The pin and the sealed wrap key exist now: from here the state is worth saving.
			sync.atomic_store(&bridge_remote_state_ready, true)
			remote_state_saver_mark_dirty(&bridge_remote_saver)
			r := remote_state_save(&bridge_remote_saver, force = true, budget_ms = REMOTE_FIRST_SAVE_BUDGET_MS)
			return r == .Saved
		},
	}
}

// remote_vault_wrap_http: GET /api/v1/bridge/self/vault-wrap with the bridge's bearer.
// The body holds the hub half: it is never logged.
remote_vault_wrap_http :: proc(ctx: rawptr, api_base, access_token: string) -> (status: int, body: string, ok: bool) {
	if strings.trim_space(access_token) == "" do return 0, "", false
	path := BRIDGE_VAULT_WRAP_PATH
	resp, err := bridge_hub_http_send_alloc({
		method = .GET, url = bridge_hub_url(api_base), path = path[:],
		headers = {{name = "Authorization", value = strings.concatenate({"Bearer ", strings.trim_space(access_token)}, context.temp_allocator)}},
		timeout_ms = 15_000, max_redirects = 0,
	}, context.temp_allocator)
	if err != .None do return 0, "", false
	return resp.status, string(resp.body), true
}

// bridge_remote_first_boot_main runs the first boot and, once enrolled, replaces this
// process image with a fresh start of the bridge (bridge_remote_reexec). Returns only
// on failure, with the exit code (no report: nothing is broken, see step 8).
bridge_remote_first_boot_main :: proc(args: []string) -> int {
	real := Remote_Enrol_Real{args = args}
	r := bridge_remote_enrol_first_boot(remote_enrol_real_deps(&real))
	switch r.outcome {
	case .Enrolled:
		fmt.printfln("bridge remote first boot: enrolled as %s; the account root is pinned and the wrap key sealed", r.bridge_id)
		return bridge_remote_reexec(args)
	case .Not_Approved:
		return 8
	case .Failed:
		return 9
	}
	return 9
}

// bridge_remote_reexec replaces this process image with the bridge again (same pid,
// so PID 1 keeps supervising it), the boot values handed over on a fresh fd 3 without
// the pairing values. The new image restores the state saved by the first boot and
// unlocks through vault-wrap like every later boot. Returns only on failure.
bridge_remote_reexec :: proc(args: []string) -> int {
	remote_state_saver_stop(&bridge_remote_saver)
	// The enroll-only runtime may have started ham-pty-host (as this uid, on its own
	// socket) for its transport probe. The new image never uses it (with uid separation
	// ham-pty-host runs as box), so it must not outlive this image as an orphan of the
	// bridge's uid (found in the C3.5 container run). First, before the boot pipe:
	// the process handle's descriptor may be fd 3, which the pipe is about to take.
	remote_reexec_stop_pty_host()
	boot := bridge_remote
	boot.pair_code, boot.pair_salt = "", ""
	payload, ok := remote_boot_encode(boot, context.temp_allocator)
	if !ok do return 9
	defer mem.zero_explicit(raw_data(payload), len(payload))
	exe, exe_err := os.get_executable_path(context.temp_allocator)
	if exe_err != nil do return 9
	env, _ := os.environ(context.temp_allocator)
	child_env := remote_entry_child_env(env, context.temp_allocator)
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, exe)
	for a in args[1:] do append(&argv, a)
	boot_fd, piped, note := remote_reexec_boot_pipe(payload)
	if note != "" do fmt.eprintln("bridge remote first boot:", note)
	if !piped do return 9
	// The new image reads the values from boot_fd (remote_entry_child_env set fd 3).
	for &e in child_env do if strings.has_prefix(e, REMOTE_BOOT_FD_ENV + "=") {
		e = fmt.tprintf("%s=%d", REMOTE_BOOT_FD_ENV, int(boot_fd))
	}
	p := remote_entry_prepare(exe, argv[:], child_env, payload, context.temp_allocator)
	// The enroll-only runtime is still running: its sockets, the keystore and curl
	// handles must not reach the new image. Mark every other descriptor above stderr
	// close-on-exec (not close: the runtime's threads still hold them until execve).
	remote_reexec_cloexec_except(boot_fd)
	posix.execve(p.exe, raw_data(p.argv), raw_data(p.env))
	fmt.eprintln("bridge remote first boot: could not start the bridge again")
	return 9
}

// remote_reexec_stop_pty_host: SIGTERM the ham-pty-host this process started (if any),
// SIGKILL after 2 s. It hosts nothing yet: a first boot launches no agent.
remote_reexec_stop_pty_host :: proc() {
	if !bridge_pty_host_daemon_process_running(&pty_host_daemon_process, &pty_host_daemon_has_process) do return
	_ = os.process_terminate(pty_host_daemon_process)
	if _, err := os.process_wait(pty_host_daemon_process, 2 * time.Second); err == nil {
		pty_host_daemon_has_process = false
		return
	}
	_ = os.process_kill(pty_host_daemon_process)
	_, _ = os.process_wait(pty_host_daemon_process, 1 * time.Second)
	pty_host_daemon_has_process = false
}

// ── Every later boot ────────────────────────────────────────────────────────

Remote_Unlock_Outcome :: enum u8 {
	Unlocked,
	Report_And_Exit, // the hub refused, or the wrap / sealed key / checks failed
	Exit,            // the hub could not be reached: exit without a report (retryable)
}

// bridge_remote_unlock_at_start (§3.3 "every later boot"): fetch vault-wrap, derive K,
// open the sealed wrap key and the wrap, install against the pinned root, save.
bridge_remote_unlock_at_start :: proc(fetch: proc(ctx: rawptr, api_base, access_token: string) -> (int, string, bool) = remote_vault_wrap_http, sleep_ms: proc(ms: int) = nil) -> (Remote_Unlock_Outcome, string) {
	bridge_id := strings.trim_space(bridge_config.daemon_id)
	api_base := strings.trim_space(bridge_config.daemon_url)
	if !keystore_bridge_id_ok(bridge_id) || api_base == "" do return .Report_And_Exit, "the restored state names no enrolled bridge"
	status: int
	body: string
	sent := false
	for attempt in 0 ..< REMOTE_UNLOCK_ATTEMPTS {
		// A fresh snapshot each time: a 401 for an expired access token asks the
		// credential owner for one renewal (hub_http.odin), and the retry presents it.
		status, body, sent = fetch(nil, api_base, bridge_credential_snapshot(context.temp_allocator))
		if sent && !remote_vault_wrap_retryable(status) do break
		if attempt + 1 < REMOTE_UNLOCK_ATTEMPTS {
			wait := 1000 << uint(attempt)
			if sleep_ms != nil do sleep_ms(wait)
			else do time.sleep(time.Duration(wait) * time.Millisecond)
		}
	}
	if !sent || status != 200 {
		// Only a refusal that is definitive for this identity means the state cannot be
		// unlocked. Unreachable, 5xx, 401, 408/429, the owner's request budget and a
		// plan-disabled bridge are not: exit without a report (retryable); a refresh
		// token the hub rejects for good ends in bridge_remote_on_final_rejection.
		if sent && remote_vault_wrap_refusal_definitive(status, body) do return .Report_And_Exit, fmt.tprintf("the hub refused vault-wrap (HTTP %d)", status)
		return .Exit, fmt.tprintf("vault-wrap not available now (HTTP %d)", status)
	}
	vw, ok := remote_vault_wrap_decode(body)
	if !ok do return .Report_And_Exit, "vault-wrap answer is malformed"
	unlocked, msg := bridge_remote_unlock_with(bridge_id, bridge_remote.state_secret, &vw)
	if !unlocked do return .Report_And_Exit, msg
	bridge_remote_state_changed() // a save trigger: after each unlock
	return .Unlocked, ""
}

REMOTE_REEXEC_FD_LIMIT :: 4096

// remote_reexec_boot_pipe: a pipe holding payload (write end closed), its read end
// moved to a descriptor >= REMOTE_BOOT_FD_REEXEC_MIN that is not close-on-exec.
//
// Not fd 3 (C3.5b, a flaky "boot values missing or malformed" after the first boot):
// the enroll-only runtime's threads keep running until execve, and fd 3 in this
// process belongs to one of them (the hub socket, a process handle...). dup2 onto fd 3
// closed that descriptor under its owner, which then closed (or read) "its" fd 3, and
// the new image found the boot pipe empty or gone. A fresh high descriptor is owned by
// nobody else: descriptors are allocated lowest-first.
//
// F_DUPFD with a minimum of 1000 fails (EINVAL) when the soft RLIMIT_NOFILE is 1000 or
// less: the soft limit is then raised toward the hard limit (at most 4096) and the
// call retried; if the hard limit is too low as well, a fresh descriptor >= 64 is used.
// note names what happened (a fixed string, "" for the usual case); the caller logs it.
// Only system calls: safe in a forked child (the tests run it there).
remote_reexec_boot_pipe :: proc(payload: []byte) -> (fd: posix.FD, ok: bool, note: string) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return -1, false, "pipe failed"
	written := 0
	for written < len(payload) {
		n := posix.write(fds[1], raw_data(payload[written:]), uint(len(payload)) - uint(written))
		if n < 0 {
			if posix.errno() == .EINTR do continue
			break
		}
		written += int(n)
	}
	posix.close(fds[1])
	if written != len(payload) {posix.close(fds[0]); return -1, false, "pipe write failed"}
	high := posix.FD(posix.fcntl(fds[0], .DUPFD, c.int(REMOTE_BOOT_FD_REEXEC_MIN)))
	if high < 0 {
		rl: posix.rlimit
		if posix.getrlimit(.NOFILE, &rl) == .OK && rl.rlim_max > posix.rlim_t(REMOTE_BOOT_FD_REEXEC_MIN) {
			rl.rlim_cur = min(rl.rlim_max, posix.rlim_t(REMOTE_BOOT_FD_REEXEC_LIMIT))
			if posix.setrlimit(.NOFILE, &rl) == .OK {
				high = posix.FD(posix.fcntl(fds[0], .DUPFD, c.int(REMOTE_BOOT_FD_REEXEC_MIN)))
				note = "RLIMIT_NOFILE soft limit was at most 1000: raised toward the hard limit for the boot descriptor"
			}
		}
		if high < 0 {
			high = posix.FD(posix.fcntl(fds[0], .DUPFD, c.int(REMOTE_BOOT_FD_REEXEC_FLOOR)))
			note = "RLIMIT_NOFILE hard limit is at most 1000: the boot values use a fresh descriptor from 64"
		}
	}
	posix.close(fds[0])
	if high < 0 || !remote_boot_fd_valid(int(high)) {
		if high >= 0 do posix.close(high)
		return -1, false, "no fresh descriptor between 64 and 4095 (RLIMIT_NOFILE too low)"
	}
	return high, true, note
}

// remote_reexec_cloexec_except marks every descriptor above stderr but keep
// close-on-exec. Returns how many it changed.
remote_reexec_cloexec_except :: proc(keep: posix.FD) -> int {
	n := 0
	for fd in 3 ..< REMOTE_REEXEC_FD_LIMIT {
		if posix.FD(fd) == keep do continue
		flags := posix.fcntl(posix.FD(fd), .GETFD)
		if flags < 0 do continue
		if flags & i32(posix.FD_CLOEXEC) == 0 {
			posix.fcntl(posix.FD(fd), .SETFD, flags | i32(posix.FD_CLOEXEC))
			n += 1
		}
	}
	return n
}

// remote_vault_wrap_retryable:an answer worth asking again for (server side, timeout,
// rate or budget refusal, or a 401 the credential renewal may fix).
remote_vault_wrap_retryable :: proc(status: int) -> bool {
	return status >= 500 || status == 401 || status == 408 || status == 429
}

// remote_vault_wrap_refusal_definitive: the hub's vault-wrap handler refuses this
// identity for good only with 403 "forbidden" (revoked, the remote record is not
// active, no standing wrap) or 404 (the bridge is unknown). Every other refusal,
// including the budget's 409/429 and plan_limit_reached, says nothing about the state.
remote_vault_wrap_refusal_definitive :: proc(status: int, body: string) -> bool {
	if status == 404 do return true
	if status != 403 do return false
	Wire :: struct {error: struct {code: string `json:"code"`} `json:"error"`}
	w: Wire
	if json.unmarshal(transmute([]u8)body, &w, json.Specification.JSON, context.temp_allocator) != nil do return false
	return w.error.code == "forbidden"
}

// bridge_remote_unlock_or_exit is main's call: unlock, or report and exit.
bridge_remote_unlock_or_exit :: proc(fetch: proc(ctx: rawptr, api_base, access_token: string) -> (int, string, bool) = remote_vault_wrap_http, sleep_ms: proc(ms: int) = nil) {
	if !bridge_remote_mode_active() do return
	outcome, msg := bridge_remote_unlock_at_start(fetch, sleep_ms)
	switch outcome {
	case .Unlocked:
		fmt.println("bridge remote mode: vault unlocked from the standing wrap")
	case .Report_And_Exit:
		fmt.eprintln("bridge remote mode: unlock failed:", msg)
		_ = bridge_remote_report(.Unlock_Failed)
		bridge_remote_exit(7)
	case .Exit:
		fmt.eprintln("bridge remote mode: unlock not possible now:", msg)
		bridge_remote_exit(5)
	}
}

