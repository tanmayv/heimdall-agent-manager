package apps

import "core:fmt"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import shells "odin_test:hub/service/shell_session"

// The reconciler: one step of one run at a time. A step reads what is wanted and what the bridge runs
// now, then sends at most what is missing. Nothing depends on an answer arriving: a start is stored as
// a new generation before it is sent, and sending the same generation again never starts twice. So a
// lost reply, a crashed bridge or a restarted Hub all end in the next step.
//
// Stored state changes only here; entries change only what is wanted (desired).

HEALTH_TIMEOUT_SECONDS :: 120 // from start to the first healthy check
UNHEALTHY_SECONDS :: 60 // a running process that stays unhealthy is restarted
RESTART_MAX :: 5
RESTART_STABLE_SECONDS :: 600 // after this long a process has its whole budget again
INPUTS_WAIT_SECONDS :: 15 * 60
TIMEOUT_GRACE_SECONDS :: 30 // the bridge enforces a script's timeout itself

// Next says when a run is looked at again.
Next :: enum {Now, Soon, Later, Done}

@(private)
View :: struct {
	run:       domain.App_Run,
	app:       domain.App,
	processes: []domain.App_Process,
	open:      []domain.App_Run, // open runs of the environment
	reported:  Package,
	known:     bool, // the package of the run's commit
	volumes:   []domain.App_Volume, // of the environment
	now:       string,
	now_ms:    i64,

	stored_run:       domain.App_Run, // as in the database
	stored_processes: []domain.App_Process,
}

@(private)
load :: proc(svc: ^Service, owner: domain.User_ID, run_id: domain.App_Run_ID) -> (v: View, err: domain.Domain_Error) {
	uow, began, begin_err := iface.unit_of_work_begin(svc.factory)
	if !began do return {}, begin_err
	defer tx_end(&uow)
	repo := &uow.repos.apps
	v.run, err = repo.run_get(repo.ctx, owner, run_id)
	if err.code != .None do return
	v.app, err = repo.get(repo.ctx, owner, v.run.app_id)
	if err.code != .None do return
	v.processes, err = repo.process_list(repo.ctx, owner, run_id)
	if err.code != .None do return
	v.open, err = open_runs(repo, v.run.env_id)
	if err.code != .None do return
	v.volumes, err = repo.volume_list(repo.ctx, owner, v.run.env_id)
	if err.code != .None do return
	v.reported, v.known = stored_package(repo, owner, v.run.app_id, v.run.commit_sha)
	v.now = platform.clock_now(svc.clock)
	v.now_ms, _ = platform.rfc3339_to_unix_ms(v.now)
	remember(&v)
	return
}

// save stores the run and its processes. A step that cannot store does not act.
@(private)
save :: proc(svc: ^Service, v: ^View) -> bool {
	changed := v.run != v.stored_run
	for p, i in v.processes do changed ||= p != v.stored_processes[i]
	if !changed do return true // a steady run writes nothing
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return false
	defer tx_end(&uow)
	repo := &uow.repos.apps
	if repo.run_update(repo.ctx, v.run).code != .None do return false
	for p, i in v.processes do if p != v.stored_processes[i] && repo.process_update(repo.ctx, p).code != .None do return false
	if tx_commit(&uow).code != .None do return false
	remember(v)
	announce(svc, v.run.owner_user_id, v.run.app_id)
	return true
}

@(private)
remember :: proc(v: ^View) {
	v.stored_run = v.run
	v.stored_processes = make([]domain.App_Process, len(v.processes))
	copy(v.stored_processes, v.processes)
}

@(private)
set_reason :: proc(v: ^View, reason: string, detail := "") {
	v.run.reason, v.run.reason_detail = reason, detail
}

// fail ends a run. It stays open until its processes are gone.
@(private)
fail :: proc(svc: ^Service, v: ^View, reason: string, detail := "") -> Next {
	v.run.status = .Failed
	set_reason(v, reason, detail)
	return .Now if save(svc, v) else .Soon
}

// keep stores a step's result.
@(private)
keep :: proc(svc: ^Service, v: ^View, next: Next) -> Next {
	return next if save(svc, v) else .Soon
}

