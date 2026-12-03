package apps

import "core:encoding/json"
import "core:sync"
import "base:runtime"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import shells "odin_test:hub/service/shell_session"

// Service holds the entries (entries.odin), which only store what a principal wants, and the
// reconciler (reconcile.odin), which makes it true. docs/app-runs.md.
//
// Everything a procedure here returns is in the temp allocator.
Service :: struct {
	factory: ^iface.Unit_Of_Work_Factory,
	clock:   ^platform.Clock,
	ids:     ^platform.ID_Generator,
	machine: Machine,
	enabled: proc(ctx: rawptr, owner: domain.User_ID) -> bool, // the owner's `apps` experiment, for the update loop; nil is off
	enabled_ctx: rawptr,
	random:  proc(dst: []byte) -> bool, // nil is the system's random source
	// The owner's devices look again at an app; app_id is empty for every app. nil tells nobody.
	changed:     proc(ctx: rawptr, owner: domain.User_ID, app_id: domain.App_ID),
	changed_ctx: rawptr,

	owner_mutations_mu: sync.Mutex, // protects the lock map, never held across I/O
	owner_mutations: map[string]^Owner_Mutation,
	mu:   sync.Mutex,
	due:  map[string]i64, // run id to Unix ms; a run that is absent is due. Process heap.
	busy: map[string]bool, // bridges a worker is on. Process heap.
}

// Machine is a bridge as the reconciler uses it. An error's cause is the bridge's stable code.
Machine :: struct {
	ctx:            rawptr,
	prepare:        proc(ctx: rawptr, target: shells.App_Target, commit: string) -> domain.Domain_Error,
	prepare_status: proc(ctx: rawptr, target: shells.App_Target, commit: string) -> (Prepare_Status, domain.Domain_Error),
	start:          proc(ctx: rawptr, start: shells.App_Process_Start) -> domain.Domain_Error,
	state:          proc(ctx: rawptr, target: shells.App_Target, run_id: domain.App_Run_ID, expected: []shells.App_Session_State) -> (shells.App_Run_State, domain.Domain_Error),
	stop:           proc(ctx: rawptr, target: shells.App_Target, session_id: string, run_seq: int) -> domain.Domain_Error,
	input:          proc(ctx: rawptr, target: shells.App_Target, run_id: domain.App_Run_ID, sealed: string) -> domain.Domain_Error,
	grant:          proc(ctx: rawptr, target: shells.App_Target, kind, sealed: string) -> domain.Domain_Error,
	release:        proc(ctx: rawptr, target: shells.App_Target, wanted: shells.App_Release_Wanted) -> (Release, domain.Domain_Error),
	// Checks durable enrollment without contacting the bridge. Nil assumes enrolled (fixtures).
	enrollment:    proc(ctx: rawptr, target: shells.App_Target) -> domain.Domain_Error,
	purge_log: proc(ctx: rawptr, target: shells.App_Target, session_id: string) -> domain.Domain_Error,
	delete_volume:  proc(ctx: rawptr, target: shells.App_Target, sealed: string) -> domain.Domain_Error,
	// Sends a run's registry snapshot to one bridge of it. sent is false for a bridge without app_streams_v1.
	registry:       proc(ctx: rawptr, target: shells.App_Target, snapshot: contracts.App_Registry_Wire) -> (sent: bool, err: domain.Domain_Error),
	// Says why a bridge cannot take part in a run on several machines (it lacks app_streams_v1), or nothing. nil checks nothing.
	streams:        proc(ctx: rawptr, target: shells.App_Target) -> domain.Domain_Error,
}

// Release is what a publish rule names now, as a bridge reports it.
Release :: struct {
	commit, ref, manifest_hash: string,
	using reported:             Package,
}

// Package is what a bridge reports about a prepared commit: names and rules, never a command.
Package :: struct {
	processes: []Package_Process,
	scripts:   []Package_Script,
}

Package_Process :: struct {
	name, role, port, health, restart: string,
	needs, secrets, volumes:           []string,
	expose:                            bool,
}

Package_Script :: struct {
	name, role:      string,
	needs, secrets, volumes: []string,
	inputs:          string, // the manifest's list, as JSON text
	timeout_seconds: int,
	stops_app:       bool, // it may run only while the app is stopped
}

