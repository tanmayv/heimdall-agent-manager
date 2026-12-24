// Start on demand (C7a, plan docs/plans/c7-mcp-remote-increments.md rev 2 §3.1): the
// shared helper MCP routing (C7b) and task leases (C4) use to wake a sleeping remote
// bridge. ensure_started never waits for the container: it answers what the record
// says now and, for a sleeping record, moves it to starting and kicks ONE Worker start
// on a background thread.
//
//   admission refuses (admission.odin)       Refused(reason)  - (checked first)
//   record                                   status           side effect
//   none, disabled                           Off              -
//   needs_reenroll                           Reenroll         -
//   Worker not configured                    Not_Configured   -
//   draining                                 Draining         -
//   connected                                Ready            -
//   starting                                 Starting         - (no second kick)
//   sleeping, last_error, < START_BACKOFF    Start_Failed     - (no kick)
//   sleeping otherwise                       Starting         CAS sleeping->starting, kick
//
// The last two rows are the default retry mode, .After_Backoff (C7a's rule). A caller
// may pass another (shared rules §3): .Never_After_Failure answers Start_Failed for a
// sleeping record with last_error at ANY age (automatic paths: task dispatch, the
// pending-start sweep), and .Now kicks whatever last_error says (the owner's Retry,
// the Start button, a launch the owner makes in the UI).
//
// When the kick's Worker call ends:
//   error   -> CAS starting->sleeping against the version the kick wrote, last_error a
//              fixed kind (unavailable|refused|rejected); a record that moved since is
//              left alone.
//   success -> the start answer (start_id, boot_verifier; never the boot token) is
//              stored on the record (C3.2) while it is still the starting version the
//              kick wrote or that version's successor in connected, so a stale kick
//              never overwrites a newer start. If the start lost a race, a record now
//              disabled gets worker_destroy, one now needs_reenroll gets worker_stop.
// reconcile_all (lifecycle.odin) moves a starting record back to sleeping
// (start_timeout) once REMOTE_START_TIMEOUT has passed with no start in flight and no
// live connection, which also covers a hub restart mid-start.
package remote_bridge

import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:thread"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// A failed start is not retried on demand for this long (the record's updated_at is
// the time of the failure).
START_BACKOFF_MS :: 60_000
// A starting record older than this with no start in flight is moved back. Longer than
// the worst-case Worker start call (3 x 60 s + backoff, about 181.5 s).
REMOTE_START_TIMEOUT_MS :: 240_000

Start_Status_Kind :: enum u8 {
	Off,            // no record, or disabled
	Reenroll,       // needs_reenroll: the owner must set it up again
	Not_Configured, // the hub has no Worker configured
	Draining,
	Ready,          // connected
	Starting,
	Start_Failed,   // a recent start failed; see failure
	Refused,        // admission said no; failure holds the ADMISSION_* reason
}

// Start_Retry: what a failed start (sleeping with last_error) means to this caller.
Start_Retry :: enum u8 {
	After_Backoff,       // default: no kick within START_BACKOFF of the failure (C7a)
	Never_After_Failure, // no kick while last_error is set, at any age
	Now,                 // kick at once, ignoring last_error
}

Start_Status :: struct {
	kind:    Start_Status_Kind,
	// Start_Failed: the fixed failure kind stored in last_error (unavailable |
	// refused | rejected | start_timeout). Refused: the admission reason
	// (limit_reached | paused | user_stop). Never Worker text.
	failure: string,
}

// Fixed last_error kinds a failed start writes (never Worker or transport text).
START_FAILURE_UNAVAILABLE :: "unavailable"
START_FAILURE_REFUSED :: "refused"
START_FAILURE_REJECTED :: "rejected"
START_FAILURE_TIMEOUT :: "start_timeout"

// Start_Job is one kick: heap-owned, freed by run_start_job.
Start_Job :: struct {
	svc:     ^Service,
	worker:  ^Worker_Client,
	owner:   string, // owned
	version: i64,    // the state_version the sleeping->starting move wrote
}