@(private)
seconds_since :: proc(v: ^View, at: string) -> int {
	ms, ok := platform.rfc3339_to_unix_ms(at)
	return int((v.now_ms - ms) / 1000) if ok else 0
}

@(private)
error_reason :: proc(err: domain.Domain_Error) -> string {
	#partial switch err.code {
	case .Vault_Locked: return "vault_locked"
	case .Bridge_Offline: return REASON_BRIDGE_OFFLINE
	}
	return err.cause if err.cause != "" else REASON_BRIDGE_UNAVAILABLE
}

// Refusal says what a bridge's code means for a run.
@(private)
Refusal :: enum {
	Wait,    // blocked: not a failure of the app, and it resumes by itself
	Prepare, // the code must be prepared again
	Attempt, // this start failed; it counts against the budget
	Fatal,
	Ended,   // this very start ran already
}

@(private)
refusal :: proc(code: string) -> Refusal {
	switch code {
	case "vault_locked", "grant_missing", "grant_mismatch", "grant_unreadable", "grant_changed", "commit_not_published",
	     REASON_VOLUME_IN_USE, REASON_VOLUME_MISSING, REASON_SECRET_LOCKED, REASON_SECRET_UNREADABLE, REASON_INPUTS_MISSING, "app_service_not_running", shells.APP_BRIDGE_MISSING, shells.APP_BRIDGE_TOO_OLD,
	     REASON_BRIDGE_OFFLINE, REASON_BRIDGE_UNAVAILABLE, shells.APP_BRIDGE_NO_STREAMS, "invalid_reply", "busy", "bridge_busy", "bridge_reconciling", "pty_host_unreachable",
	     "deadline_exceeded", "response_backpressure", "host_unavailable", "bridge_timeout", "app_already_running":
		return .Wait
	case "app_not_prepared": return .Prepare
	case "app_run_ended": return .Ended
	case "app_port_in_use", "app_port_unavailable", "app_start_failed", "app_volume_failed", "storage_failed": return .Attempt
	case "app_unknown_process", "invalid_payload", "inputs_invalid", "app_env_conflict", "app_secrets_unavailable", "app_session_mismatch": return .Fatal
	}
	return .Wait // not a bridge's own refusal: an interrupted or unknown answer proves nothing
}

// reconcile_run takes one step of a run.
reconcile_run :: proc(svc: ^Service, owner: domain.User_ID, run_id: domain.App_Run_ID) -> Next {
	context.allocator = context.temp_allocator
	v, err := load(svc, owner, run_id)
	if err.code == .Not_Found do return .Done
	if err.code != .None do return .Later
	if !domain.app_run_is_open(v.run) do return .Done
	if v.run.desired == .Stopped || v.run.status == .Failed do return stop_step(svc, &v)
	switch v.run.status {
	case .Preparing: return prepare_step(svc, &v)
	case .Starting, .Running, .Degraded: return run_step(svc, &v)
	case .Stopping, .Stopped, .Failed:
	}
	return stop_step(svc, &v)
}

// ── Preparing ───────────────────────────────────────────────────────────────

@(private)
prepare_step :: proc(svc: ^Service, v: ^View) -> Next {
	if reason, detail := must_wait(svc, v); reason != "" {
		set_reason(v, reason, detail)
		return keep(svc, v, .Soon)
	}
	target := run_target(v.app, v.run)
	// The newest commit is resolved by this run's own preparation, not by an earlier one's.
	if v.run.commit_sha != "" || v.run.reason == REASON_PREPARING {
		status, err := svc.machine.prepare_status(svc.machine.ctx, target, v.run.commit_sha)
		if err.code != .None {
			// Forget that preparing was asked: a later answer may come from another bridge process.
			set_reason(v, error_reason(err))
			return keep(svc, v, .Later)
		}
		switch status.state {
		case "ready": return prepared(svc, v, &status)
		case "running":
			set_reason(v, REASON_PREPARING)
			return keep(svc, v, .Soon)
		case "failed":
			// A failure from before this run asked says nothing about this run.
			if v.run.reason == REASON_PREPARING {
				if !prepare_waits(status.error) do return fail(svc, v, status.error, status.message)
				set_reason(v, status.error)
				return keep(svc, v, .Later)
			}
		}
	}
	err := svc.machine.prepare(svc.machine.ctx, target, v.run.commit_sha)
	set_reason(v, REASON_PREPARING if err.code == .None else error_reason(err))
	return keep(svc, v, .Soon)
}

