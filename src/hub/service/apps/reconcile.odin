package apps

import "core:fmt"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import shells "odin_test:hub/service/shell_session"
import budget "odin_test:lib/budget"

// The reconciler: one step of one run at a time. A step reads what is wanted and what the bridge runs
// now, then sends at most what is missing. Nothing depends on an answer arriving: a start is stored as
// a new generation before it is sent, and sending the same generation again never starts twice. So a
// lost reply, a crashed bridge or a restarted Hub all end in the next step.
//
// Stored state changes only here; entries change only what is wanted (desired).

HEALTH_TIMEOUT_SECONDS :: 120 // from start to the first healthy check
UNHEALTHY_SECONDS :: 60 // a running process that stays unhealthy is restarted
RESTART_MAX :: 5 // restarts the bridge took; a refusal that started nothing spends none
RESTART_STABLE_SECONDS :: 600 // after this long a process has its whole budget again
RESTART_SLOW_SECONDS :: 600 // a `restart: always` process whose budget is spent is tried this often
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
	// The bridge's own hosting was in the way (REQ-HP-7): spawn_collision, pty_host_unreachable, bridge_reconciling.
	if contracts.bridge_infra_refusal(code) do return .Wait
	switch code {
	case "vault_locked", "grant_missing", "grant_mismatch", "grant_unreadable", "grant_changed", "commit_not_published",
	     REASON_VOLUME_IN_USE, REASON_VOLUME_MISSING, REASON_SECRET_LOCKED, REASON_SECRET_UNREADABLE, REASON_INPUTS_MISSING, "app_service_not_running", shells.APP_BRIDGE_MISSING, shells.APP_BRIDGE_TOO_OLD,
	     REASON_BRIDGE_OFFLINE, REASON_BRIDGE_UNAVAILABLE, shells.APP_BRIDGE_NO_STREAMS, "invalid_reply", "busy", "bridge_busy",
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
	old_db_owner := budget.db_owner_push(string(owner))
	defer budget.db_owner_restore(old_db_owner)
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
	// A run on several machines names its own bridge in what it waits for, as it names the others.
	mine := own_machine_detail(svc, v)
	// The newest commit is resolved by this run's own preparation, not by an earlier one's.
	if v.run.commit_sha != "" || v.run.reason == REASON_PREPARING {
		status, err := svc.machine.prepare_status(svc.machine.ctx, target, v.run.commit_sha)
		if err.code != .None {
			// Forget that preparing was asked: a later answer may come from another bridge process.
			set_reason(v, error_reason(err), mine)
			return keep(svc, v, .Later)
		}
		switch status.state {
		case "ready": return prepared(svc, v, &status)
		case "running":
			set_reason(v, REASON_PREPARING, mine)
			return keep(svc, v, .Soon)
		case "failed":
			// A failure from before this run asked says nothing about this run. A reason naming another
			// machine is about that machine (prepare_elsewhere).
			if v.run.reason == REASON_PREPARING && v.run.reason_detail == mine {
				if !prepare_waits(status.error) do return fail(svc, v, status.error, status.message)
				set_reason(v, status.error, mine)
				return keep(svc, v, .Later)
			}
		}
	}
	err := svc.machine.prepare(svc.machine.ctx, target, v.run.commit_sha)
	set_reason(v, REASON_PREPARING if err.code == .None else error_reason(err), mine)
	return keep(svc, v, .Soon)
}