// Start_Spawn runs a job (production: a new self-cleaning thread). Tests replace it to
// run jobs inline or later.
Start_Spawn :: proc(ctx: rawptr, job: ^Start_Job)

with_start_spawn :: proc(svc: ^Service, spawn: Start_Spawn, ctx: rawptr) {
	svc.start_spawn = spawn
	svc.start_spawn_ctx = ctx
}

// start_in_flight reports whether a kick for owner has not finished yet.
start_in_flight :: proc(svc: ^Service, owner: domain.User_ID) -> bool {
	sync.mutex_lock(&svc.start_mu)
	defer sync.mutex_unlock(&svc.start_mu)
	_, ok := svc.in_flight[string(owner)]
	return ok
}

// start_state_destroy frees the in-flight set (tests; production keeps it for life).
start_state_destroy :: proc(svc: ^Service) {
	sync.mutex_lock(&svc.start_mu)
	defer sync.mutex_unlock(&svc.start_mu)
	for k in svc.in_flight do delete(k, runtime.heap_allocator())
	delete(svc.in_flight)
	svc.in_flight = nil
}

// record_age_ms is now - updated_at, or ok=false when either does not parse.
@(private)
record_age_ms :: proc(svc: ^Service, rb: domain.Remote_Bridge) -> (i64, bool) {
	now, ok_now := platform.rfc3339_to_unix_ms(platform.clock_now(svc.clock))
	at, ok_at := platform.rfc3339_to_unix_ms(rb.updated_at)
	if !ok_now || !ok_at do return 0, false
	return now - at, true
}

@(private = "file")
failure_kind :: proc(err: Worker_Error) -> string {
	#partial switch err {
	case .Unauthorized:
		return START_FAILURE_REFUSED
	case .Rejected, .Invalid_Owner, .Bad_Response:
		return START_FAILURE_REJECTED
	}
	return START_FAILURE_UNAVAILABLE
}

// ensure_started answers the owner's remote bridge status for a caller that wants it
// running, and starts a sleeping one (see the table at the top). It never waits for
// the container. Admission is consulted first: a refusal has no side effect.
ensure_started :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, retry := Start_Retry.After_Backoff) -> (Start_Status, domain.Domain_Error) {
	adm, aerr := admission(svc, owner)
	if aerr.code != .None do return {}, aerr
	if !adm.ok do return {kind = .Refused, failure = adm.reason}, {}
	for attempt := 0; ; attempt += 1 {
		cur, found, err := iface.remote_bridge_get(svc.repo, owner)
		if err.code != .None do return {}, err
		if !found do return {kind = .Off}, {}
		#partial switch cur.state {
		case .Disabled:
			return {kind = .Off}, {}
		case .Needs_Reenroll:
			return {kind = .Reenroll}, {}
		}
		if worker == nil || !worker.enabled do return {kind = .Not_Configured}, {}
		#partial switch cur.state {
		case .Draining:
			return {kind = .Draining}, {}
		case .Connected:
			return {kind = .Ready}, {}
		case .Starting:
			return {kind = .Starting}, {}
		}
		// Sleeping.
		if cur.last_error != "" {
			switch retry {
			case .After_Backoff:
				age, ok := record_age_ms(svc, cur)
				if !ok || age < START_BACKOFF_MS do return {kind = .Start_Failed, failure = start_failure_of(cur.last_error)}, {}
			case .Never_After_Failure:
				return {kind = .Start_Failed, failure = start_failure_of(cur.last_error)}, {}
			case .Now:
			}
		}
		// Reserve the owner's single kick slot BEFORE the transition, and do not hold
		// start_mu across it: transition runs the placement hook, which may come back here.
		if !reserve_kick(svc, owner) do return {kind = .Starting}, {}
		row, terr := transition(svc, Transition_Request{
			owner = owner, to = .Starting, reason = "start_on_demand", actor_kind = .Hub,
			expected_version = cur.state_version,
		})
		if terr.code != .None {
			release_kick(svc, owner, 0)
			// Lost a race with another move: decide again from the new record.
			if terr.code == .Conflict && attempt < 3 do continue
			return {}, terr
		}
		kick(svc, owner, worker, row.state_version)
		return {kind = .Starting}, {}
	}
}