// prepare_waits: the grant is in the way. Any other failure (fetch, checkout, build) ends the run.
@(private)
prepare_waits :: proc(code: string) -> bool {
	switch code {
	case "vault_locked", "grant_missing", "grant_mismatch", "grant_unreadable", "grant_changed", "commit_not_published", "busy": return true
	}
	return false
}

// must_wait holds a run back while an older run of its environment is in the way.
@(private)
must_wait :: proc(svc: ^Service, v: ^View) -> (reason, detail: string) {
	mine := package_script(&v.reported, v.run.script) if v.run.script != "" else nil
	for other in v.open {
		if other.run_id == v.run.run_id do break // oldest first: the rest is newer
		switch {
		case v.run.script == "" && other.script == "": return REASON_WAITING_PREVIOUS, ""
		case v.run.script == "":
			if script_stops_app(svc, other) do return REASON_VOLUME_IN_USE, other.script
		case other.script == "" && mine != nil && mine.stops_app: return REASON_VOLUME_IN_USE, ""
		}
	}
	return "", ""
}

@(private)
script_stops_app :: proc(svc: ^Service, run: domain.App_Run) -> bool {
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return true
	defer tx_end(&uow)
	p, known := stored_package(&uow.repos.apps, run.owner_user_id, run.app_id, run.commit_sha)
	script := package_script(&p, run.script)
	return known && script != nil && script.stops_app
}

// prepared checks what was reported and creates the run's processes, once.
@(private)
prepared :: proc(svc: ^Service, v: ^View, status: ^Prepare_Status) -> Next {
	if !domain.app_commit_valid(status.commit) || (v.run.commit_sha != "" && status.commit != v.run.commit_sha) do return keep(svc, v, .Soon)
	text, encoded := package_encode(status.reported)
	if !encoded do return fail(svc, v, "invalid_reply")
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return .Soon
	defer tx_end(&uow)
	repo := &uow.repos.apps
	if v.run.version_id != "" {
		version, err := repo.version_get(repo.ctx, v.run.owner_user_id, v.run.version_id)
		if err.code != .None do return .Later
		if version.manifest_hash != status.manifest_hash {
			tx_end(&uow)
			return fail(svc, v, REASON_MANIFEST_CHANGED)
		}
	}
	if v.run.commit_sha == "" {
		if repo.run_set_commit(repo.ctx, v.run.owner_user_id, v.run.run_id, status.commit, false).code != .None do return .Soon
		v.run.commit_sha = status.commit
	}
	if repo.package_put(repo.ctx, {v.run.app_id, v.run.owner_user_id, status.commit, status.manifest_hash, text, v.now}).code != .None do return .Soon
	v.reported, v.known = status.reported, true

	if reason, detail, err := admit(svc, repo, v); err.code != .None {
		return .Later
	} else if reason != "" {
		v.run.status = .Failed
		set_reason(v, reason, detail)
	} else {
		if len(v.processes) == 0 {
			names := make([dynamic][2]string) // name, role
			if v.run.script != "" do append(&names, [2]string{v.run.script, package_script(&v.reported, v.run.script).role})
			if v.run.script == "" do for p in v.reported.processes do append(&names, [2]string{p.name, p.role})
			for pair in names {
				// The session id is fixed here, so every start of the process names the same session.
				process := domain.App_Process {
					process_id = domain.App_Process_ID(platform.generate_id(svc.ids, "appproc_")), run_id = v.run.run_id, owner_user_id = v.run.owner_user_id,
					name = pair[0], role = pair[1], bridge_id = v.run.bridge_id, session_id = platform.generate_id(svc.ids, "sh_"), status = .Pending,
				}
				if repo.process_create(repo.ctx, process).code != .None do return .Soon
			}
		}
		v.run.status = .Starting
		if v.run.started_at == "" do v.run.started_at = v.now
		set_reason(v, "")
	}
	if repo.run_update(repo.ctx, v.run).code != .None do return .Soon
	if tx_commit(&uow).code != .None do return .Soon
	announce(svc, v.run.owner_user_id, v.run.app_id)
	return .Now
}