// own_machine_detail is the run's own bridge when the run is, or is bound to be, on several machines,
// and "" otherwise (one machine, as in 1a).
@(private)
own_machine_detail :: proc(svc: ^Service, v: ^View) -> string {
	if len(run_machines(v)) > 1 do return string(v.run.bridge_id)
	if len(v.processes) > 0 || v.run.script != "" do return ""
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return ""
	defer tx_end(&uow)
	bindings, err := uow.repos.apps.binding_list(uow.repos.apps.ctx, v.run.owner_user_id, v.run.env_id)
	if err.code != .None do return ""
	if v.known do return string(v.run.bridge_id) if len(planned_machines(v, bindings)) > 1 else ""
	for b in bindings do if b.bridge_id != v.run.bridge_id do return string(v.run.bridge_id)
	return ""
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

// prepared checks what was reported, has every other machine of the run prepare the same commit, and
// creates the run's processes, once.
@(private)
prepared :: proc(svc: ^Service, v: ^View, status: ^Prepare_Status) -> Next {
	if !domain.app_commit_valid(status.commit) || (v.run.commit_sha != "" && status.commit != v.run.commit_sha) do return keep(svc, v, .Soon)
	text, encoded := package_encode(status.reported)
	if !encoded do return fail(svc, v, "invalid_reply")
	bindings: []domain.App_Binding
	{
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
			v.stored_run.commit_sha = status.commit
		}
		// While other machines prepare this is asked at every step: a steady run writes nothing.
		if row, row_err := repo.package_get(repo.ctx, v.run.owner_user_id, v.run.app_id, status.commit); row_err.code != .None || row.package_json != text || row.manifest_hash != status.manifest_hash {
			if repo.package_put(repo.ctx, {v.run.app_id, v.run.owner_user_id, status.commit, status.manifest_hash, text, v.now}).code != .None do return .Soon
		}
		list, list_err := repo.binding_list(repo.ctx, v.run.owner_user_id, v.run.env_id)
		if list_err.code != .None do return .Later
		bindings = list
		if tx_commit(&uow).code != .None do return .Soon
	}
	v.reported, v.known = status.reported, true

	// No unit of work is open while the other machines are asked.
	if machines := planned_machines(v, bindings); len(machines) > 1 {
		reason, detail, failed := prepare_elsewhere(svc, v, machines, status.manifest_hash)
		if failed do return fail(svc, v, reason, detail)
		if reason != "" {
			set_reason(v, reason, detail)
			return keep(svc, v, .Soon)
		}
	}

	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return .Soon
	defer tx_end(&uow)
	repo := &uow.repos.apps
	if reason, detail, err := admit(svc, repo, v, bindings); err.code != .None {
		return .Later
	} else if reason != "" {
		v.run.status = .Failed
		set_reason(v, reason, detail)
	} else {
		if len(v.processes) == 0 {
			// name, role, bridge
			names := make([dynamic][3]string)
			if v.run.script != "" do append(&names, [3]string{v.run.script, package_script(&v.reported, v.run.script).role, string(v.run.bridge_id)})
			if v.run.script == "" do for p in v.reported.processes do append(&names, [3]string{p.name, p.role, string(placed(v, bindings, p.name, p.role))})
			for entry in names {
				// The session id is fixed here, so every start of the process names the same session.
				process := domain.App_Process {
					process_id = domain.App_Process_ID(platform.generate_id(svc.ids, "appproc_")), run_id = v.run.run_id, owner_user_id = v.run.owner_user_id,
					name = entry[0], role = entry[1], bridge_id = domain.Bridge_ID(entry[2]), session_id = platform.generate_id(svc.ids, "sh_"), status = .Pending,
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

// prepare_elsewhere has each other machine of a run prepare the run's commit, one machine at a time, after
// the run's own bridge resolved it. Every machine must also reach services on the others (app_streams_v1).
// It returns why the run waits, naming the machine, or a failure of the run.
@(private)
prepare_elsewhere :: proc(svc: ^Service, v: ^View, machines: []domain.Bridge_ID, manifest_hash: string) -> (reason, detail: string, failed: bool) {
	if svc.machine.streams != nil {
		for bridge in machines {
			if err := svc.machine.streams(svc.machine.ctx, machine_target(v, bridge)); err.code != .None do return error_reason(err), string(bridge), false
		}
	}
	for bridge in machines[1:] {
		target := machine_target(v, bridge)
		status, err := svc.machine.prepare_status(svc.machine.ctx, target, v.run.commit_sha)
		if err.code != .None do return error_reason(err), string(bridge), false
		// This run asked this machine already, and nothing else since.
		asked := v.run.reason_detail == string(bridge) && (v.run.reason == REASON_PREPARING || v.run.reason == REASON_COMMIT_DIFFERS || prepare_waits(v.run.reason))
		switch status.state {
		case "ready":
			// The same commit everywhere, with the same manifest, or nothing starts.
			if status.commit != v.run.commit_sha || status.manifest_hash != manifest_hash do return REASON_COMMIT_DIFFERS, string(bridge), false
			continue
		case "running": return REASON_PREPARING, string(bridge), false
		case "failed":
			if asked {
				wait: string
				switch {
				// That machine's checkout does not have the commit (yet): it may be pushed or fetched there.
				case status.error == "ref_not_found": wait = REASON_COMMIT_DIFFERS
				case prepare_waits(status.error): wait = status.error
				case: return status.error, fmt.tprintf("%s: %s", bridge, status.message), true
				}
				// Asked again, and the reason stays until the answer changes.
				_ = svc.machine.prepare(svc.machine.ctx, target, v.run.commit_sha)
				return wait, string(bridge), false
			}
		}
		if err = svc.machine.prepare(svc.machine.ctx, target, v.run.commit_sha); err.code != .None do return error_reason(err), string(bridge), false
		return REASON_PREPARING, string(bridge), false
	}
	return "", "", false
}

// admit decides whether a prepared run may start, and why not.
@(private)
admit :: proc(svc: ^Service, repo: ^iface.App_Repository, v: ^View, bindings: []domain.App_Binding) -> (reason, detail: string, err: domain.Domain_Error) {
	if v.run.script != "" {
		if package_script(&v.reported, v.run.script) == nil do return REASON_UNKNOWN_SCRIPT, v.run.script, {}
	} else if len(v.reported.processes) == 0 do return "no_processes", "", {}
	names: string
	names, err = missing_secrets(repo, v.run, &v.reported)
	if err.code != .None do return
	if names != "" do return REASON_SECRET_MISSING, names, {}
	return admit_volumes(svc, repo, v, bindings)
}

// ── Machines ────────────────────────────────────────────────────────────────

// A run may span machines (docs/app-runs.md, "Several machines"): each process runs on the bridge its role
// is bound to, and a role without a binding on the run's own bridge. A script runs on the run's own bridge.

// machine_target is the run's target on one of its machines.
@(private)
machine_target :: proc(v: ^View, bridge: domain.Bridge_ID) -> shells.App_Target {
	target := run_target(v.app, v.run)
	target.bridge_id = bridge
	return target
}

@(private)
add_machine :: proc(list: ^[dynamic]domain.Bridge_ID, bridge: domain.Bridge_ID) {
	for b in list do if b == bridge do return
	append(list, bridge)
}

// run_machines: the run's own bridge first, then each other bridge a process of it is placed on.
@(private)
run_machines :: proc(v: ^View) -> []domain.Bridge_ID {
	list := make([dynamic]domain.Bridge_ID)
	append(&list, v.run.bridge_id)
	for p in v.processes do add_machine(&list, p.bridge_id)
	return list[:]
}

// planned_machines is run_machines before the processes exist.
@(private)
planned_machines :: proc(v: ^View, bindings: []domain.App_Binding) -> []domain.Bridge_ID {
	list := make([dynamic]domain.Bridge_ID)
	append(&list, v.run.bridge_id)
	for p in v.processes do add_machine(&list, p.bridge_id)
	if v.run.script == "" do for p in v.reported.processes do add_machine(&list, placed(v, bindings, p.name, p.role))
	return list[:]
}

// placed is the bridge a process of the package runs on: where it was placed, else where its role is bound.
@(private)
placed :: proc(v: ^View, bindings: []domain.App_Binding, name, role: string) -> domain.Bridge_ID {
	if v.run.script != "" do return v.run.bridge_id
	for p in v.processes do if p.name == name do return p.bridge_id
	for b in bindings do if b.role == role do return b.bridge_id
	return v.run.bridge_id
}

@(private)
Away :: struct {
	bridge: domain.Bridge_ID,
	reason: string,
}

// Seen is what the machines of a run report in one step.
@(private)
Seen :: struct {
	state:        shells.App_Run_State, // the sessions of every machine that answered
	machines:     []domain.Bridge_ID,
	away:         [dynamic]Away, // machines that did not answer, and why
	held:         map[domain.Bridge_ID]i64, // the registry revision each machine that answered holds
	grant:        string, // the first machine's reason a start would be refused now
	grant_bridge: domain.Bridge_ID,
}

// look_machines asks every machine of the run what is alive, each about its own processes.
@(private)
look_machines :: proc(svc: ^Service, v: ^View) -> (seen: Seen) {
	seen.machines = run_machines(v)
	seen.away = make([dynamic]Away)
	seen.held = make(map[domain.Bridge_ID]i64)
	sessions := make([dynamic]shells.App_Session_State)
	for bridge in seen.machines {
		state, err := svc.machine.state(svc.machine.ctx, machine_target(v, bridge), v.run.run_id, expected_sessions(v, bridge))
		if err.code != .None {
			append(&seen.away, Away{bridge, error_reason(err)})
			continue
		}
		append(&sessions, ..state.sessions)
		seen.held[bridge] = state.registry_revision
		if seen.grant == "" && state.grant != "" do seen.grant, seen.grant_bridge = state.grant, bridge
	}
	seen.state = {ok = true, sessions = sessions[:]}
	return
}

// away_reason is why a machine of the run did not answer, or "".
@(private)
away_reason :: proc(seen: ^Seen, bridge: domain.Bridge_ID) -> string {
	for a in seen.away do if a.bridge == bridge do return a.reason
	return ""
}

// machine_detail names a machine in a reason, for a run on several machines. A run on one machine says
// nothing more, as in 1a.
@(private)
machine_detail :: proc(seen: ^Seen, bridge: domain.Bridge_ID) -> string {
	return string(bridge) if len(seen.machines) > 1 else ""
}

// ── Starting, running, degraded ─────────────────────────────────────────────

@(private)
run_step :: proc(svc: ^Service, v: ^View) -> Next {
	if !v.known {
		v.run.status = .Preparing
		set_reason(v, "")
		return keep(svc, v, .Now)
	}
	seen := look_machines(svc, v)
	if len(seen.away) == len(seen.machines) {
		// No machine answered: nothing is known, and only the reason changes. It names no machine (the
		// gateway reads that as "the machines are away"; endpoints of a single machine away turn gone instead).
		if v.run.status == .Running do v.run.status = .Degraded
		set_reason(v, seen.away[0].reason)
		return keep(svc, v, .Later)
	}
	// A machine that is away keeps its processes as they were last seen; the others go on.
	state := seen.state
	for &p in v.processes {
		if p.status != .Starting && p.status != .Running do continue
		if away_reason(&seen, p.bridge_id) != "" do continue
		observe(v, &p, find_session(state, p.session_id))
	}
	if !volumes_used(svc, v, state) do return .Soon
	if v.run.script != "" do return script_step(svc, v, &seen)
	for &p in v.processes do if p.status == .Failed do return fail(svc, v, REASON_PROCESS_FAILED, p.name)
	if v.run.status == .Starting {
		for &p in v.processes {
			if away_reason(&seen, p.bridge_id) != "" do continue
			if p.status == .Starting && p.started_at != "" && seconds_since(v, p.started_at) >= HEALTH_TIMEOUT_SECONDS do return fail(svc, v, REASON_HEALTH_TIMEOUT, p.name)
		}
	}
	if !save(svc, v) do return .Soon // what was seen is stored before anything is sent
	sync_registry(svc, v, &seen)

	blocked, blocked_detail := "", ""
	for &p in v.processes {
		if p.status == .Pending || (p.status == .Starting && p.started_at == "") {
			if !needs_ready(v, package_process(&v.reported, p.name)) do continue
			if away := away_reason(&seen, p.bridge_id); away != "" {
				// It starts once its machine is back; nothing is spent meanwhile.
				if blocked == "" do blocked, blocked_detail = away, string(p.bridge_id)
				continue
			}
			result, detail := start_process(svc, v, &p, multi = len(seen.machines) > 1)
			if v.run.status == .Failed || v.run.status == .Preparing do return keep(svc, v, .Now)
			if result != "" && blocked == "" do blocked, blocked_detail = result, detail
		}
	}
	away, away_detail := "", ""
	if len(seen.away) > 0 do away, away_detail = seen.away[0].reason, string(seen.away[0].bridge)
	return settle(svc, v, seen.grant, machine_detail(&seen, seen.grant_bridge), blocked, blocked_detail, away, away_detail)
}

// expected_sessions are the sessions of a run that a machine should know of.
@(private)
expected_sessions :: proc(v: ^View, bridge: domain.Bridge_ID) -> []shells.App_Session_State {
	list := make([dynamic]shells.App_Session_State)
	for p in v.processes {
		if p.bridge_id != bridge || p.generation == 0 || p.status == .Stopped || p.status == .Failed do continue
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
		started(v, p)
		code: Maybe(int)
		if seen.exit_code_set && !seen.killed do code = seen.exit_code
		ended(v, p, code)
		return
	}
	started(v, p)
	if seen.healthy {
		p.status, p.unhealthy_since = .Running, ""
		return
	}
	restarts := restart_policy(v, p.name) != "never"
	if p.status == .Running {
		if p.unhealthy_since == "" do p.unhealthy_since = v.now
		if restarts && seconds_since(v, p.unhealthy_since) >= UNHEALTHY_SECONDS do again(v, p)
	} else if v.run.status != .Starting && seconds_since(v, p.started_at) >= HEALTH_TIMEOUT_SECONDS {
		if restarts do again(v, p)
		else do p.status = .Failed
	}
}

// started records that the bridge took the process's current start: it runs, or it ran and ended. Only
// such a start spends the restart budget. A refusal that started nothing (the bridge reconciling, its
// pty-host unreachable, a spawn collision, a locked vault) leaves started_at empty, spends nothing, and the
// same generation is sent again.
@(private)
started :: proc(v: ^View, p: ^domain.App_Process) {
	if p.started_at != "" do return
	p.started_at = v.now
	if p.generation > 1 do p.restart_count += 1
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
	policy := restart_policy(v, p.name)
	switch {
	case policy == "always", policy != "never" && !clean: p.status = .Pending
	case clean: p.status = .Stopped
	case: p.status = .Failed
	}
}

// restart_policy is a process's restart policy from its package; "never" when it is not known.
@(private)
restart_policy :: proc(v: ^View, name: string) -> string {
	if process := package_process(&v.reported, name); process != nil do return process.restart
	return "never"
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
//
// `multi`: the run is on several machines, so a reason about the machine names it rather than the process.
@(private)
start_process :: proc(svc: ^Service, v: ^View, p: ^domain.App_Process, app_run: domain.App_Run_ID = "", remote: []contracts.App_Remote_Need_Wire = nil, multi := false) -> (blocked, detail: string) {
	detail = p.name
	if p.status == .Pending {
		if p.generation > 0 {
			lived := 0
			if p.started_at != "" && p.finished_at != "" do lived = seconds_since(v, p.started_at) - seconds_since(v, p.finished_at)
			if lived >= RESTART_STABLE_SECONDS do p.restart_count = 0
			waited := seconds_since(v, p.finished_at)
			if p.restart_count >= RESTART_MAX {
				// A service that must always run is not given up on: it is tried again now and then.
				// Anything else that ends this often ends the run.
				if restart_policy(v, p.name) != "always" {
					v.run.status = .Failed
					set_reason(v, REASON_RESTART_BUDGET, p.name)
					return "", ""
				}
				if waited < RESTART_SLOW_SECONDS do return REASON_RESTART_BUDGET, detail
			} else if waited < 1 << uint(p.restart_count) do return REASON_RESTARTING, detail
			// The restart is counted once the bridge takes it (started), not here.
		}
		p.generation += 1
		p.status, p.started_at, p.finished_at, p.exit_code, p.unhealthy_since = .Starting, "", "", nil, ""
		if !save(svc, v) do return REASON_BRIDGE_UNAVAILABLE, detail // not sent: the stored generation is the old one
	}
	data, held, held_by, collected := start_data(svc, v, p.name, p.bridge_id)
	switch {
	case !collected: return REASON_BRIDGE_UNAVAILABLE, detail
	case held == REASON_SECRETS_TOO_LARGE:
		v.run.status = .Failed
		set_reason(v, held, held_by)
		return "", ""
	case held != "": return held, held_by
	}
	err := svc.machine.start(svc.machine.ctx, {
		target = machine_target(v, p.bridge_id), run_id = v.run.run_id, session_id = p.session_id, run_seq = p.generation - 1, process = p.name,
		commit_sha = v.run.commit_sha, app_run_id = app_run, inputs_json = v.run.inputs_json if v.run.script != "" else "",
		secrets = data.secrets, volumes = data.volumes, remote_needs = remote if v.run.script != "" else remote_needs(v, p),
	})
	if err.code == .None {
		started(v, p)
		return "", ""
	}
	code := error_reason(err)
	switch refusal(code) {
	case .Wait:
		switch code {
		case REASON_SECRET_LOCKED, REASON_SECRET_UNREADABLE, REASON_VOLUME_MISSING: detail = err.message // it names which
		case REASON_VOLUME_IN_USE, REASON_INPUTS_MISSING, "app_service_not_running", "app_already_running":
		case: if multi do detail = string(p.bridge_id) // about the machine: its grant, its vault, its link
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
		started(v, p) // an attempt that failed on the bridge counts against the budget
		ended(v, p, nil)
		if p.status == .Failed {
			v.run.status = .Failed
			set_reason(v, code, p.name)
		}
		return code, detail
	}
	return "", ""
}

// settle derives the run's status from its processes. `away` is why a machine of the run did not answer:
// the run is degraded, and the processes elsewhere go on.
@(private)
settle :: proc(svc: ^Service, v: ^View, grant, grant_detail, blocked, blocked_detail, away, away_detail: string) -> Next {
	all_ended, all_good := true, true
	reason, detail := blocked, blocked_detail
	if reason == "" do reason, detail = away, away_detail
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
	if all_good && away == "" {
		v.run.status = .Running
		set_reason(v, grant, grant_detail) // a running app whose next start would be refused says why
		return keep(svc, v, .Later)
	}
	if v.run.status != .Starting do v.run.status = .Degraded
	set_reason(v, reason, detail)
	// A process waiting out its spent budget is not looked at every few seconds.
	return keep(svc, v, .Later if all_good || reason == REASON_RESTART_BUDGET else .Soon)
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

// sync_registry records what the machines reported after their health checks: the endpoint of a process
// that runs healthy is ready, every other one is gone, including those of a machine that is away. Every
// machine of the run gets the snapshot when it changed, and a machine that holds an older one gets it again.
// Nothing here holds up the run.
@(private)
sync_registry :: proc(svc: ^Service, v: ^View, seen: ^Seen) {
	if v.run.script != "" do return // a script offers no service
	state := seen.state
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return
	defer tx_end(&uow)
	repo := &uow.repos.apps
	before, revision_err := repo.registry_revision(repo.ctx, v.run.owner_user_id, v.run.run_id)
	if revision_err.code != .None do return
	stored, list_err := repo.endpoint_list(repo.ctx, v.run.owner_user_id, v.run.run_id)
	if list_err.code != .None do return
	next: for p in v.processes {
		seen_session, found := find_session(state, p.session_id).?
		process := package_process(&v.reported, p.name)
		ready := found && process != nil && p.status == .Running && p.unhealthy_since == "" && seen_session.port > 0 && process.port != ""
		if ready {
			protocol, known := domain.app_enum_parse(domain.APP_ENDPOINT_PROTOCOL_NAMES, process.port)
			if !known do continue
			for e in stored do if e.process_id == p.process_id && e.state == .Ready && e.port == seen_session.port && e.generation == i64(p.generation) do continue next
			_ = repo.endpoint_put(repo.ctx, {p.process_id, p.run_id, p.owner_user_id, p.name, p.bridge_id, protocol, seen_session.port, i64(p.generation), v.now, .Ready})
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
	changed := revision != before
	bridges := make([dynamic]domain.Bridge_ID)
	for bridge in seen.machines {
		if away_reason(seen, bridge) != "" do continue // it is asked again once it is back
		if changed || seen.held[bridge] < revision do append(&bridges, bridge)
	}
	if changed do for bridge in script_bridges(v) do add_machine(&bridges, bridge)
	push_registry(svc, v, v.run.run_id, revision, endpoints, bridges[:])
}

// script_bridges are the machines of the environment's open scripts that need a service of this run
// on another machine: they reach it through this run's registry.
@(private)
script_bridges :: proc(v: ^View) -> []domain.Bridge_ID {
	list := make([dynamic]domain.Bridge_ID)
	for other in v.open {
		if other.script == "" || other.desired != .Running || other.status == .Failed || other.commit_sha != v.run.commit_sha do continue
		script := package_script(&v.reported, other.script)
		if script == nil do continue
		for need in script.needs {
			for p in v.processes do if p.name == need && p.bridge_id != other.bridge_id do add_machine(&list, other.bridge_id)
		}
	}
	return list[:]
}

// push_registry sends a run's snapshot to the given bridges, each of which runs a process of it or a
// script that needs one of its services.
@(private)
push_registry :: proc(svc: ^Service, v: ^View, run_id: domain.App_Run_ID, revision: i64, endpoints: []domain.App_Endpoint, bridges: []domain.Bridge_ID) {
	if svc.machine.registry == nil || len(bridges) == 0 do return
	services := make([]contracts.App_Registry_Entry_Wire, len(endpoints))
	for e, i in endpoints {
		services[i] = {e.service, string(e.bridge_id), domain.APP_ENDPOINT_PROTOCOL_NAMES[e.protocol], domain.APP_ENDPOINT_STATE_NAMES[e.state], e.generation}
	}
	snapshot := contracts.App_Registry_Wire{run_id = string(run_id), revision = revision, services = services}
	for bridge in bridges {
		_, _ = svc.machine.registry(svc.machine.ctx, machine_target(v, bridge), snapshot) // a lost one is sent again when the bridge reports an older revision
	}
}

// ── Scripts ─────────────────────────────────────────────────────────────────

@(private)
script_step :: proc(svc: ^Service, v: ^View, seen: ^Seen) -> Next {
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
			// It keeps following the registry of the app run whose services it reaches.
			if live := live_app_run(v.open); live != nil && len(script.needs) > 0 do _, _ = script_remote(svc, v, seen, live^, script)
			if script.timeout_seconds > 0 && elapsed >= script.timeout_seconds + TIMEOUT_GRACE_SECONDS do return fail(svc, v, REASON_TIMEOUT)
			v.run.status = .Running
			set_reason(v, "")
			return keep(svc, v, .Soon)
		}
	case .Pending:
	}

	app_run: domain.App_Run_ID
	remote: []contracts.App_Remote_Need_Wire
	if len(script.needs) > 0 {
		live := live_app_run(v.open)
		if live == nil do return fail(svc, v, REASON_NEEDS_APP, script.needs[0])
		app_run = live.run_id
		known: bool
		if remote, known = script_remote(svc, v, seen, live^, script); !known do return keep(svc, v, .Soon)
	}
	blocked, blocked_detail := start_process(svc, v, p, app_run, remote)
	if v.run.status == .Failed || v.run.status == .Preparing do return keep(svc, v, .Now)
	if blocked == REASON_INPUTS_MISSING && seconds_since(v, v.run.created_at) >= INPUTS_WAIT_SECONDS do return fail(svc, v, REASON_INPUTS_MISSING)
	if blocked == "" do v.run.status = .Running
	set_reason(v, blocked, blocked_detail if blocked != "" else "")
	return keep(svc, v, .Soon)
}

// script_remote names the needs of a script that run on another machine than the script, and makes
// sure the script's bridge holds the app run's current registry, through which it reaches them.
// known is false when the app run could not be read.
@(private)
script_remote :: proc(svc: ^Service, v: ^View, seen: ^Seen, app_run: domain.App_Run, script: ^Package_Script) -> (remote: []contracts.App_Remote_Need_Wire, known: bool) {
	if len(v.processes) != 1 do return nil, false
	mine := v.processes[0].bridge_id
	revision: i64
	endpoints: []domain.App_Endpoint
	list := make([dynamic]contracts.App_Remote_Need_Wire)
	{
		uow, began, _ := iface.unit_of_work_begin(svc.factory)
		if !began do return nil, false
		defer tx_end(&uow)
		repo := &uow.repos.apps
		processes, err := repo.process_list(repo.ctx, v.run.owner_user_id, app_run.run_id)
		if err.code != .None do return nil, false
		for need in script.needs {
			service := package_process(&v.reported, need)
			if service == nil || service.port == "" do continue
			for other in processes do if other.name == need && other.bridge_id != mine do append(&list, contracts.App_Remote_Need_Wire{need, service.port})
		}
		if len(list) == 0 do return nil, true
		revision, err = repo.registry_revision(repo.ctx, v.run.owner_user_id, app_run.run_id)
		if err.code != .None do return nil, false
		endpoints, err = repo.endpoint_list(repo.ctx, v.run.owner_user_id, app_run.run_id)
		if err.code != .None do return nil, false
	}
	// The script's bridge reports the revision it holds of the app run's registry.
	if seen.held[mine] < revision do push_registry(svc, v, app_run.run_id, revision, endpoints, {mine})
	return list[:], true
}

// ── Stopping ────────────────────────────────────────────────────────────────

@(private)
stop_step :: proc(svc: ^Service, v: ^View) -> Next {
	failed := v.run.status == .Failed && v.run.desired == .Running
	if !failed do v.run.status = .Stopping
	expected := false
	for bridge in run_machines(v) do expected ||= len(expected_sessions(v, bridge)) > 0
	if !expected do return finish(svc, v)
	seen := look_machines(svc, v)
	// A bridge that was removed runs nothing for this Hub any more. Any other that is away is asked again.
	away := make([dynamic]Away)
	for a in seen.away do if a.reason != shells.APP_BRIDGE_MISSING do append(&away, a)
	if len(away) == len(seen.machines) {
		if !failed do set_reason(v, away[0].reason)
		return keep(svc, v, .Later)
	}
	state := seen.state
	for &p in v.processes {
		if p.status == .Stopped || p.status == .Failed do continue
		reason := away_reason(&seen, p.bridge_id)
		if reason != "" && reason != shells.APP_BRIDGE_MISSING do continue // stopped once its machine is back
		gone := reason != ""
		seen_session, found := find_session(state, p.session_id).?
		live := found && seen_session.live
		// A start that was never confirmed may still arrive, so it is stopped once before it counts as
		// gone; the bridge keeps that stop and applies it to the late start.
		if p.generation > 0 && !gone && (live || (p.started_at == "" && p.status != .Stopping)) {
			stopped := svc.machine.stop(svc.machine.ctx, machine_target(v, p.bridge_id), p.session_id, max(p.generation - 1, seen_session.run_seq))
			if stopped.code == .None do p.status = .Stopping
			continue
		}
		p.status = .Stopped
		if p.finished_at == "" do p.finished_at = v.now
		if found && seen_session.exit_code_set && !seen_session.killed do p.exit_code = seen_session.exit_code
		if v.run.script != "" && v.run.exit_code == nil do v.run.exit_code = p.exit_code
	}
	if !volumes_used(svc, v, state) do return keep(svc, v, .Soon)
	if save(svc, v) do sync_registry(svc, v, &seen) // what stops is gone
	if !failed do set_reason(v, "" if len(away) == 0 else away[0].reason, "" if len(away) == 0 else string(away[0].bridge))
	for p in v.processes do if p.status != .Stopped && p.status != .Failed do return keep(svc, v, .Soon if len(away) == 0 else .Later)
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
	nothing := Seen{machines = run_machines(v)}
	sync_registry(svc, v, &nothing) // nothing of it is ready any more
	return .Done
}