// start_preview answers what ensure_started(retry) would answer now, with NO side
// effect: no transition, no kick (C4.2a: start_begin decides a synchronous refusal
// inside its unit of work and kicks only after the commit). A sleeping record that
// would be kicked answers Starting.
start_preview :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, retry := Start_Retry.After_Backoff) -> (Start_Status, domain.Domain_Error) {
	adm, aerr := admission(svc, owner)
	if aerr.code != .None do return {}, aerr
	if !adm.ok do return {kind = .Refused, failure = adm.reason}, {}
	cur, found, err := iface.remote_bridge_get(svc.repo, owner)
	if err.code != .None do return {}, err
	if !found do return {kind = .Off}, {}
	#partial switch cur.state {
	case .Disabled:
		return {kind = .Off}, {}
	case .Needs_Reenroll:
		return {kind = .Reenroll}, {}
	}
	if worker == nil || !worker.enabled do return {kind = .Not_Configured}, {}
	#partial switch cur.state {
	case .Draining:
		return {kind = .Draining}, {}
	case .Connected:
		return {kind = .Ready}, {}
	case .Starting:
		return {kind = .Starting}, {}
	}
	if cur.last_error != "" {
		switch retry {
		case .After_Backoff:
			age, ok := record_age_ms(svc, cur)
			if !ok || age < START_BACKOFF_MS do return {kind = .Start_Failed, failure = start_failure_of(cur.last_error)}, {}
		case .Never_After_Failure:
			return {kind = .Start_Failed, failure = start_failure_of(cur.last_error)}, {}
		case .Now:
		}
	}
	return {kind = .Starting}, {}
}

// start_failure_of maps a stored last_error to a fixed failure kind (anything else,
// e.g. text from an older hub, reads as unavailable).
@(private)
start_failure_of :: proc(last_error: string) -> string {
	switch last_error {
	case START_FAILURE_REFUSED, START_FAILURE_REJECTED, START_FAILURE_TIMEOUT:
		return last_error
	}
	return START_FAILURE_UNAVAILABLE
}

// reserve_kick claims the owner's kick slot (version 0 until the transition commits).
@(private = "file")
reserve_kick :: proc(svc: ^Service, owner: domain.User_ID) -> bool {
	sync.mutex_lock(&svc.start_mu)
	defer sync.mutex_unlock(&svc.start_mu)
	// Heap-owned: the set outlives any request's allocator and is shared with threads.
	if svc.in_flight == nil do svc.in_flight = make(map[string]i64, 8, runtime.heap_allocator())
	if string(owner) in svc.in_flight do return false
	svc.in_flight[clone_with(string(owner), runtime.heap_allocator())] = 0
	return true
}

// release_kick frees the owner's slot, only if it still holds version (0 = reserved).
@(private = "file")
release_kick :: proc(svc: ^Service, owner: domain.User_ID, version: i64) {
	sync.mutex_lock(&svc.start_mu)
	defer sync.mutex_unlock(&svc.start_mu)
	v, ok := svc.in_flight[string(owner)]
	if !ok || v != version do return
	key, _ := delete_key(&svc.in_flight, string(owner))
	delete(key, runtime.heap_allocator())
}

@(private = "file")
clone_with :: proc(s: string, allocator := context.allocator) -> string {
	b := make([]u8, len(s), allocator)
	copy(b, s)
	return string(b)
}

@(private = "file")
kick :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, version: i64) {
	sync.mutex_lock(&svc.start_mu)
	svc.in_flight[string(owner)] = version
	sync.mutex_unlock(&svc.start_mu)
	job := new(Start_Job, runtime.heap_allocator())
	job^ = Start_Job{svc = svc, worker = worker, owner = clone_with(string(owner), runtime.heap_allocator()), version = version}
	if svc.start_spawn != nil {
		svc.start_spawn(svc.start_spawn_ctx, job)
	} else {
		spawn_start_thread(job)
	}
}