// admit decides whether a prepared run may start, and why not.
@(private)
admit :: proc(svc: ^Service, repo: ^iface.App_Repository, v: ^View) -> (reason, detail: string, err: domain.Domain_Error) {
	bindings: []domain.App_Binding
	bindings, err = repo.binding_list(repo.ctx, v.run.owner_user_id, v.run.env_id)
	if err.code != .None do return
	bridge_of :: proc(v: ^View, bindings: []domain.App_Binding, role: string) -> domain.Bridge_ID {
		for b in bindings do if b.role == role do return b.bridge_id
		return v.run.bridge_id
	}
	if v.run.script != "" {
		script := package_script(&v.reported, v.run.script)
		if script == nil do return REASON_UNKNOWN_SCRIPT, v.run.script, {}
		mine := bridge_of(v, bindings, script.role)
		for need in script.needs {
			if p := package_process(&v.reported, need); p != nil && bridge_of(v, bindings, p.role) != mine do return REASON_OTHER_MACHINE, needs_text(script.name, need), {}
		}
		if mine != v.run.bridge_id do return REASON_SEVERAL_MACHINES, script.name, {}
	} else {
		if len(v.reported.processes) == 0 do return "no_processes", "", {}
		for p in v.reported.processes {
			for need in p.needs {
				if other := package_process(&v.reported, need); other != nil && bridge_of(v, bindings, other.role) != bridge_of(v, bindings, p.role) do return REASON_OTHER_MACHINE, needs_text(p.name, need), {}
			}
		}
		for p in v.reported.processes do if bridge_of(v, bindings, p.role) != v.run.bridge_id do return REASON_SEVERAL_MACHINES, p.name, {}
	}
	names: string
	names, err = missing_secrets(repo, v.run, &v.reported)
	if err.code != .None do return
	if names != "" do return REASON_SECRET_MISSING, names, {}
	return admit_volumes(svc, repo, v)
}

@(private)
needs_text :: proc(name, need: string) -> string {
	return fmt.tprintf("%s needs %s, which is bound to another machine", name, need)
}

// ── Starting, running, degraded ─────────────────────────────────────────────

@(private)
run_step :: proc(svc: ^Service, v: ^View) -> Next {
	if !v.known {
		v.run.status = .Preparing
		set_reason(v, "")
		return keep(svc, v, .Now)
	}
	target := run_target(v.app, v.run)
	state, err := svc.machine.state(svc.machine.ctx, target, v.run.run_id, expected_sessions(v))
	if err.code != .None {
		if v.run.status == .Running do v.run.status = .Degraded
		set_reason(v, error_reason(err))
		return keep(svc, v, .Later)
	}
	for &p in v.processes {
		if p.status != .Starting && p.status != .Running do continue
		observe(v, &p, find_session(state, p.session_id))
	}
	if !volumes_used(svc, v, state) do return .Soon
	if v.run.script != "" do return script_step(svc, v)
	for &p in v.processes do if p.status == .Failed do return fail(svc, v, REASON_PROCESS_FAILED, p.name)
	if v.run.status == .Starting {
		for &p in v.processes {
			if p.status == .Starting && p.started_at != "" && seconds_since(v, p.started_at) >= HEALTH_TIMEOUT_SECONDS do return fail(svc, v, REASON_HEALTH_TIMEOUT, p.name)
		}
	}
	if !save(svc, v) do return .Soon // what was seen is stored before anything is sent
	sync_registry(svc, v, state)

	blocked, blocked_detail := "", ""
	for &p in v.processes {
		if p.status == .Pending || (p.status == .Starting && p.started_at == "") {
			if !needs_ready(v, package_process(&v.reported, p.name)) do continue
			result, detail := start_process(svc, v, &p)
			if v.run.status == .Failed || v.run.status == .Preparing do return keep(svc, v, .Now)
			if result != "" && blocked == "" do blocked, blocked_detail = result, detail
		}
	}
	return settle(svc, v, state.grant, blocked, blocked_detail)
}