Prepare_Status :: struct {
	state, commit, manifest_hash, error, message: string,
	using reported:                               Package,
}

// Reasons the Hub itself gives. Others are the bridge's codes. All are stable; the UI shows them.
REASON_PREPARING :: "preparing"
REASON_WAITING_PREVIOUS :: "waiting_for_previous_run"
REASON_VOLUME_IN_USE :: "app_volume_in_use"
REASON_VOLUME_MISSING :: "app_volume_missing"
REASON_VOLUME_ELSEWHERE :: "volume_on_other_machine"
REASON_SECRET_MISSING :: "secret_missing"
// A script with a file or secret input, asked to run by a caller that cannot seal them.
REASON_INPUTS_NEED_UI :: "inputs_need_ui"
REASON_SECRET_LOCKED :: "secret_locked"
REASON_SECRET_UNREADABLE :: "secret_unreadable"
REASON_SECRETS_TOO_LARGE :: "secrets_too_large"
REASON_COMMIT_DIFFERS :: "commit_differs" // another machine of the run cannot prepare the run's commit as it is
REASON_NEEDS_APP :: "needs_running_app"
REASON_UNKNOWN_SCRIPT :: "unknown_script"
REASON_MANIFEST_CHANGED :: "manifest_changed"
REASON_HEALTH_TIMEOUT :: "health_timeout"
REASON_UNHEALTHY :: "unhealthy"
REASON_RESTARTING :: "restarting"
REASON_RESTART_BUDGET :: "restart_budget_spent"
REASON_PROCESS_FAILED :: "process_failed"
REASON_TIMEOUT :: "timeout"
REASON_EXIT_CODE :: "exit_code"
REASON_LOST :: "lost"
REASON_INPUTS_MISSING :: "inputs_missing"
REASON_BRIDGE_OFFLINE :: "bridge_offline"
REASON_BRIDGE_UNAVAILABLE :: "bridge_unavailable"
REASON_NO_MACHINE :: "no_machine"

service_destroy :: proc(svc: ^Service) {
	heap := runtime.heap_allocator()
	for id in svc.due do delete(id, heap)
	for id in svc.busy do delete(id, heap)
	delete(svc.due)
	delete(svc.busy)
	delete(svc.owner_mutations)
	svc.owner_mutations = nil
	svc.due, svc.busy = nil, nil
}

// announce says that what is stored of an app changed. Only after a commit: it is a hint to read again.
@(private)
announce :: proc(svc: ^Service, owner: domain.User_ID, app_id: domain.App_ID) {
	if svc.changed != nil do svc.changed(svc.changed_ctx, owner, app_id)
}

// tx_end and tx_commit leave a spent unit of work empty, so ending it again does nothing.
@(private)
tx_end :: proc(uow: ^iface.Unit_Of_Work) {
	iface.unit_of_work_rollback(uow)
	uow^ = {}
}

@(private)
tx_commit :: proc(uow: ^iface.Unit_Of_Work) -> domain.Domain_Error {
	ok, err := iface.unit_of_work_commit(uow)
	uow^ = {}
	if !ok && err.code == .None do return fail_internal("could not store the app run")
	return err
}

@(private)
package_parse :: proc(text: string) -> (p: Package, ok: bool) {
	ok = json.unmarshal(transmute([]byte)text, &p, .JSON, context.temp_allocator) == nil
	return
}

@(private)
package_process :: proc(p: ^Package, name: string) -> ^Package_Process {
	for &process in p.processes do if process.name == name do return &process
	return nil
}

@(private)
package_script :: proc(p: ^Package, name: string) -> ^Package_Script {
	for &script in p.scripts do if script.name == name do return &script
	return nil
}

@(private)
fail_internal :: proc(message: string) -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, message)
}

@(private)
refuse :: proc(reason, message: string) -> domain.Domain_Error {
	return {code = .Conflict, cause = reason, message = message}
}