// spawn_start_thread runs the job on its own thread. Not awaited at shutdown: a start
// the hub never hears back from is moved back by reconcile_all after the timeout.
@(private = "file")
spawn_start_thread :: proc(job: ^Start_Job) {
	// The Thread record must outlive the caller too: a kick runs on an HTTP handler's
	// per-request arena, unmapped when the response is written, and core:thread writes to
	// its record after the proc returns (E8: the hub crashed on Start).
	context.allocator = runtime.heap_allocator()
	thread.run_with_data(rawptr(job), proc(data: rawptr) {
		start_thread_body((^Start_Job)(data))
	})
}

// start_thread_body is the start thread: everything the job reads (record rows, the
// Worker answer, audit text) is scoped to the thread's temp allocator and freed when
// the job ends; the job itself and the in-flight set are heap-owned and freed
// explicitly. Without this the rows the repository clones would leak on every kick.
start_thread_body :: proc(job: ^Start_Job) {
	context.allocator = context.temp_allocator
	run_start_job(job)
	free_all(context.temp_allocator)
}

// run_start_job performs the Worker start and settles the outcome (see the header).
// Exported for test spawns.
run_start_job :: proc(job: ^Start_Job) {
	svc := job.svc
	owner := domain.User_ID(job.owner)
	answer, res := worker_start(job.worker, job.owner)
	if res.err != .None {
		// Only the record this kick moved to starting goes back; a newer one is not ours.
		cur, found, err := iface.remote_bridge_get(svc.repo, owner)
		if err.code == .None && found && cur.state == .Starting && cur.state_version == job.version {
			_, terr := transition(svc, Transition_Request{
				owner = owner, to = .Sleeping, reason = fmt.tprintf("start_failed:%s", failure_kind(res.err)),
				actor_kind = .Hub, last_error = failure_kind(res.err), expected_version = job.version,
			})
			if terr.code != .None && terr.code != .Conflict {
				fmt.eprintfln("hub: remote bridge start failure not recorded for %s: %s", job.owner, terr.message)
			}
		}
	} else {
		// The container is up: remember which start it is (the report checks its boot
		// token against this). Guarded by the kick's version: a no-op once the record
		// moved on (a newer start, sleeping, disabled, needs_reenroll).
		if answer.start_id != "" {
			_, serr := iface.remote_bridge_set_start(svc.repo, domain.Remote_Bridge_Start_Answer{
				owner_user_id = owner, start_id = answer.start_id, boot_verifier = answer.boot_verifier,
				guard = .Kick, version = job.version,
			})
			if serr.code != .None do fmt.eprintfln("hub: remote bridge start answer not stored for %s: %s", job.owner, serr.message)
		}
		// If the record was switched off or invalidated while the start ran, this
		// start lost the race: undo it.
		cur, found, err := iface.remote_bridge_get(svc.repo, owner)
		if err.code == .None && found {
			#partial switch cur.state {
			case .Disabled:
				if _, r := worker_destroy(job.worker, job.owner); r.err != .None {
					fmt.eprintfln("hub: remote bridge %s: destroy after a start that lost to disable failed: %s", job.owner, r.message)
				}
			case .Needs_Reenroll:
				if _, r := worker_stop(job.worker, job.owner); r.err != .None {
					fmt.eprintfln("hub: remote bridge %s: stop after a start that lost to needs_reenroll failed: %s", job.owner, r.message)
				}
			}
		}
	}
	release_kick(svc, owner, job.version)
	delete(job.owner, runtime.heap_allocator())
	free(job, runtime.heap_allocator())
}

// start_deadline_passed: a starting record that no kick is working on and that is
// older than REMOTE_START_TIMEOUT (reconcile_all moves it back).
@(private)
start_deadline_passed :: proc(svc: ^Service, rb: domain.Remote_Bridge) -> bool {
	if rb.state != .Starting || start_in_flight(svc, rb.owner_user_id) do return false
	age, ok := record_age_ms(svc, rb)
	return ok && age > REMOTE_START_TIMEOUT_MS
}