@(private)
expected_sessions :: proc(v: ^View) -> []shells.App_Session_State {
	list := make([dynamic]shells.App_Session_State)
	for p in v.processes {
		if p.generation == 0 || p.status == .Stopped || p.status == .Failed do continue
		append(&list, shells.App_Session_State{session_id = p.session_id, process = p.name, run_seq = p.generation - 1})
	}
	return list[:]
}

@(private)
find_session :: proc(state: shells.App_Run_State, session_id: string) -> (found: Maybe(shells.App_Session_State)) {
	for s in state.sessions do if s.session_id == session_id do return s
	return nil
}

// observe applies what the bridge runs to a process whose start was sent.
@(private)
observe :: proc(v: ^View, p: ^domain.App_Process, reported: Maybe(shells.App_Session_State)) {
	seen, found := reported.?
	if !found || seen.run_seq < p.generation - 1 {
		// An unconfirmed start may not have arrived; it is sent again as the same generation.
		if p.started_at != "" do ended(v, p, nil)
		return
	}
	if !seen.live {
		if p.started_at == "" do p.started_at = v.now
		code: Maybe(int)
		if seen.exit_code_set && !seen.killed do code = seen.exit_code
		ended(v, p, code)
		return
	}
	if p.started_at == "" do p.started_at = v.now
	if seen.healthy {
		p.status, p.unhealthy_since = .Running, ""
		return
	}
	restarts := false
	if process := package_process(&v.reported, p.name); process != nil do restarts = process.restart != "never"
	if p.status == .Running {
		if p.unhealthy_since == "" do p.unhealthy_since = v.now
		if restarts && seconds_since(v, p.unhealthy_since) >= UNHEALTHY_SECONDS do again(v, p)
	} else if v.run.status != .Starting && seconds_since(v, p.started_at) >= HEALTH_TIMEOUT_SECONDS {
		if restarts do again(v, p)
		else do p.status = .Failed
	}
}

// again marks a live process for a restart: a higher generation replaces it on the bridge.
@(private)
again :: proc(v: ^View, p: ^domain.App_Process) {
	p.status, p.finished_at, p.exit_code, p.unhealthy_since = .Pending, v.now, nil, ""
}

// ended applies the end of a process and its restart policy. An unknown code counts as a failure.
@(private)
ended :: proc(v: ^View, p: ^domain.App_Process, code: Maybe(int)) {
	p.finished_at, p.exit_code, p.unhealthy_since = v.now, code, ""
	clean := code != nil && code.? == 0
	policy := "never"
	if process := package_process(&v.reported, p.name); process != nil do policy = process.restart
	switch {
	case policy == "always", policy != "never" && !clean: p.status = .Pending
	case clean: p.status = .Stopped
	case: p.status = .Failed
	}
}

@(private)
needs_ready :: proc(v: ^View, process: ^Package_Process) -> bool {
	if process == nil do return true // the start says so
	for need in process.needs {
		ready := false
		for p in v.processes {
			if p.name != need do continue
			ready = (p.status == .Running && p.unhealthy_since == "") || (p.status == .Stopped && p.exit_code == 0)
		}
		if !ready do return false
	}
	return true
}

