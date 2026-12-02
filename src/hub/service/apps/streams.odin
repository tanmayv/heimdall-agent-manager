package apps

import "core:slice"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// stream_authorize decides whether a bridge may open an app stream to a service of a run
// (docs/app-runs.md, "Streams between machines"). It is asked on every open, before anything
// reaches the service's bridge. `owner` is the owner of the bridge that asks (its authenticated
// connection); a run of another owner is not found, exactly like a missing one.
//
// A stream is allowed only within one run and along a declared need: the asking bridge runs a
// process of that run whose manifest entry needs the service (or a running script of the same
// environment and version whose entry needs it: a script reaches the app through the app's run), and the service's endpoint is ready
// with exactly the generation the asking bridge's registry holds, so a connection meant for a
// process that has since restarted or moved is refused rather than sent to its successor.
//
// It returns the bridge that runs the service, or a refusal code (contracts APP_STREAM_REASON_*).
stream_authorize :: proc(svc: ^Service, owner: domain.User_ID, origin_bridge: domain.Bridge_ID, run_id: domain.App_Run_ID, service: string, generation: i64) -> (target: domain.Bridge_ID, refusal: string) {
	if owner == "" || origin_bridge == "" do return "", contracts.APP_STREAM_REASON_RUN_NOT_FOUND
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return "", contracts.APP_STREAM_REASON_UNAVAILABLE
	defer tx_end(&uow)
	repo := &uow.repos.apps

	run, run_err := repo.run_get(repo.ctx, owner, run_id)
	if run_err.code == .Not_Found do return "", contracts.APP_STREAM_REASON_RUN_NOT_FOUND
	if run_err.code != .None do return "", contracts.APP_STREAM_REASON_UNAVAILABLE
	if run.status != .Starting && run.status != .Running && run.status != .Degraded do return "", contracts.APP_STREAM_REASON_RUN_NOT_RUNNING

	processes, list_err := repo.process_list(repo.ctx, owner, run_id)
	if list_err.code != .None do return "", contracts.APP_STREAM_REASON_UNAVAILABLE
	pkg, known := stored_package(repo, owner, run.app_id, run.commit_sha)
	if !known do return "", contracts.APP_STREAM_REASON_UNAVAILABLE
	in_run, needed := false, false
	for &p in processes {
		if p.bridge_id != origin_bridge do continue
		in_run = true
		if entry := package_process(&pkg, p.name); entry != nil && slice.contains(entry.needs, service) do needed = true
	}
	// A script of the environment that is running the same version reaches the app's services through
	// the app's run, from the script's own bridge.
	if !needed && run.script == "" {
		open, open_err := open_runs(repo, run.env_id)
		if open_err.code != .None do return "", contracts.APP_STREAM_REASON_UNAVAILABLE
		for other in open {
			if other.script == "" || other.commit_sha != run.commit_sha || other.desired != .Running || (other.status != .Starting && other.status != .Running) do continue
			script_processes, script_err := repo.process_list(repo.ctx, owner, other.run_id)
			if script_err.code != .None do return "", contracts.APP_STREAM_REASON_UNAVAILABLE
			for p in script_processes {
				if p.bridge_id != origin_bridge do continue
				in_run = true
				if entry := package_script(&pkg, other.script); entry != nil && slice.contains(entry.needs, service) do needed = true
			}
		}
	}
	if !in_run do return "", contracts.APP_STREAM_REASON_NOT_IN_RUN
	if !needed do return "", contracts.APP_STREAM_REASON_UNDECLARED_NEED

	endpoints, endpoints_err := repo.endpoint_list(repo.ctx, owner, run_id)
	if endpoints_err.code != .None do return "", contracts.APP_STREAM_REASON_UNAVAILABLE
	for e in endpoints {
		if e.service != service do continue
		if e.state != .Ready do return "", contracts.APP_STREAM_REASON_SERVICE_NOT_READY
		if e.generation != generation do return "", contracts.APP_STREAM_REASON_STALE_GENERATION
		return e.bridge_id, ""
	}
	return "", contracts.APP_STREAM_REASON_SERVICE_NOT_READY
}