// machine_over_shells is the real machine: the bridge commands of the shell session service.
machine_over_shells :: proc(svc: ^shells.Shell_Session_Service) -> Machine {
	return {
		ctx = svc,
		prepare = proc(ctx: rawptr, target: shells.App_Target, commit: string) -> domain.Domain_Error {
			reply, err := shells.app_prepare((^shells.Shell_Session_Service)(ctx), target, commit)
			if err.code == .None do delete(reply)
			return err
		},
		prepare_status = proc(ctx: rawptr, target: shells.App_Target, commit: string) -> (Prepare_Status, domain.Domain_Error) {
			reply, err := shells.app_prepare_status((^shells.Shell_Session_Service)(ctx), target, commit)
			if err.code != .None do return {}, err
			defer delete(reply)
			answer: struct {status: Prepare_Status_Wire}
			if json.unmarshal(transmute([]byte)reply, &answer, .JSON, context.temp_allocator) != nil do return {}, {code = .Internal_Error, cause = "invalid_reply", message = "the bridge's answer could not be read"}
			w := answer.status
			return {state = w.state, commit = w.commit, manifest_hash = w.manifest_hash, error = w.error, message = w.message, reported = {w.processes, w.scripts}}, {}
		},
		start = proc(ctx: rawptr, start: shells.App_Process_Start) -> domain.Domain_Error {
			_, _, err := shells.shell_session_start_app((^shells.Shell_Session_Service)(ctx), start)
			return err
		},
		state = proc(ctx: rawptr, target: shells.App_Target, run_id: domain.App_Run_ID, expected: []shells.App_Session_State) -> (shells.App_Run_State, domain.Domain_Error) {
			return shells.app_run_state((^shells.Shell_Session_Service)(ctx), target, run_id, expected)
		},
		stop = proc(ctx: rawptr, target: shells.App_Target, session_id: string, run_seq: int) -> domain.Domain_Error {
			return shells.shell_session_stop_app((^shells.Shell_Session_Service)(ctx), target, session_id, run_seq)
		},
		input = proc(ctx: rawptr, target: shells.App_Target, run_id: domain.App_Run_ID, sealed: string) -> domain.Domain_Error {
			return shells.app_run_input((^shells.Shell_Session_Service)(ctx), target, run_id, sealed)
		},
		grant = proc(ctx: rawptr, target: shells.App_Target, kind, sealed: string) -> domain.Domain_Error {
			return shells.app_grant_op((^shells.Shell_Session_Service)(ctx), target, kind, sealed)
		},
		release = proc(ctx: rawptr, target: shells.App_Target, wanted: shells.App_Release_Wanted) -> (Release, domain.Domain_Error) {
			reply, err := shells.app_release((^shells.Shell_Session_Service)(ctx), target, wanted)
			if err.code != .None do return {}, err
			defer delete(reply)
			answer: struct {release: Release_Wire}
			if json.unmarshal(transmute([]byte)reply, &answer, .JSON, context.temp_allocator) != nil do return {}, {code = .Internal_Error, cause = "invalid_reply", message = "the bridge's answer could not be read"}
			w := answer.release
			return {commit = w.commit, ref = w.ref, manifest_hash = w.manifest_hash, reported = {w.processes, w.scripts}}, {}
		},
		enrollment = proc(ctx: rawptr, target: shells.App_Target) -> domain.Domain_Error {
			return shells.app_bridge_enrollment((^shells.Shell_Session_Service)(ctx), target)
		},
		purge_log = proc(ctx: rawptr, target: shells.App_Target, session_id: string) -> domain.Domain_Error {
			return shells.app_purge_log((^shells.Shell_Session_Service)(ctx), target, session_id)
		},
		delete_volume = proc(ctx: rawptr, target: shells.App_Target, sealed: string) -> domain.Domain_Error {
			return shells.app_volume_delete((^shells.Shell_Session_Service)(ctx), target, sealed)
		},
		registry = proc(ctx: rawptr, target: shells.App_Target, snapshot: contracts.App_Registry_Wire) -> (bool, domain.Domain_Error) {
			return shells.app_registry((^shells.Shell_Session_Service)(ctx), target, snapshot)
		},
		streams = proc(ctx: rawptr, target: shells.App_Target) -> domain.Domain_Error {
			return shells.app_bridge_check((^shells.Shell_Session_Service)(ctx), target, streams = true)
		},
	}
}

// Flat, as on the wire: json decodes no named `using` member.
@(private)
Prepare_Status_Wire :: struct {
	state, commit, manifest_hash, error, message: string,
	processes:                                    []Package_Process,
	scripts:                                      []Package_Script,
}

@(private)
Release_Wire :: struct {
	commit, ref, manifest_hash: string,
	processes:                  []Package_Process,
	scripts:                    []Package_Script,
}