// start_process sends the first start of a process, a restart, or the same start again. It returns
// why the process waits, or "", and the process or secret it is about. The run may become Failed or Preparing.
@(private)
start_process :: proc(svc: ^Service, v: ^View, p: ^domain.App_Process, app_run: domain.App_Run_ID = "") -> (blocked, detail: string) {
	detail = p.name
	if p.status == .Pending {
		if p.generation > 0 {
			lived := 0
			if p.started_at != "" && p.finished_at != "" do lived = seconds_since(v, p.started_at) - seconds_since(v, p.finished_at)
			if lived >= RESTART_STABLE_SECONDS do p.restart_count = 0
			if p.restart_count >= RESTART_MAX {
				v.run.status = .Failed
				set_reason(v, REASON_RESTART_BUDGET, p.name)
				return "", ""
			}
			if seconds_since(v, p.finished_at) < 1 << uint(p.restart_count) do return REASON_RESTARTING, detail
			p.restart_count += 1
		}
		p.generation += 1
		p.status, p.started_at, p.finished_at, p.exit_code, p.unhealthy_since = .Starting, "", "", nil, ""
		if !save(svc, v) do return REASON_BRIDGE_UNAVAILABLE, detail // not sent: the stored generation is the old one
	}
	data, held, held_by, collected := start_data(svc, v, p.name)
	switch {
	case !collected: return REASON_BRIDGE_UNAVAILABLE, detail
	case held == REASON_SECRETS_TOO_LARGE:
		v.run.status = .Failed
		set_reason(v, held, held_by)
		return "", ""
	case held != "": return held, held_by
	}
	err := svc.machine.start(svc.machine.ctx, {
		target = run_target(v.app, v.run), run_id = v.run.run_id, session_id = p.session_id, run_seq = p.generation - 1, process = p.name,
		commit_sha = v.run.commit_sha, app_run_id = app_run, inputs_json = v.run.inputs_json if v.run.script != "" else "",
		secrets = data.secrets, volumes = data.volumes, remote_needs = remote_needs(v, p),
	})
	if err.code == .None {
		p.started_at = v.now
		return "", ""
	}
	code := error_reason(err)
	switch refusal(code) {
	case .Wait:
		switch code {
		case REASON_SECRET_LOCKED, REASON_SECRET_UNREADABLE, REASON_VOLUME_MISSING: detail = err.message // it names which
		}
		return code, detail
	case .Prepare:
		v.run.status = .Preparing
		set_reason(v, "grant_changed")
	case .Fatal:
		v.run.status = .Failed
		set_reason(v, code, p.name)
	case .Attempt, .Ended:
		if v.run.script != "" {
			v.run.status = .Failed
			set_reason(v, REASON_LOST if refusal(code) == .Ended else code, p.name)
			return "", ""
		}
		p.started_at = v.now
		ended(v, p, nil)
		if p.status == .Failed {
			v.run.status = .Failed
			set_reason(v, code, p.name)
		}
		return code, detail
	}
	return "", ""
}

// settle derives the run's status from its processes.
@(private)
settle :: proc(svc: ^Service, v: ^View, grant, blocked, blocked_detail: string) -> Next {
	all_ended, all_good := true, true
	reason, detail := blocked, blocked_detail
	for p in v.processes {
		if p.status != .Stopped do all_ended = false
		good := p.status == .Stopped || (p.status == .Running && p.unhealthy_since == "")
		if good do continue
		all_good = false
		if reason == "" && v.run.status != .Starting {
			reason, detail = REASON_UNHEALTHY if p.unhealthy_since != "" else REASON_RESTARTING, p.name
		}
	}
	if all_ended do return finish(svc, v)
	if all_good {
		v.run.status = .Running
		set_reason(v, grant) // a running app whose next start would be refused says why
		return keep(svc, v, .Later)
	}
	if v.run.status != .Starting do v.run.status = .Degraded
	set_reason(v, reason, detail)
	return keep(svc, v, .Soon)
}

// remote_needs are the needs of a process that run on another machine. Its bridge gives it a
// loopback listener for each instead of the service's own port (docs/app-runs.md).
@(private)
remote_needs :: proc(v: ^View, p: ^domain.App_Process) -> []contracts.App_Remote_Need_Wire {
	process := package_process(&v.reported, p.name)
	if process == nil do return nil
	list := make([dynamic]contracts.App_Remote_Need_Wire)
	for need in process.needs {
		service := package_process(&v.reported, need)
		if service == nil || service.port == "" do continue
		for other in v.processes do if other.name == need && other.bridge_id != p.bridge_id do append(&list, contracts.App_Remote_Need_Wire{need, service.port})
	}
	return list[:]
}

// sync_registry records what the bridge reported after its health checks: the endpoint of a process
// that runs healthy is ready, every other one is gone. Each bridge of the run gets the snapshot when
// it changed, or when the run's bridge holds an older one. Nothing here holds up the run.
@(private)
sync_registry :: proc(svc: ^Service, v: ^View, state: shells.App_Run_State) {
	if v.run.script != "" do return // a script offers no service
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return
	defer tx_end(&uow)
	repo := &uow.repos.apps
	before, revision_err := repo.registry_revision(repo.ctx, v.run.owner_user_id, v.run.run_id)
	if revision_err.code != .None do return
	stored, list_err := repo.endpoint_list(repo.ctx, v.run.owner_user_id, v.run.run_id)
	if list_err.code != .None do return
	next: for p in v.processes {
		seen, found := find_session(state, p.session_id).?
		process := package_process(&v.reported, p.name)
		ready := found && process != nil && p.status == .Running && p.unhealthy_since == "" && seen.port > 0 && process.port != ""
		if ready {
			protocol, known := domain.app_enum_parse(domain.APP_ENDPOINT_PROTOCOL_NAMES, process.port)
			if !known do continue
			for e in stored do if e.process_id == p.process_id && e.state == .Ready && e.port == seen.port && e.generation == i64(p.generation) do continue next
			_ = repo.endpoint_put(repo.ctx, {p.process_id, p.run_id, p.owner_user_id, p.name, p.bridge_id, protocol, seen.port, i64(p.generation), v.now, .Ready})
			continue
		}
		for e in stored {
			if e.process_id != p.process_id || (e.state == .Gone && e.generation >= i64(p.generation)) do continue
			_ = repo.endpoint_gone(repo.ctx, p.owner_user_id, p.run_id, p.process_id, max(e.generation, i64(p.generation)), v.now)
		}
	}
	revision, _ := repo.registry_revision(repo.ctx, v.run.owner_user_id, v.run.run_id)
	endpoints, _ := repo.endpoint_list(repo.ctx, v.run.owner_user_id, v.run.run_id)
	if tx_commit(&uow).code != .None do return
	if revision == before && state.registry_revision >= revision do return
	push_registry(svc, v, revision, endpoints)
}

// push_registry sends the run's snapshot to each bridge the run has a process on, and to no other.
@(private)
push_registry :: proc(svc: ^Service, v: ^View, revision: i64, endpoints: []domain.App_Endpoint) {
	if svc.machine.registry == nil do return
	services := make([]contracts.App_Registry_Entry_Wire, len(endpoints))
	for e, i in endpoints {
		services[i] = {e.service, string(e.bridge_id), domain.APP_ENDPOINT_PROTOCOL_NAMES[e.protocol], domain.APP_ENDPOINT_STATE_NAMES[e.state], e.generation}
	}
	snapshot := contracts.App_Registry_Wire{run_id = string(v.run.run_id), revision = revision, services = services}
	bridges := make([dynamic]domain.Bridge_ID)
	append(&bridges, v.run.bridge_id)
	each: for p in v.processes {
		for b in bridges do if b == p.bridge_id do continue each
		append(&bridges, p.bridge_id)
	}
	for bridge in bridges {
		target := run_target(v.app, v.run)
		target.bridge_id = bridge
		_, _ = svc.machine.registry(svc.machine.ctx, target, snapshot) // a lost one is sent again when the bridge reports an older revision
	}
}

// ── Scripts ─────────────────────────────────────────────────────────────────

@(private)
script_step :: proc(svc: ^Service, v: ^View) -> Next {
	script := package_script(&v.reported, v.run.script)
	if script == nil || len(v.processes) != 1 do return fail(svc, v, REASON_UNKNOWN_SCRIPT, v.run.script)
	p := &v.processes[0]
	elapsed := seconds_since(v, p.started_at) if p.started_at != "" else 0
	timed_out := script.timeout_seconds > 0 && elapsed >= script.timeout_seconds
	switch p.status {
	case .Stopped, .Failed, .Stopping:
		v.run.exit_code = p.exit_code
		code, has_code := p.exit_code.?
		switch {
		case has_code && code == 0: return finish(svc, v)
		case has_code: return fail(svc, v, REASON_EXIT_CODE, fmt.tprintf("%d", code))
		case timed_out: return fail(svc, v, REASON_TIMEOUT)
		}
		return fail(svc, v, REASON_LOST)
	case .Running, .Starting:
		if p.started_at != "" {
			if script.timeout_seconds > 0 && elapsed >= script.timeout_seconds + TIMEOUT_GRACE_SECONDS do return fail(svc, v, REASON_TIMEOUT)
			v.run.status = .Running
			set_reason(v, "")
			return keep(svc, v, .Soon)
		}
	case .Pending:
	}

	app_run: domain.App_Run_ID
	if len(script.needs) > 0 {
		live := live_app_run(v.open)
		if live == nil do return fail(svc, v, REASON_NEEDS_APP, script.needs[0])
		if live.bridge_id != v.run.bridge_id do return fail(svc, v, REASON_OTHER_MACHINE, needs_text(script.name, script.needs[0]))
		app_run = live.run_id
	}
	blocked, blocked_detail := start_process(svc, v, p, app_run)
	if v.run.status == .Failed || v.run.status == .Preparing do return keep(svc, v, .Now)
	if blocked == REASON_INPUTS_MISSING && seconds_since(v, v.run.created_at) >= INPUTS_WAIT_SECONDS do return fail(svc, v, REASON_INPUTS_MISSING)
	if blocked == "" do v.run.status = .Running
	set_reason(v, blocked, blocked_detail if blocked != "" else "")
	return keep(svc, v, .Soon)
}

// ── Stopping ────────────────────────────────────────────────────────────────

@(private)
stop_step :: proc(svc: ^Service, v: ^View) -> Next {
	failed := v.run.status == .Failed && v.run.desired == .Running
	if !failed do v.run.status = .Stopping
	expected := expected_sessions(v)
	if len(expected) == 0 do return finish(svc, v)
	target := run_target(v.app, v.run)
	state, err := svc.machine.state(svc.machine.ctx, target, v.run.run_id, expected)
	if err.code != .None && error_reason(err) != shells.APP_BRIDGE_MISSING {
		if !failed do set_reason(v, error_reason(err))
		return keep(svc, v, .Later)
	}
	// A bridge that was removed runs nothing for this Hub any more.
	gone := err.code != .None
	for &p in v.processes {
		if p.status == .Stopped || p.status == .Failed do continue
		seen, found := find_session(state, p.session_id).?
		live := found && seen.live
		// A start that was never confirmed may still arrive, so it is stopped once before it counts as
		// gone; the bridge keeps that stop and applies it to the late start.
		if p.generation > 0 && !gone && (live || (p.started_at == "" && p.status != .Stopping)) {
			stopped := svc.machine.stop(svc.machine.ctx, target, p.session_id, max(p.generation - 1, seen.run_seq))
			if stopped.code == .None do p.status = .Stopping
			continue
		}
		p.status = .Stopped
		if p.finished_at == "" do p.finished_at = v.now
		if found && seen.exit_code_set && !seen.killed do p.exit_code = seen.exit_code
		if v.run.script != "" && v.run.exit_code == nil do v.run.exit_code = p.exit_code
	}
	if !volumes_used(svc, v, state) do return keep(svc, v, .Soon)
	if save(svc, v) do sync_registry(svc, v, state) // what stops is gone
	if !failed do set_reason(v, "")
	for p in v.processes do if p.status != .Stopped && p.status != .Failed do return keep(svc, v, .Soon)
	return finish(svc, v)
}

// finish closes a run: nothing of it is left.
@(private)
finish :: proc(svc: ^Service, v: ^View) -> Next {
	if v.run.status != .Failed || v.run.desired == .Stopped do v.run.status = .Stopped
	if v.run.status == .Stopped do set_reason(v, "")
	for &p in v.processes do if p.status != .Failed do p.status = .Stopped
	v.run.finished_at = v.now
	if !save(svc, v) do return .Soon
	sync_registry(svc, v, {}) // nothing of it is ready any more
	return .Done
}
