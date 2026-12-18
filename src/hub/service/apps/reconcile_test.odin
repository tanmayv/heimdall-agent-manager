#+private file
package apps

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "base:runtime"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import shells "odin_test:hub/service/shell_session"
import sqlite "odin_test:hub/repository/sqlite"

// The entries and the reconciler against a real database and a simulated bridge. The clock is fake;
// nothing sleeps.

SHA :: "0123456789abcdef0123456789abcdef01234567"
OWNER :: contracts.Auth_Context{kind = .Session, user_id = "alice"}

Sim_Session :: struct {
	id, run, process: string,
	bridge:           string,
	seq, port:        int,
	live, healthy:    bool,
	killed, has_code: bool,
	code:             int,
}

World :: struct {
	conn:         sqlite.Conn,
	impl:         sqlite.App_Repo_SQLite,
	repos:        iface.Repositories,
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	factory:      iface.Unit_Of_Work_Factory,
	clock:        platform.Clock,
	ids:          platform.ID_Generator,
	svc:          Service,
	seconds:      int,

	// The bridge.
	offline, reconciling, lose_start: bool,
	unhealthy:        string, // a process that never gets healthy
	grant:            string, // why starts are refused
	start_code:       string, // refuses starts with this code
	refused:          string, // only this process; "" for all
	prepare_error:    string, // how preparations end
	prepared:         bool,
	preparing:        bool,
	prepares, spawns: int,
	order:            [dynamic]string,
	sessions:         [dynamic]Sim_Session,
	inputs_ready:     bool,
	input_sent:       string,
	last_start:       shells.App_Process_Start,
	pkg:              Package,
	refused_message:  string,
	deleted:          string, // the last order to delete a volume
	delete_code:      string,
	pushes:           [dynamic]Sim_Push, // registry snapshots sent
	held:             map[string]i64, // the registry revision "<bridge>/<run>" holds
	drop_pushes:      bool, // registry snapshots are lost

	// Other bridges than brg_a: the fields above are brg_a's, and offline and grant are every bridge's.
	away:        map[string]string, // a bridge's link error: "offline" or a refusal code
	grants:      map[string]string, // why a bridge refuses starts and preparations
	elsewhere:   map[string]Sim_Prepared, // the preparation on a bridge other than brg_a
	no_streams:  map[string]bool,
	script_app:  map[string]string, // a script run's app run, whose registry its bridge reports
	asked:       [dynamic]string, // "<bridge> <commit>" of every preparation asked for
	starts:      [dynamic]string, // "<process>@<bridge>" of every spawn
}

Sim_Prepared :: struct {
	preparing, prepared: bool,
	commit:              string, // what it reports as ready; "" is the asked commit
	missing:             bool, // its checkout lacks the commit
}

Sim_Push :: struct {
	bridge, run: string,
	revision:    i64,
	services:    string, // "<service>@<bridge>:<state>:<generation>" with spaces
}

refusal_of :: proc(code: string) -> domain.Domain_Error {
	return {code = .Conflict, cause = code, message = "refused"}
}

link_error :: proc(w: ^World, bridge: domain.Bridge_ID = "brg_a") -> domain.Domain_Error {
	if w.offline || w.away[string(bridge)] == "offline" do return domain.domain_error(.Bridge_Offline, "offline")
	if code := w.away[string(bridge)]; code != "" {
		if code == shells.APP_BRIDGE_MISSING do return {code = .Not_Found, cause = code, message = "bridge not found"}
		return refusal_of(code)
	}
	if w.reconciling do return refusal_of("bridge_reconciling")
	return {}
}

grant_of :: proc(w: ^World, bridge: domain.Bridge_ID) -> string {
	if w.grant != "" do return w.grant
	return w.grants[string(bridge)]
}

held_key :: proc(bridge: domain.Bridge_ID, run: string) -> string {
	return fmt.aprintf("%s/%s", bridge, run, allocator = runtime.heap_allocator())
}

sim_find :: proc(w: ^World, id: string) -> ^Sim_Session {
	for &s in w.sessions do if s.id == id do return &s
	return nil
}

sim_named :: proc(w: ^World, process: string) -> ^Sim_Session {
	for &s in w.sessions do if s.process == process do return &s
	return nil
}

sim_exit :: proc(w: ^World, process: string, code: int) {
	s := sim_named(w, process)
	s.live, s.has_code, s.code = false, true, code
}

sim_live :: proc(w: ^World) -> (n: int) {
	for s in w.sessions do if s.live do n += 1
	return
}

sim_machine :: proc(w: ^World) -> Machine {
	return {
		ctx = w,
		prepare = proc(ctx: rawptr, target: shells.App_Target, commit: string) -> domain.Domain_Error {
			w := (^World)(ctx)
			if err := link_error(w, target.bridge_id); err.code != .None do return err
			if grant := grant_of(w, target.bridge_id); grant != "" do return refusal_of(grant)
			append(&w.asked, fmt.aprintf("%s %s", target.bridge_id, commit, allocator = runtime.heap_allocator()))
			if target.bridge_id != "brg_a" {
				other := w.elsewhere[string(target.bridge_id)]
				other.preparing = true
				w.elsewhere[string(target.bridge_id)] = other
				return {}
			}
			w.prepares += 1
			w.preparing = true
			return {}
		},
		prepare_status = proc(ctx: rawptr, target: shells.App_Target, commit: string) -> (status: Prepare_Status, err: domain.Domain_Error) {
			w := (^World)(ctx)
			if err = link_error(w, target.bridge_id); err.code != .None do return
			if grant := grant_of(w, target.bridge_id); grant != "" do return {}, refusal_of(grant)
			status.state = "none"
			if target.bridge_id != "brg_a" {
				other := w.elsewhere[string(target.bridge_id)]
				defer w.elsewhere[string(target.bridge_id)] = other
				if other.preparing {
					other.preparing = false
					if other.missing do return {state = "failed", error = "ref_not_found", message = "no such commit"}, {}
					if w.prepare_error != "" do return {state = "failed", error = w.prepare_error, message = "it failed"}, {}
					other.prepared = true
					return {state = "running"}, {}
				}
				if other.prepared do return {state = "ready", commit = other.commit if other.commit != "" else commit, manifest_hash = "hash", reported = w.pkg}, {}
				return
			}
			if w.preparing {
				w.preparing = false
				if w.prepare_error != "" do return {state = "failed", error = w.prepare_error, message = "it failed"}, {}
				w.prepared = true
				return {state = "running"}, {}
			}
			if w.prepared do return {state = "ready", commit = SHA, manifest_hash = "hash", reported = w.pkg}, {}
			return
		},
		start = proc(ctx: rawptr, start: shells.App_Process_Start) -> domain.Domain_Error {
			w := (^World)(ctx)
			heap := runtime.heap_allocator() // a worker's allocators end with its step
			if err := link_error(w, start.target.bridge_id); err.code != .None do return err
			if grant := grant_of(w, start.target.bridge_id); grant != "" do return refusal_of(grant)
			if w.start_code != "" && (w.refused == "" || w.refused == start.process) {
				err := refusal_of(w.start_code)
				if w.refused_message != "" do err.message = w.refused_message
				return err
			}
			w.last_start = start
			if start.inputs_json != "" && strings.contains(start.inputs_json, "secret") && !w.inputs_ready do return refusal_of("inputs_missing")
			s := sim_find(w, start.session_id)
			if s != nil && start.run_seq < s.seq do return refusal_of("app_session_mismatch")
			if s != nil && start.run_seq == s.seq do return {} if s.live else refusal_of("app_run_ended")
			w.spawns += 1
			append(&w.order, strings.clone(start.process, heap))
			append(&w.starts, fmt.aprintf("%s@%s", start.process, start.target.bridge_id, allocator = heap))
			if start.app_run_id != "" do w.script_app[strings.clone(string(start.run_id), heap)] = strings.clone(string(start.app_run_id), heap)
			if s == nil {
				append(&w.sessions, Sim_Session{id = strings.clone(start.session_id, heap), run = strings.clone(string(start.run_id), heap), process = strings.clone(start.process, heap)})
				s = &w.sessions[len(w.sessions) - 1]
			}
			s.seq, s.live, s.healthy, s.killed, s.has_code = start.run_seq, true, w.unhealthy != start.process, false, false
			s.bridge = strings.clone(string(start.target.bridge_id), heap)
			s.port = 4000 + len(w.sessions)
			return domain.domain_error(.Bridge_Timeout, "no answer") if w.lose_start else {}
		},
		state = proc(ctx: rawptr, target: shells.App_Target, run_id: domain.App_Run_ID, expected: []shells.App_Session_State) -> (state: shells.App_Run_State, err: domain.Domain_Error) {
			w := (^World)(ctx)
			if err = link_error(w, target.bridge_id); err.code != .None do return
			list := make([dynamic]shells.App_Session_State, context.temp_allocator)
			for s in w.sessions {
				if s.run != string(run_id) || s.bridge != string(target.bridge_id) do continue
				append(&list, shells.App_Session_State{session_id = s.id, process = s.process, run_seq = s.seq, port = s.port, live = s.live, healthy = s.live && s.healthy, killed = s.killed, exit_code_set = s.has_code, exit_code = s.code})
			}
			registry_run := w.script_app[string(run_id)] or_else string(run_id)
			return {ok = true, grant = grant_of(w, target.bridge_id), sessions = list[:], registry_revision = w.held[fmt.tprintf("%s/%s", target.bridge_id, registry_run)]}, {}
		},
		stop = proc(ctx: rawptr, target: shells.App_Target, session_id: string, run_seq: int) -> domain.Domain_Error {
			w := (^World)(ctx)
			if err := link_error(w, target.bridge_id); err.code != .None do return err
			if s := sim_find(w, session_id); s != nil && s.live && s.bridge == string(target.bridge_id) do s.live, s.killed = false, true
			return {}
		},
		input = proc(ctx: rawptr, target: shells.App_Target, run_id: domain.App_Run_ID, sealed: string) -> domain.Domain_Error {
			w := (^World)(ctx)
			w.input_sent, w.inputs_ready = strings.clone(sealed), true
			return {}
		},
		registry = proc(ctx: rawptr, target: shells.App_Target, snapshot: contracts.App_Registry_Wire) -> (bool, domain.Domain_Error) {
			w := (^World)(ctx)
			heap := runtime.heap_allocator()
			if err := link_error(w, target.bridge_id); err.code != .None do return false, err
			if w.drop_pushes do return false, domain.domain_error(.Bridge_Timeout, "lost")
			text := ""
			for e in snapshot.services do text = fmt.aprintf("%s%s@%s:%s:%d ", text, e.service, e.bridge_id, e.state, e.generation, allocator = heap)
			append(&w.pushes, Sim_Push{strings.clone(string(target.bridge_id), heap), strings.clone(snapshot.run_id, heap), snapshot.revision, text})
			w.held[held_key(target.bridge_id, snapshot.run_id)] = snapshot.revision
			return true, {}
		},
		delete_volume = proc(ctx: rawptr, target: shells.App_Target, sealed: string) -> domain.Domain_Error {
			w := (^World)(ctx)
			if err := link_error(w, target.bridge_id); err.code != .None do return err
			if w.delete_code != "" do return refusal_of(w.delete_code)
			w.deleted = fmt.tprintf("%s %s %s", target.bridge_id, target.env_id, sealed)
			return {}
		},
		streams = proc(ctx: rawptr, target: shells.App_Target) -> domain.Domain_Error {
			w := (^World)(ctx)
			if w.no_streams[string(target.bridge_id)] do return {code = .Unprocessable_Entity, cause = shells.APP_BRIDGE_NO_STREAMS, message = "too old"}
			return {}
		},
	}
}

PACKAGE :: proc() -> Package {
	p: Package
	p.processes = make([]Package_Process, 2)
	p.processes[0] = {name = "web", role = "web", port = "http", restart = "on-failure", needs = list("api"), expose = true}
	p.processes[1] = {name = "api", role = "gpu", port = "tcp", restart = "on-failure"}
	p.scripts = make([]Package_Script, 3)
	p.scripts[0] = {name = "load", role = "web", timeout_seconds = 60, inputs = `[{"name":"title","type":"text","label":"Title","required":true},{"name":"token","type":"secret","label":"Token"}]`}
	p.scripts[1] = {name = "tidy", role = "web", stops_app = true}
	p.scripts[2] = {name = "report", role = "web", needs = list("api")}
	return p
}

list :: proc(names: ..string) -> []string {
	out := make([]string, len(names))
	copy(out, names)
	return out
}

// Everything else lives in the test's temp allocator.
open_world :: proc(t: ^testing.T, w: ^World) -> bool {
	opened: bool
	w.conn, opened, _ = sqlite.open(":memory:")
	if !testing.expect(t, opened) do return false
	migrated, _ := sqlite.run_migrations(&w.conn)
	if !testing.expect(t, migrated) do return false
	seeded := sqlite.exec(&w.conn, `
		INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at) VALUES ('prj','alice','A','a','/a','t','t');
		INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) VALUES ('brg_a','alice','t','t'),('brg_b','alice','t','t'),('brg_c','alice','t','t');`)
	if !testing.expect(t, seeded) do return false
	w.repos.apps = sqlite.new_app_repository(&w.impl, &w.conn)
	w.factory = sqlite.new_unit_of_work_factory(&w.factory_impl, &w.conn, &w.repos)
	w.clock = {ctx = w, now = proc(ctx: rawptr) -> string {
		start, _ := platform.parse_rfc3339_utc("2026-12-01T10:00:00Z")
		return platform.format_rfc3339_utc(time.time_add(start, time.Duration((^World)(ctx).seconds) * time.Second))
	}}
	w.ids = platform.real_id_generator()
	w.pkg = PACKAGE()
	w.order, w.sessions = make([dynamic]string, runtime.heap_allocator()), make([dynamic]Sim_Session, runtime.heap_allocator())
	heap := runtime.heap_allocator()
	w.pushes, w.held = make([dynamic]Sim_Push, heap), make(map[string]i64, heap)
	w.away, w.grants, w.elsewhere = make(map[string]string, heap), make(map[string]string, heap), make(map[string]Sim_Prepared, heap)
	w.no_streams, w.script_app = make(map[string]bool, heap), make(map[string]string, heap)
	w.asked, w.starts = make([dynamic]string, heap), make([dynamic]string, heap)
	hub_restart(w)

	uow, began, _ := iface.unit_of_work_begin(&w.factory)
	testing.expect(t, began)
	r := &uow.repos.apps
	now := platform.clock_now(&w.clock)
	ok(t, r.create(r.ctx, {app_id = "app", owner_user_id = "alice", project_id = "prj", slug = "photos", name = "Photos", manifest_path = ".ninjy/apps/photos.json", release_ref = "main", created_at = now, updated_at = now}))
	for name in domain.App_Env_Name {
		id := domain.App_Env_ID(domain.APP_ENV_NAMES[name])
		ok(t, r.env_create(r.ctx, {env_id = id, app_id = "app", owner_user_id = "alice", name = name, url_label = fmt.tprintf("label-%s", id), desired_changed_by = {.User, "alice"}, desired_changed_at = now, created_at = now}))
		ok(t, r.grant_set(r.ctx, {env_id = id, owner_user_id = "alice", bridge_id = "brg_a", updated_at = now}, true))
	}
	_, version_err := r.version_create(r.ctx, {version_id = "v1", app_id = "app", owner_user_id = "alice", source_ref = "main", commit_sha = SHA, manifest_hash = "hash", created_at = now})
	ok(t, version_err)
	ok(t, tx_commit(&uow))
	return true
}

close_world :: proc(w: ^World) {
	service_destroy(&w.svc)
	sqlite.close(&w.conn)
}

// hub_restart drops everything that is not in the database.
hub_restart :: proc(w: ^World) {
	service_destroy(&w.svc)
	w.svc = {factory = &w.factory, clock = &w.clock, ids = &w.ids, machine = sim_machine(w)}
}

ok :: proc(t: ^testing.T, err: domain.Domain_Error, loc := #caller_location) {
	testing.expectf(t, err.code == .None, "%v %s %s", err.code, err.cause, err.message, loc = loc)
}

start :: proc(t: ^testing.T, w: ^World, env: domain.App_Env_ID = "prod", loc := #caller_location) -> domain.App_Run_ID {
	run, err := start_app(&w.svc, OWNER, {env_id = env, version_id = "v1" if env == "prod" else ""})
	ok(t, err, loc)
	return run.run_id
}

// steps reconciles every open run n times, advancing the clock by two seconds each time.
steps :: proc(w: ^World, n := 1) {
	for _ in 0 ..< n {
		uow, _, _ := iface.unit_of_work_begin(&w.factory)
		runs, _ := uow.repos.apps.run_list_open(uow.repos.apps.ctx, 100)
		tx_end(&uow)
		for run in runs do reconcile_run(&w.svc, run.owner_user_id, run.run_id)
		w.seconds += 2
	}
}

expect :: proc(t: ^testing.T, w: ^World, id: domain.App_Run_ID, status: domain.App_Run_Status, reason := "", detail := "", loc := #caller_location) -> domain.App_Run {
	run, _, err := get_run(&w.svc, OWNER, id)
	ok(t, err, loc)
	testing.expectf(t, run.status == status && run.reason == reason && (detail == "" || run.reason_detail == detail), "got %v %q %q, wanted %v %q %q", run.status, run.reason, run.reason_detail, status, reason, detail, loc = loc)
	return run
}

process :: proc(w: ^World, id: domain.App_Run_ID, name: string) -> domain.App_Process {
	_, processes, _ := get_run(&w.svc, OWNER, id)
	for p in processes do if p.name == name do return p
	return {}
}

running :: proc(t: ^testing.T, w: ^World, env: domain.App_Env_ID = "prod", loc := #caller_location) -> domain.App_Run_ID {
	id := start(t, w, env, loc)
	steps(w, 8)
	expect(t, w, id, .Running, loc = loc)
	return id
}

@(test)
test_run_lifecycle :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	agent := contracts.Auth_Context{kind = .Instance_Token, user_id = "alice", agent_instance_id = "inst_1"}
	run, err := start_app(&w.svc, agent, {env_id = "prod", version_id = "v1"})
	ok(t, err)
	expect(t, &w, run.run_id, .Preparing)
	again, again_err := start_app(&w.svc, OWNER, {env_id = "prod", version_id = "v1"})
	ok(t, again_err)
	testing.expect_value(t, again.run_id, run.run_id)
	steps(&w)
	expect(t, &w, run.run_id, .Preparing, REASON_PREPARING)
	steps(&w, 2)
	expect(t, &w, run.run_id, .Starting)
	steps(&w)
	testing.expect(t, len(w.order) == 1 && w.order[0] == "api") // web needs api
	steps(&w, 4)
	got := expect(t, &w, run.run_id, .Running)
	testing.expect(t, len(w.order) == 2 && w.order[1] == "web" && w.prepares == 1)
	testing.expect(t, got.started_by == {.Agent, "inst_1"} && got.bridge_id == "brg_a" && got.started_at != "")

	uow, _, _ := iface.unit_of_work_begin(&w.factory)
	endpoints, _ := uow.repos.apps.endpoint_list(uow.repos.apps.ctx, "alice", run.run_id)
	tx_end(&uow)
	testing.expect(t, len(endpoints) == 2 && endpoints[0].service == "api" && endpoints[0].protocol == .TCP && endpoints[0].generation == 1 && endpoints[0].port == 4001)

	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)
	got = expect(t, &w, run.run_id, .Stopped)
	testing.expect(t, sim_live(&w) == 0 && got.finished_at != "" && got.stopped_by == {.User, "alice"})
	uow, _, _ = iface.unit_of_work_begin(&w.factory)
	env, _ := uow.repos.apps.env_get(uow.repos.apps.ctx, "alice", "prod")
	tx_end(&uow)
	testing.expect(t, env.desired_state == .Stopped && env.desired_changed_by == {.User, "alice"})

	// Starting again is a new run with new sessions, once the old one is gone.
	second := running(t, &w)
	testing.expect(t, second != run.run_id && sim_live(&w) == 2 && w.spawns == 4)
	// A run that failed is stopped by stop as well, and the newest start waits for it.
	ok(t, stop_run(&w.svc, OWNER, second))
	third := start(t, &w)
	uow, _, _ = iface.unit_of_work_begin(&w.factory)
	open, _ := uow.repos.apps.run_list_open(uow.repos.apps.ctx, 10)
	tx_end(&uow)
	testing.expect_value(t, len(open), 2)
	reconcile_run(&w.svc, "alice", third)
	expect(t, &w, third, .Preparing, REASON_WAITING_PREVIOUS)
	steps(&w, 12)
	expect(t, &w, third, .Running)
}

@(test)
test_run_survives_offline_and_restarts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	w.offline = true
	id := start(t, &w)
	steps(&w, 2)
	expect(t, &w, id, .Preparing, REASON_BRIDGE_OFFLINE)
	hub_restart(&w)
	w.offline = false
	steps(&w, 3)
	// A reply is lost and the Hub restarts between the start and its answer: one process all the same.
	w.lose_start = true
	steps(&w)
	testing.expect(t, w.spawns == 1 && process(&w, id, "api").started_at == "")
	hub_restart(&w)
	steps(&w, 2)
	w.lose_start = false
	steps(&w, 6)
	expect(t, &w, id, .Running)
	testing.expect(t, w.spawns == 2 && process(&w, id, "api").generation == 1 && process(&w, id, "api").restart_count == 0)

	// The bridge goes away and comes back with its processes: nothing is started.
	w.offline = true
	steps(&w, 2)
	expect(t, &w, id, .Degraded, REASON_BRIDGE_OFFLINE)
	w.offline, w.reconciling = false, true
	steps(&w, 2)
	expect(t, &w, id, .Degraded, "bridge_reconciling")
	w.reconciling = false
	steps(&w, 2)
	expect(t, &w, id, .Running)
	testing.expect_value(t, w.spawns, 2)
	// The machine rebooted: everything is gone, and everything is started once more.
	clear(&w.sessions)
	steps(&w, 10)
	expect(t, &w, id, .Running)
	testing.expect(t, w.spawns == 4 && sim_live(&w) == 2 && process(&w, id, "api").generation == 2)
	// Only one of them is gone.
	sim_named(&w, "api").live = false
	steps(&w, 8)
	testing.expect(t, w.spawns == 5 && sim_live(&w) == 2)

	// Stop is durable too, and needs no grant.
	w.offline = true
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 2)
	expect(t, &w, id, .Stopping, REASON_BRIDGE_OFFLINE)
	hub_restart(&w)
	w.offline, w.grant = false, "grant_missing"
	steps(&w, 3)
	expect(t, &w, id, .Stopped)
	testing.expect_value(t, sim_live(&w), 0)

	// Stopped while a start was never answered: the late process is stopped as well.
	w.grant = ""
	id = start(t, &w)
	steps(&w, 3)
	w.lose_start = true
	steps(&w)
	ok(t, stop_run(&w.svc, OWNER, id))
	steps(&w, 3)
	expect(t, &w, id, .Stopped)
	testing.expect_value(t, sim_live(&w), 0)

	// A removed bridge cannot hold a run open for ever.
	w.lose_start = false
	id = running(t, &w)
	w.svc.machine.state = proc(ctx: rawptr, target: shells.App_Target, run_id: domain.App_Run_ID, expected: []shells.App_Session_State) -> (shells.App_Run_State, domain.Domain_Error) {
		return {}, refusal_of(shells.APP_BRIDGE_MISSING)
	}
	steps(&w)
	expect(t, &w, id, .Degraded, shells.APP_BRIDGE_MISSING)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 2)
	expect(t, &w, id, .Stopped)
}

@(test)
test_run_health_and_restarts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)

	// Never healthy: the start fails, and nothing is left behind.
	w.unhealthy = "web"
	id := start(t, &w)
	steps(&w, 8)
	expect(t, &w, id, .Starting)
	w.seconds += HEALTH_TIMEOUT_SECONDS
	steps(&w, 3)
	run := expect(t, &w, id, .Failed, REASON_HEALTH_TIMEOUT, "web")
	testing.expect(t, sim_live(&w) == 0 && run.finished_at != "")

	// Degraded while unhealthy, running again by itself.
	w.unhealthy = ""
	id = running(t, &w)
	for &s in w.sessions do if s.live && s.process == "web" do s.healthy = false
	steps(&w)
	expect(t, &w, id, .Degraded, REASON_UNHEALTHY, "web")
	for &s in w.sessions do if s.live do s.healthy = true
	steps(&w)
	expect(t, &w, id, .Running)
	testing.expect_value(t, process(&w, id, "web").restart_count, 0)
	// Unhealthy for long: restarted.
	for &s in w.sessions do if s.live && s.process == "web" do s.healthy = false
	steps(&w)
	w.seconds += UNHEALTHY_SECONDS
	steps(&w, 6)
	expect(t, &w, id, .Running)
	testing.expect_value(t, process(&w, id, "web").restart_count, 1)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)

	// A crash loop: restarts with a growing delay, then the budget is spent and everything stops.
	clear(&w.sessions)
	id = running(t, &w)
	before := w.spawns
	crash :: proc(w: ^World) {
		for &s in w.sessions do if s.live && s.process == "api" do s.live, s.has_code, s.code = false, true, 3
	}
	seen_degraded := false
	for _ in 0 ..< 80 {
		crash(&w)
		steps(&w)
		run, _, _ = get_run(&w.svc, OWNER, id)
		seen_degraded ||= run.status == .Degraded && run.reason == REASON_RESTARTING
	}
	run = expect(t, &w, id, .Failed, REASON_RESTART_BUDGET, "api")
	testing.expect(t, seen_degraded && w.spawns - before == RESTART_MAX && sim_live(&w) == 0 && run.finished_at != "")
	testing.expect_value(t, process(&w, id, "api").exit_code, 3)

	// A crash now and then is not a crash loop.
	clear(&w.sessions)
	id = running(t, &w)
	for _ in 0 ..< 8 {
		w.seconds += RESTART_STABLE_SECONDS + 10
		crash(&w)
		steps(&w, 6)
	}
	expect(t, &w, id, .Running)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)

	// Policies: never fails the run, a clean exit ends the process, always starts it again.
	clear(&w.sessions)
	w.pkg.processes[1].restart = "never"
	id = running(t, &w)
	sim_exit(&w, "api", 1)
	steps(&w, 3)
	expect(t, &w, id, .Failed, REASON_PROCESS_FAILED, "api")
	clear(&w.sessions)
	id = running(t, &w)
	sim_exit(&w, "api", 0)
	steps(&w)
	expect(t, &w, id, .Running)
	sim_exit(&w, "web", 0)
	steps(&w)
	expect(t, &w, id, .Stopped)
	clear(&w.sessions)
	w.pkg.processes[1].restart = "always"
	id = running(t, &w)
	sim_exit(&w, "api", 0)
	steps(&w, 5)
	testing.expect(t, process(&w, id, "api").generation == 2 && sim_live(&w) == 2)
	// A port that was taken is an attempt of that process. Its budget spent, a process that must always
	// run waits for the slow retry instead of failing the run (test_infra_refusals_and_slow_restarts).
	sim_exit(&w, "api", 0)
	w.start_code = "app_port_in_use"
	steps(&w, 60)
	expect(t, &w, id, .Degraded, REASON_RESTART_BUDGET, "api")
	testing.expect_value(t, process(&w, id, "api").restart_count, RESTART_MAX)
}

// REQ-HP-7: a start the bridge's own hosting refused (spawn collision, pty-host unreachable, bridge
// reconciling) started nothing: the run waits, and no restart is spent however long it lasts. A process
// that must always run is tried again every RESTART_SLOW_SECONDS once its budget is spent, never sooner.
@(test)
test_infra_refusals_and_slow_restarts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)

	id := running(t, &w)
	spawns := w.spawns
	for code in ([]string{"spawn_collision", "pty_host_unreachable", "bridge_reconciling"}) {
		w.start_code = code
		sim_exit(&w, "api", 1)
		steps(&w, 40)
		expect(t, &w, id, .Degraded, code, "api")
		testing.expect_value(t, process(&w, id, "api").restart_count, 0)
	}
	testing.expect_value(t, w.spawns, spawns)
	// Once the bridge takes it, that one restart counts.
	w.start_code = ""
	steps(&w, 4)
	expect(t, &w, id, .Running)
	testing.expect_value(t, process(&w, id, "api").restart_count, 1)
	testing.expect_value(t, w.spawns, spawns + 1)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)

	// restart: always, crashing: the budget is spent, the run stays open and degraded.
	clear(&w.sessions)
	w.pkg.processes[1].restart = "always"
	id = running(t, &w)
	crash :: proc(w: ^World) {
		for &s in w.sessions do if s.live && s.process == "api" do s.live, s.has_code, s.code = false, true, 3
	}
	for _ in 0 ..< 80 {
		crash(&w)
		steps(&w)
	}
	expect(t, &w, id, .Degraded, REASON_RESTART_BUDGET, "api")
	testing.expect_value(t, process(&w, id, "api").restart_count, RESTART_MAX)
	// Waiting is no hot loop: nothing is sent, and the run is looked at on the slow cadence.
	spawns = w.spawns
	testing.expect_value(t, reconcile_run(&w.svc, "alice", id), Next.Later)
	steps(&w, 10)
	testing.expect_value(t, w.spawns, spawns)
	// Tried again on the slow schedule: each time once, and not sooner.
	w.seconds += RESTART_SLOW_SECONDS
	steps(&w, 2)
	expect(t, &w, id, .Running)
	testing.expect_value(t, w.spawns, spawns + 1)
	for round in 2 ..= 3 {
		crash(&w)
		steps(&w, 2)
		expect(t, &w, id, .Degraded, REASON_RESTART_BUDGET, "api")
		w.seconds += RESTART_SLOW_SECONDS - 60
		steps(&w, 2)
		testing.expectf(t, w.spawns == spawns + round - 1, "round %d: retried early (%d spawns)", round, w.spawns - spawns)
		w.seconds += 60
		steps(&w, 2)
		expect(t, &w, id, .Running)
		testing.expectf(t, w.spawns == spawns + round, "round %d: %d spawns", round, w.spawns - spawns)
	}
	// Up long enough after a slow retry: the whole budget is back.
	w.seconds += RESTART_STABLE_SECONDS
	crash(&w)
	steps(&w, 4)
	expect(t, &w, id, .Running)
	testing.expect_value(t, process(&w, id, "api").restart_count, 1)
}

last_push :: proc(w: ^World, run: domain.App_Run_ID, bridge := "brg_a") -> (found: Sim_Push) {
	for p in w.pushes do if p.run == string(run) && p.bridge == bridge do found = p
	return
}

// The registry follows what the bridge reports after its health checks: ready while a process runs
// healthy, gone once it ends, restarts or stops. Each bridge of the run gets the snapshot, and no other.
@(test)
test_registry_follows_health_and_reaches_the_run_bridges :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	id := running(t, &w)
	push := last_push(&w, id)
	testing.expectf(t, push.revision > 0 && push.services == "api@brg_a:ready:1 web@brg_a:ready:1 ", "%v", push)
	// Steady: nothing is sent again.
	n := len(w.pushes)
	steps(&w, 3)
	testing.expect_value(t, len(w.pushes), n)

	// A crash retracts api; its restart brings it back as the next generation.
	sim_exit(&w, "api", 3)
	steps(&w)
	testing.expectf(t, last_push(&w, id).services == "api@brg_a:gone:1 web@brg_a:ready:1 ", "%v", last_push(&w, id))
	steps(&w, 6)
	expect(t, &w, id, .Running)
	testing.expectf(t, last_push(&w, id).services == "api@brg_a:ready:2 web@brg_a:ready:1 ", "%v", last_push(&w, id))

	// Unhealthy is gone until healthy again.
	for &s in w.sessions do if s.live && s.process == "web" do s.healthy = false
	steps(&w)
	testing.expectf(t, last_push(&w, id).services == "api@brg_a:ready:2 web@brg_a:gone:1 ", "%v", last_push(&w, id))
	for &s in w.sessions do if s.live do s.healthy = true
	steps(&w)
	testing.expectf(t, last_push(&w, id).services == "api@brg_a:ready:2 web@brg_a:ready:1 ", "%v", last_push(&w, id))

	// A lost snapshot is sent again: the bridge reports the older revision it holds.
	w.drop_pushes = true
	for &s in w.sessions do if s.live && s.process == "web" do s.healthy = false
	steps(&w)
	w.drop_pushes = false
	revision := last_push(&w, id).revision
	steps(&w)
	push = last_push(&w, id)
	testing.expectf(t, push.revision > revision && push.services == "api@brg_a:ready:2 web@brg_a:gone:1 ", "%v", push)
	for &s in w.sessions do if s.live do s.healthy = true
	steps(&w)

	// Another run of the environment has its own registry, sent only to its own bridges: api of the
	// prod run is placed on brg_b (as B3 will allow), the dev run stays on brg_a.
	dev := running(t, &w, "dev")
	testing.expect(t, sqlite.exec(&w.conn, fmt.tprintf("UPDATE app_processes SET bridge_id='brg_b' WHERE run_id='%s' AND name='api';", id)))
	sim_exit(&w, "api", 1) // both start again, api now on brg_b
	sim_exit(&w, "web", 1)
	steps(&w, 8)
	expect(t, &w, id, .Running)
	for s in w.sessions do if s.run == string(dev) do testing.expect(t, s.live)
	on_b := last_push(&w, id, "brg_b")
	testing.expectf(t, on_b.revision == last_push(&w, id).revision && on_b.services == "api@brg_b:ready:3 web@brg_a:ready:2 ", "%v", on_b)
	for p in w.pushes {
		testing.expectf(t, p.bridge == "brg_a" || p.bridge == "brg_b", "pushed to %s", p.bridge)
		if p.run == string(dev) do testing.expectf(t, p.bridge == "brg_a", "the dev run's registry went to %s", p.bridge)
		if p.bridge == "brg_b" do testing.expectf(t, p.run == string(id), "brg_b got the registry of run %s", p.run)
	}
	// web's restart named api as a need on another machine.
	testing.expect(t, w.last_start.process == "web" && len(w.last_start.remote_needs) == 1 && w.last_start.remote_needs[0] == {"api", "tcp"})

	// Stopping retracts everything, and every bridge of the run hears it.
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)
	expect(t, &w, id, .Stopped)
	for bridge in ([]string{"brg_a", "brg_b"}) {
		push = last_push(&w, id, bridge)
		testing.expectf(t, !strings.contains(push.services, "ready"), "%s: %v", bridge, push)
	}
}

// One machine: no process is told of a remote need, as in 1a.
@(test)
test_registry_one_machine_has_no_remote_needs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	_ = running(t, &w)
	testing.expect(t, w.last_start.process == "web" && len(w.last_start.remote_needs) == 0)
}

@(test)
test_run_blocked_by_the_grant :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	blocks := []string{"grant_missing", "grant_mismatch", "grant_unreadable", "vault_locked", "commit_not_published"}
	// Before the code is prepared.
	id := start(t, &w)
	for code in blocks {
		w.grant = code
		steps(&w, 5)
		expect(t, &w, id, .Preparing, code)
	}
	// A preparation that the grant ended, and one that failed by itself.
	w.grant, w.prepare_error = "", "grant_changed"
	steps(&w, 4)
	run, _, _ := get_run(&w.svc, OWNER, id)
	testing.expect(t, run.status == .Preparing && (run.reason == "grant_changed" || run.reason == REASON_PREPARING), run.reason)
	w.prepare_error = ""
	steps(&w, 10)
	expect(t, &w, id, .Running)

	// Revoked while running: the app runs on and says why a start would be refused.
	for code in blocks {
		w.grant = code
		steps(&w, 2)
		expect(t, &w, id, .Running, code)
		// A crash then waits. It is no crash loop, however long it takes.
		sim_exit(&w, "web", 1)
		steps(&w, 40)
		expect(t, &w, id, .Degraded, code, "web")
		testing.expect(t, process(&w, id, "web").restart_count <= 1 && sim_live(&w) == 1)
		w.grant = ""
		steps(&w, 4)
		expect(t, &w, id, .Running)
		w.seconds += RESTART_STABLE_SECONDS
	}
	// Replaced: the commit is prepared again under the new grant, then it goes on.
	w.prepared, w.start_code = false, "app_not_prepared"
	prepares := w.prepares
	sim_exit(&w, "web", 1)
	steps(&w, 3)
	expect(t, &w, id, .Preparing, REASON_PREPARING)
	w.start_code = ""
	steps(&w, 8)
	expect(t, &w, id, .Running)
	testing.expect(t, w.prepares == prepares + 1 && sim_live(&w) == 2)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)

	// A build failure is a failure, and a new start tries again.
	w.prepared, w.prepare_error = false, "build_failed"
	id = start(t, &w)
	steps(&w, 4)
	expect(t, &w, id, .Failed, "build_failed", "it failed")
	w.prepare_error = ""
	running(t, &w)
}

@(test)
test_run_refusals :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	// A declared secret without a value: at first when the package is known, then at once.
	w.pkg.processes[1].secrets = list("API_KEY")
	id := start(t, &w)
	steps(&w, 4)
	expect(t, &w, id, .Failed, REASON_SECRET_MISSING, "API_KEY")
	_, err := start_app(&w.svc, OWNER, {env_id = "prod", version_id = "v1"})
	testing.expect(t, err.cause == REASON_SECRET_MISSING && strings.contains(err.message, "API_KEY") && w.spawns == 0, err.message)
	_, secret_err := put_secret(&w.svc, OWNER, "prod", "API_KEY", SEALED_1)
	ok(t, secret_err)
	id = running(t, &w)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)

	// A version whose manifest is not the recorded one, a missing version, and no machine at all.
	_, err = start_app(&w.svc, OWNER, {env_id = "prod"})
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	uow, _, _ := iface.unit_of_work_begin(&w.factory)
	r := &uow.repos.apps
	_, version_err := r.version_create(r.ctx, {version_id = "v2", app_id = "app", owner_user_id = "alice", commit_sha = SHA, manifest_hash = "other", created_at = "t"})
	ok(t, version_err)
	ok(t, r.grant_set(r.ctx, {env_id = "dev", owner_user_id = "alice", bridge_id = "brg_a", updated_at = "t"}, false))
	ok(t, tx_commit(&uow))
	run, run_err := start_app(&w.svc, OWNER, {env_id = "prod", version_id = "v2"})
	ok(t, run_err)
	steps(&w, 4)
	expect(t, &w, run.run_id, .Failed, REASON_MANIFEST_CHANGED)
	_, err = start_app(&w.svc, OWNER, {env_id = "dev"})
	testing.expect_value(t, err.cause, "no_machine")
}

@(test)
test_prod_and_dev_run_side_by_side :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	prod, dev := running(t, &w), running(t, &w, "dev")
	testing.expect(t, prod != dev && sim_live(&w) == 4)
	run := expect(t, &w, dev, .Running)
	testing.expect(t, run.source == .Dev && run.commit_sha == SHA && run.version_id == "") // resolved by the bridge
	uow, _, _ := iface.unit_of_work_begin(&w.factory)
	envs, _ := uow.repos.apps.env_list(uow.repos.apps.ctx, "alice", "app")
	tx_end(&uow)
	testing.expect(t, len(envs) == 2 && envs[0].url_label != envs[1].url_label)
	ok(t, stop_app(&w.svc, OWNER, "dev"))
	steps(&w, 3)
	expect(t, &w, dev, .Stopped)
	expect(t, &w, prod, .Running)
	testing.expect_value(t, sim_live(&w), 2)
}

script :: proc(t: ^testing.T, w: ^World, name: string, inputs := "", loc := #caller_location) -> domain.App_Run_ID {
	run, err := start_script(&w.svc, OWNER, {env_id = "prod", script = name, inputs_json = inputs, version_id = "v1"})
	ok(t, err, loc)
	return run.run_id
}

script_refused :: proc(t: ^testing.T, w: ^World, name, cause: string, inputs := "", loc := #caller_location) {
	_, err := start_script(&w.svc, OWNER, {env_id = "prod", script = name, inputs_json = inputs, version_id = "v1"})
	testing.expectf(t, err.code != .None && err.cause == cause, "got %v %q %s", err.code, err.cause, err.message, loc = loc)
}

@(test)
test_script_runs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	script_refused(t, &w, "load", "not_prepared")
	app := running(t, &w)
	script_refused(t, &w, "nope", "")

	// Inputs are validated before anything is stored, and a secret never comes with them.
	script_refused(t, &w, "load", "inputs_invalid", `{}`)
	script_refused(t, &w, "load", "inputs_invalid", `{"title":"x","other":"y"}`)
	script_refused(t, &w, "load", "inputs_invalid", `{"title":"x","token":"hunter2"}`)
	history, _ := list_runs(&w.svc, OWNER, "prod", 0)
	testing.expect_value(t, len(history), 1)

	// Success: the app runs on, the history has inputs and exit code.
	id := script(t, &w, "load", `{"title":"Holiday"}`)
	steps(&w, 4)
	run := expect(t, &w, id, .Running)
	testing.expect(t, w.last_start.process == "load" && w.last_start.inputs_json == `{"title":"Holiday"}` && run.version_id == "v1" && run.env_id == "prod")
	session, log_err := run_log_session(&w.svc, OWNER, id, "")
	testing.expect(t, log_err.code == .None && sim_find(&w, session).process == "load")
	sim_exit(&w, "load", 0)
	steps(&w)
	run = expect(t, &w, id, .Stopped)
	testing.expect(t, run.exit_code == 0 && run.inputs_json == `{"title":"Holiday"}` && run.finished_at != "" && run.started_by == {.User, "alice"})
	expect(t, &w, app, .Running)
	history, _ = list_runs(&w.svc, OWNER, "prod", 0)
	testing.expect_value(t, len(history), 2)

	// A failing script is not restarted.
	clear(&w.sessions)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)
	id = script(t, &w, "load", `{"title":"x"}`)
	steps(&w, 5)
	spawns := w.spawns
	sim_exit(&w, "load", 7)
	steps(&w, 4)
	run = expect(t, &w, id, .Failed, REASON_EXIT_CODE, "7")
	testing.expect(t, run.exit_code == 7 && w.spawns == spawns)

	// Timeout, on the bridge and by the Hub, and Stop.
	for late in ([]int{60, 60 + TIMEOUT_GRACE_SECONDS}) {
		clear(&w.sessions)
		id = script(t, &w, "load", `{"title":"x"}`)
		steps(&w, 5)
		w.seconds += late
		if late == 60 do sim_named(&w, "load").live, sim_named(&w, "load").killed = false, true
		steps(&w, 4)
		expect(t, &w, id, .Failed, REASON_TIMEOUT)
		testing.expect_value(t, sim_live(&w), 0)
	}
	clear(&w.sessions)
	id = script(t, &w, "load", `{"title":"x"}`)
	steps(&w, 5)
	ok(t, stop_run(&w.svc, OWNER, id))
	steps(&w, 3)
	run = expect(t, &w, id, .Stopped)
	testing.expect(t, run.exit_code == nil && run.stopped_by == {.User, "alice"} && sim_live(&w) == 0)

	// At most once: a script whose end nobody saw is lost, not run again.
	clear(&w.sessions)
	id = script(t, &w, "load", `{"title":"x"}`)
	steps(&w, 5)
	spawns = w.spawns
	clear(&w.sessions)
	w.start_code = "app_run_ended"
	steps(&w, 4)
	expect(t, &w, id, .Failed, REASON_LOST)
	testing.expect_value(t, w.spawns, spawns)
	w.start_code = ""

	// Blocked by the grant, then it goes on.
	id = script(t, &w, "load", `{"title":"x"}`)
	w.grant = "vault_locked"
	steps(&w, 6)
	expect(t, &w, id, .Preparing, "vault_locked")
	w.grant = ""
	steps(&w, 5)
	expect(t, &w, id, .Running)
}

// A secret input is passed on sealed, and nothing of it is stored.
@(test)
test_script_secret_inputs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	running(t, &w)
	id := script(t, &w, "load", `{"title":"x","token":{"secret":true}}`)
	steps(&w, 5)
	expect(t, &w, id, .Starting, REASON_INPUTS_MISSING)
	testing.expect_value(t, put_run_input(&w.svc, OWNER, id, "hunter2").code, domain.Error_Code.Validation_Failed) // not sealed
	ok(t, put_run_input(&w.svc, OWNER, id, "vault:v2:SEALEDTOKEN"))
	testing.expect_value(t, w.input_sent, "vault:v2:SEALEDTOKEN")
	hub_restart(&w) // the Hub holds nothing that a restart could lose
	steps(&w, 3)
	run := expect(t, &w, id, .Running)
	testing.expect_value(t, run.inputs_json, `{"title":"x","token":{"secret":true}}`)
	dump := database_bytes(t, &w)
	testing.expect(t, strings.contains(dump, `"title":"x"`) && !strings.contains(dump, "SEALEDTOKEN") && !strings.contains(dump, "hunter2"))
	sim_exit(&w, "load", 0)
	steps(&w, 2)
	testing.expect_value(t, put_run_input(&w.svc, OWNER, id, "vault:v2:X").code, domain.Error_Code.Conflict)

	// Inputs that never come end the run.
	w.inputs_ready = false
	clear(&w.sessions)
	id = script(t, &w, "load", `{"title":"x","token":{"secret":true}}`)
	steps(&w, 5)
	w.seconds += INPUTS_WAIT_SECONDS
	steps(&w, 3)
	expect(t, &w, id, .Failed, REASON_INPUTS_MISSING)
}

// database_bytes is the whole database as one text. Tests run in parallel: one file per world.
database_bytes :: proc(t: ^testing.T, w: ^World) -> string {
	path := fmt.tprintf("%s/.cache/heimdall-tests/apps-dump-%d-%p.db", os.get_env("HOME", context.temp_allocator), os.get_pid(), w)
	_ = os.remove(path)
	defer _ = os.remove(path)
	testing.expect(t, sqlite.exec(&w.conn, fmt.tprintf("VACUUM INTO '%s';", path)))
	bytes, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil)
	return string(bytes)
}

@(test)
test_scripts_and_the_app :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	app := running(t, &w)

	// The app's own volume: the script waits for nobody, it is refused with the reason.
	script_refused(t, &w, "tidy", REASON_VOLUME_IN_USE)
	// A script that needs a process gets the app's run.
	id := script(t, &w, "report")
	steps(&w, 4)
	expect(t, &w, id, .Running)
	testing.expect_value(t, w.last_start.app_run_id, app)
	// Another version than the running app's is refused; none given means the app's.
	uow, _, _ := iface.unit_of_work_begin(&w.factory)
	r := &uow.repos.apps
	_, version_err := r.version_create(r.ctx, {version_id = "v2", app_id = "app", owner_user_id = "alice", commit_sha = SHA, manifest_hash = "hash", created_at = "t"})
	ok(t, version_err)
	ok(t, tx_commit(&uow))
	_, err := start_script(&w.svc, OWNER, {env_id = "prod", script = "report", version_id = "v2"})
	testing.expect_value(t, err.cause, "other_version")
	run, run_err := start_script(&w.svc, OWNER, {env_id = "prod", script = "report"})
	ok(t, run_err)
	testing.expect_value(t, run.version_id, domain.App_Version_ID("v1"))
	_, err = start_app(&w.svc, OWNER, {env_id = "prod", version_id = "v2"})
	testing.expect_value(t, err.cause, "already_running")

	// Stopping the app leaves its scripts alone.
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)
	expect(t, &w, app, .Stopped)
	expect(t, &w, id, .Running)
	script_refused(t, &w, "report", REASON_NEEDS_APP)
	sim_exit(&w, "report", 0)

	// The reverse: while the script uses the volume, the app is refused, then starts.
	tidy := script(t, &w, "tidy")
	steps(&w, 4)
	expect(t, &w, tidy, .Running)
	_, err = start_app(&w.svc, OWNER, {env_id = "prod", version_id = "v1"})
	testing.expect(t, err.cause == REASON_VOLUME_IN_USE && strings.contains(err.message, "tidy"), err.message)
	sim_exit(&w, "tidy", 0)
	steps(&w, 2)
	running(t, &w)

	// The bridge's own refusal blocks, and the run goes on when the volume is free.
	dev := start(t, &w, "dev")
	w.start_code, w.refused = REASON_VOLUME_IN_USE, "api"
	steps(&w, 6)
	expect(t, &w, dev, .Starting, REASON_VOLUME_IN_USE, "api")
	w.start_code = ""
	steps(&w, 6)
	expect(t, &w, dev, .Running)
}

// ── Data ────────────────────────────────────────────────────────────────────

// Complete tokens; the Hub never looks inside.
SEALED_1 :: "vault:v2:0900000000000000:e1:QUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFB"
SEALED_2 :: "vault:v2:0900000000000000:e1:QkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJC"
SEALED_REF :: "vault:v2:0900000000000000:e1:Q0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0ND"

secret_of :: proc(t: ^testing.T, w: ^World, name: string, env: domain.App_Env_ID = "prod") -> Secret_Info {
	rows, err := list_secrets(&w.svc, OWNER, env)
	ok(t, err)
	for row in rows do if row.name == name do return row
	return {}
}

// Versions, write-only, reported by name before start, and recorded per run.
@(test)
test_secrets :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	w.pkg.processes[0].secrets = list("API_KEY", "DB_URL")
	w.pkg.processes[1].secrets = list("API_KEY")
	w.pkg.scripts[2].secrets = list("REPORT_KEY")
	id := start(t, &w)
	steps(&w, 4)
	expect(t, &w, id, .Failed, REASON_SECRET_MISSING, "API_KEY, DB_URL") // every one, by name
	_, err := start_app(&w.svc, OWNER, {env_id = "prod", version_id = "v1"})
	testing.expect(t, err.cause == REASON_SECRET_MISSING && strings.contains(err.message, "API_KEY, DB_URL") && w.spawns == 0, err.message)

	// Only sealed values under usable names.
	for bad in ([][2]string{{"API_KEY", "hunter2"}, {"API_KEY", ""}, {"API_KEY", "vault:v2:x"}, {"api", SEALED_1}, {"LD_PRELOAD", SEALED_1}, {"PATH", SEALED_1}, {"", SEALED_1}}) {
		_, err = put_secret(&w.svc, OWNER, "prod", bad[0], bad[1])
		testing.expect(t, err.code == .Validation_Failed && !strings.contains(err.message, "hunter2"), bad[0])
	}
	_, err = put_secret(&w.svc, OWNER, "prod", "API_KEY", strings.concatenate({SEALED_1, strings.repeat("QUFB", 20_000)}))
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	agent := contracts.Auth_Context{kind = .Instance_Token, user_id = "alice", agent_instance_id = "inst_1"}
	info, put_err := put_secret(&w.svc, agent, "prod", "API_KEY", SEALED_1)
	ok(t, put_err)
	testing.expect(t, info.version == 1 && info.set && info.changed_by == {.Agent, "inst_1"})
	// dev has its own.
	testing.expect(t, secret_of(t, &w, "API_KEY", "dev").version == 0)
	_, err = put_secret(&w.svc, OWNER, "prod", "DB_URL", SEALED_2)
	ok(t, err)
	app := running(t, &w)
	testing.expect(t, w.last_start.process == "web" && len(w.last_start.secrets) == 2 && w.last_start.secrets[0] == {"API_KEY", SEALED_1, ""})
	_, err = start_script(&w.svc, OWNER, {env_id = "prod", script = "report"})
	testing.expect(t, err.cause == REASON_SECRET_MISSING && strings.contains(err.message, "REPORT_KEY"), err.message) // a script's own

	// A new value is the next version, and the old ciphertext is gone. A running app keeps what it has;
	// its next start gets the new one, and the run knows both.
	info, put_err = put_secret(&w.svc, OWNER, "prod", "API_KEY", SEALED_2)
	testing.expect(t, put_err.code == .None && info.version == 2)
	testing.expect(t, !strings.contains(database_bytes(t, &w), SEALED_1))
	sim_exit(&w, "api", 1)
	steps(&w, 6)
	expect(t, &w, app, .Running)
	used, used_err := list_run_secrets(&w.svc, OWNER, app)
	ok(t, used_err)
	testing.expect(t, len(used) == 3 && used[0].name == "API_KEY" && used[0].version == 1 && used[1].version == 2 && used[2].name == "DB_URL")
	// Nothing that is shown holds ciphertext.
	rows, _ := list_secrets(&w.svc, OWNER, "prod")
	run, processes, _ := get_run(&w.svc, OWNER, app)
	for text in ([]string{fmt.tprint(rows), fmt.tprint(info), fmt.tprint(used), fmt.tprint(run), fmt.tprint(processes)}) do testing.expect(t, !strings.contains(text, "vault:"), text)

	// Removed: a restart waits with the name, does not fail, and goes on once it is set again.
	info, put_err = remove_secret(&w.svc, OWNER, "prod", "API_KEY")
	testing.expect(t, put_err.code == .None && info.version == 3 && !info.set)
	_, err = remove_secret(&w.svc, OWNER, "prod", "NEVER")
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	w.seconds += RESTART_STABLE_SECONDS
	sim_exit(&w, "api", 1)
	steps(&w, 20)
	expect(t, &w, app, .Degraded, REASON_SECRET_MISSING, "API_KEY")
	info, put_err = put_secret(&w.svc, OWNER, "prod", "API_KEY", SEALED_1)
	testing.expect(t, put_err.code == .None && info.version == 4)
	steps(&w, 6)
	expect(t, &w, app, .Running)

	// What the bridge cannot open blocks, and says which.
	w.start_code, w.refused_message = REASON_SECRET_LOCKED, "API_KEY: A secret is sealed with a vault key this bridge does not hold."
	w.seconds += RESTART_STABLE_SECONDS
	sim_exit(&w, "api", 1)
	steps(&w, 6)
	expect(t, &w, app, .Degraded, REASON_SECRET_LOCKED, w.refused_message)
	w.start_code = "vault_locked"
	steps(&w, 2)
	expect(t, &w, app, .Degraded, "vault_locked", "api")
	w.start_code = ""
	steps(&w, 6)
	expect(t, &w, app, .Running)
	testing.expect(t, !strings.contains(database_bytes(t, &w), "hunter2"))
}

@(test)
test_secret_references :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	w.pkg.processes[1].secrets = list("API_KEY")
	uow, _, _ := iface.unit_of_work_begin(&w.factory)
	r := &uow.repos.apps
	ok(t, r.create(r.ctx, {app_id = "app2", owner_user_id = "alice", project_id = "prj", slug = "other", name = "Other", manifest_path = "m", release_ref = "main", created_at = "t", updated_at = "t"}))
	ok(t, r.env_create(r.ctx, {env_id = "prod2", app_id = "app2", owner_user_id = "alice", name = .Prod, url_label = "label-2", desired_changed_by = {.User, "alice"}, desired_changed_at = "t", created_at = "t"}))
	ok(t, tx_commit(&uow))
	_, err := put_secret_reference(&w.svc, OWNER, "prod", "API_KEY", "prod2", "TOKEN", SEALED_REF)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found) // no value there
	_, err = put_secret(&w.svc, OWNER, "prod2", "TOKEN", SEALED_1)
	ok(t, err)
	info, ref_err := put_secret_reference(&w.svc, OWNER, "prod", "API_KEY", "prod2", "TOKEN", SEALED_REF)
	ok(t, ref_err)
	testing.expect(t, info.set && info.version == 1 && info.from_app_id == "app2" && info.from_env_id == "prod2" && info.from_name == "TOKEN")
	_, err = put_secret_reference(&w.svc, OWNER, "dev", "API_KEY", "prod", "API_KEY", SEALED_REF)
	testing.expect_value(t, err.cause, "secret_reference") // not a reference to a reference
	_, err = put_secret_reference(&w.svc, OWNER, "prod2", "TOKEN", "prod2", "TOKEN", SEALED_REF)
	testing.expect_value(t, err.cause, "secret_reference")

	app := running(t, &w)
	uow, _, _ = iface.unit_of_work_begin(&w.factory)
	source, _ := uow.repos.apps.secret_get(uow.repos.apps.ctx, "alice", "prod2", "TOKEN")
	tx_end(&uow)
	used, _ := list_run_secrets(&w.svc, OWNER, app)
	testing.expect(t, len(used) == 1 && used[0].name == "API_KEY" && used[0].secret_id == source.secret_id && used[0].version == 1)
	// The source changes for both; without it the reference has no value.
	_, err = put_secret(&w.svc, OWNER, "prod2", "TOKEN", SEALED_2)
	ok(t, err)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)
	w.order = {}
	running(t, &w)
	_, err = remove_secret(&w.svc, OWNER, "prod2", "TOKEN")
	ok(t, err)
	testing.expect(t, !secret_of(t, &w, "API_KEY").set)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)
	_, err = start_app(&w.svc, OWNER, {env_id = "prod", version_id = "v1"})
	testing.expect_value(t, err.cause, REASON_SECRET_MISSING)
}

volume_of :: proc(t: ^testing.T, w: ^World, name: string, env: domain.App_Env_ID = "prod") -> domain.App_Volume {
	rows, err := list_volumes(&w.svc, OWNER, env)
	ok(t, err)
	for row in rows do if row.name == name && row.state != .Deleted do return row
	return {}
}

rebind :: proc(t: ^testing.T, w: ^World, bridge: domain.Bridge_ID) {
	uow, _, _ := iface.unit_of_work_begin(&w.factory)
	r := &uow.repos.apps
	for role in ([]string{"web", "gpu"}) do ok(t, r.binding_set(r.ctx, {env_id = "prod", owner_user_id = "alice", role = role, bridge_id = bridge, updated_at = "t"}))
	ok(t, tx_commit(&uow))
}

// A volume is made once, on one machine, and nothing but an explicit deletion ends it.
@(test)
test_volumes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	w.pkg.processes[1].volumes = list("db")
	// A start the bridge refused made nothing, so the volume may still be made.
	w.start_code = "app_volume_failed"
	id := start(t, &w)
	steps(&w, 8)
	testing.expect_value(t, volume_of(t, &w, "db").state, domain.App_Volume_State.Pending)
	w.start_code = ""
	steps(&w, 8)
	expect(t, &w, id, .Running)
	volume := volume_of(t, &w, "db")
	testing.expect(t, volume.state == .Ready && volume.bridge_id == "brg_a" && volume_of(t, &w, "db", "dev").volume_id == "")
	api_start :: proc(t: ^testing.T, w: ^World, create: bool, loc := #caller_location) {
		w.refused, w.start_code = "web", "busy" // the last start is then the api's
		w.last_start = {}
		running_api := false
		for _ in 0 ..< 12 {
			steps(w)
			running_api ||= w.last_start.process == "api"
		}
		testing.expect(t, running_api && len(w.last_start.volumes) == 1 && w.last_start.volumes[0] == {"db", create}, loc = loc)
		w.refused, w.start_code = "", ""
		steps(w, 6)
	}
	// Restart, Hub restart and a later run: the directory must be there.
	sim_exit(&w, "api", 1)
	hub_restart(&w)
	api_start(t, &w, false)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 4)
	second := start(t, &w)
	api_start(t, &w, false)
	expect(t, &w, second, .Running)
	testing.expect_value(t, volume_of(t, &w, "db").volume_id, volume.volume_id)
	// dev is another volume, made anew.
	dev := start(t, &w, "dev")
	api_start(t, &w, true)
	expect(t, &w, dev, .Running)
	testing.expect(t, volume_of(t, &w, "db", "dev").volume_id != volume.volume_id)

	// Not deleted while something of the environment is open.
	testing.expect_value(t, delete_volume(&w.svc, OWNER, "prod", volume.volume_id, "db", SEALED_1).cause, REASON_VOLUME_IN_USE)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 4)

	// Another machine is refused, and gets no empty volume.
	rebind(t, &w, "brg_b")
	spawns := w.spawns
	moved := start(t, &w)
	steps(&w, 5)
	expect(t, &w, moved, .Failed, REASON_VOLUME_ELSEWHERE, "db")
	testing.expect(t, w.spawns == spawns && volume_of(t, &w, "db").bridge_id == "brg_a")
	rebind(t, &w, "brg_a")

	// The machine lost it: the run waits and says which, and stops on request.
	w.start_code, w.refused, w.refused_message = REASON_VOLUME_MISSING, "api", "db: A volume's data is not on this machine."
	lost := start(t, &w)
	steps(&w, 8)
	expect(t, &w, lost, .Starting, REASON_VOLUME_MISSING, w.refused_message)
	w.start_code, w.refused_message = "", ""
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 5)

	// Archiving the app keeps it.
	uow, _, _ := iface.unit_of_work_begin(&w.factory)
	r := &uow.repos.apps
	app, _ := r.get(r.ctx, "alice", "app")
	app.state = .Archived
	ok(t, r.update(r.ctx, app))
	ok(t, tx_commit(&uow))
	testing.expect(t, volume_of(t, &w, "db").state == .Ready && w.deleted == "")

	// Deletion: its name, the owner's sealed order, and the bridge's yes.
	testing.expect_value(t, delete_volume(&w.svc, OWNER, "prod", volume.volume_id, "", SEALED_1).cause, "confirm_required")
	testing.expect_value(t, delete_volume(&w.svc, OWNER, "prod", volume.volume_id, "db", "yes").code, domain.Error_Code.Validation_Failed)
	testing.expect_value(t, delete_volume(&w.svc, OWNER, "dev", volume.volume_id, "db", SEALED_1).code, domain.Error_Code.Not_Found) // not dev's
	testing.expect_value(t, delete_volume(&w.svc, OWNER, "prod", "appvol_none", "db", SEALED_1).code, domain.Error_Code.Not_Found)
	w.offline = true
	testing.expect_value(t, delete_volume(&w.svc, OWNER, "prod", volume.volume_id, "db", SEALED_1).code, domain.Error_Code.Bridge_Offline)
	w.offline = false
	testing.expect(t, w.deleted == "" && volume_of(t, &w, "db").state == .Ready)
	ok(t, delete_volume(&w.svc, OWNER, "prod", volume.volume_id, "db", SEALED_1))
	testing.expect_value(t, w.deleted, "brg_a prod " + SEALED_1)
	testing.expect(t, volume_of(t, &w, "db").volume_id == "" && volume_of(t, &w, "db", "dev").state == .Ready)
	ok(t, delete_volume(&w.svc, OWNER, "prod", volume.volume_id, "db", SEALED_1)) // again
}

// Every ending of a first start leaves the right state: what may have been written must never be replaced.
@(test)
test_volume_of_a_lost_start :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	w.pkg.processes[1].volumes = list("db")
	w.lose_start = true // it started, and the Hub never learns it
	id := start(t, &w)
	steps(&w, 4)
	ok(t, stop_run(&w.svc, OWNER, id))
	w.lose_start = false
	steps(&w, 4)
	expect(t, &w, id, .Stopped)
	testing.expect_value(t, volume_of(t, &w, "db").state, domain.App_Volume_State.Ready)

	// A removed bridge: the volume is only forgotten.
	w.delete_code = shells.APP_BRIDGE_MISSING
	ok(t, delete_volume(&w.svc, OWNER, "prod", volume_of(t, &w, "db").volume_id, "db", SEALED_1))
	testing.expect_value(t, volume_of(t, &w, "db").volume_id, domain.App_Volume_ID(""))
	w.delete_code = ""

	// A script's volumes follow the same rules.
	w.pkg.scripts[1].volumes, w.pkg.scripts[1].stops_app = list("cache"), false
	w.prepared = true
	running(t, &w)
	tidy := script(t, &w, "tidy")
	steps(&w, 4)
	expect(t, &w, tidy, .Running)
	testing.expect(t, w.last_start.process == "tidy" && len(w.last_start.volumes) == 1 && w.last_start.volumes[0] == {"cache", true})
	steps(&w, 2)
	testing.expect_value(t, volume_of(t, &w, "cache").state, domain.App_Volume_State.Ready)
}

// Every entry answers a stranger as if the app did not exist, and does nothing.
@(test)
test_every_entry_authorizes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	id := running(t, &w)
	before := w.spawns
	strangers := []contracts.Auth_Context{
		{kind = .Session, user_id = "bob"}, {kind = .Instance_Token, user_id = "bob", agent_instance_id = "inst_b"},
		{kind = .Bridge_Token, user_id = "alice"}, {kind = .Enrollment_Token, user_id = "alice"},
	}
	for who in strangers {
		errors := make([dynamic]domain.Domain_Error)
		_, err := start_app(&w.svc, who, {env_id = "prod", version_id = "v1"}); append(&errors, err)
		append(&errors, stop_app(&w.svc, who, "prod"))
		_, err = start_script(&w.svc, who, {env_id = "prod", script = "load", inputs_json = `{"title":"x"}`}); append(&errors, err)
		append(&errors, stop_run(&w.svc, who, id))
		append(&errors, put_run_input(&w.svc, who, id, "vault:v2:X"))
		_, err = list_runs(&w.svc, who, "prod", 0); append(&errors, err)
		_, _, err = get_run(&w.svc, who, id); append(&errors, err)
		_, err = run_log_session(&w.svc, who, id, "web"); append(&errors, err)
		_, err = put_secret(&w.svc, who, "prod", "API_KEY", SEALED_1); append(&errors, err)
		_, err = put_secret_reference(&w.svc, who, "prod", "API_KEY", "dev", "API_KEY", SEALED_1); append(&errors, err)
		_, err = remove_secret(&w.svc, who, "prod", "API_KEY"); append(&errors, err)
		_, err = list_secrets(&w.svc, who, "prod"); append(&errors, err)
		_, err = list_run_secrets(&w.svc, who, id); append(&errors, err)
		_, err = list_volumes(&w.svc, who, "prod"); append(&errors, err)
		append(&errors, delete_volume(&w.svc, who, "prod", "vol", "db", SEALED_1))
		// The same for what does not exist.
		append(&errors, stop_app(&w.svc, who, "nowhere"))
		append(&errors, stop_run(&w.svc, who, "nothing"))
		for e, i in errors do testing.expectf(t, e.code == .Not_Found && e.message == domain.APP_NOT_FOUND_MESSAGE, "%v entry %d: %v %s", who.kind, i, e.code, e.message)
	}
	testing.expect_value(t, stop_app(&w.svc, {}, "prod").code, domain.Error_Code.Unauthenticated)
	steps(&w, 2)
	expect(t, &w, id, .Running)
	testing.expect(t, w.spawns == before && w.input_sent == "")
}

// The loop: one worker per bridge, a step per due run, and nothing is due twice at once.
@(test)
test_reconcile_loop :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	id := start(t, &w)
	for _ in 0 ..< 400 {
		dispatch(&w.svc)
		nudge(&w.svc, id)
		time.sleep(5 * time.Millisecond)
		run, _, _ := get_run(&w.svc, OWNER, id)
		if run.status == .Running do break
	}
	for _ in 0 ..< 400 {
		if !worker_busy(&w.svc) do break
		time.sleep(5 * time.Millisecond)
	}
	expect(t, &w, id, .Running)
	testing.expect(t, w.spawns == 2 && !worker_busy(&w.svc))
}

// The gateway opens only a healthy exposed process of the newest run, for its owner, and starts nothing.
@(test)
test_gateway_open_states :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	LABEL :: "label-prod"
	state_of :: proc(t: ^testing.T, w: ^World, want: Open_State, loc := #caller_location) -> Open_Target {
		state, target, err := open_app(&w.svc, OWNER, LABEL)
		ok(t, err, loc)
		testing.expectf(t, state == want, "got %v, wanted %v", state, want, loc = loc)
		return target
	}
	// Off until the owner has apps on.
	_, _, off := open_app(&w.svc, OWNER, LABEL)
	testing.expect(t, off.code == .Not_Found && !host_known(&w.svc, LABEL))
	w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return owner == "alice" || owner == "bob"}

	testing.expect(t, host_known(&w.svc, LABEL) && !host_known(&w.svc, "unknown"))
	state_of(t, &w, .Stopped)
	testing.expect(t, w.spawns == 0 && w.prepares == 0)
	run := start(t, &w)
	state_of(t, &w, .Starting)
	steps(&w, 8)
	target := state_of(t, &w, .Open)
	web := process(&w, run, "web")
	testing.expect(t, target.session_id == web.session_id && target.bridge_id == "brg_a" && target.port == sim_named(&w, "web").port)

	// Nobody else, and the same answer as for no app. Agents act for the owner.
	bob := contracts.Auth_Context{kind = .Session, user_id = "bob"}
	_, _, foreign_err := open_app(&w.svc, bob, LABEL)
	_, _, missing_err := open_app(&w.svc, bob, "unknown")
	testing.expect(t, foreign_err == missing_err && foreign_err.code == .Not_Found)
	_, _, bridge_err := open_app(&w.svc, {kind = .Bridge_Token, user_id = "alice"}, LABEL)
	testing.expect(t, bridge_err.code == .Not_Found)
	testing.expect(t, stream_may_stay(&w.svc, OWNER, LABEL, target) && !stream_may_stay(&w.svc, bob, LABEL, target))

	// An unhealthy process of another name does not close the page; the exposed one does, but no stream.
	sim_named(&w, "api").healthy = false
	steps(&w)
	state_of(t, &w, .Open)
	sim_named(&w, "api").healthy, sim_named(&w, "web").healthy = true, false
	steps(&w)
	state_of(t, &w, .Degraded)
	testing.expect(t, stream_may_stay(&w.svc, OWNER, LABEL, target))
	sim_named(&w, "web").healthy = true
	steps(&w, 6)
	state_of(t, &w, .Open)

	// The machine is away.
	w.offline = true
	steps(&w)
	state_of(t, &w, .Degraded)
	w.offline = false
	steps(&w, 6)
	state_of(t, &w, .Open)

	// A restarted process is another one: its old streams end.
	sim_exit(&w, "web", 1)
	steps(&w, 8)
	again := state_of(t, &w, .Open)
	testing.expect(t, again.generation == target.generation + 1 && !stream_may_stay(&w.svc, OWNER, LABEL, target))

	// The address stays with the environment; a stop shows at once, before the bridge has acted.
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	state_of(t, &w, .Stopped)
	testing.expect(t, !stream_may_stay(&w.svc, OWNER, LABEL, again))
	steps(&w, 4)
	state_of(t, &w, .Stopped)
	hub_restart(&w)
	w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return true}
	spawns := w.spawns
	state_of(t, &w, .Stopped)
	steps(&w, 3)
	testing.expect_value(t, w.spawns, spawns)
}

@(test)
test_gateway_needs_exactly_one_exposed_process :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for exposed in ([]int{0, 2}) {
		w: World
		if !open_world(t, &w) do return
		defer close_world(&w)
		w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return true}
		for &p in w.pkg.processes do p.expose, p.port = exposed == 2, "http"
		running(t, &w)
		state, _, err := open_app(&w.svc, OWNER, "label-prod")
		ok(t, err)
		testing.expect_value(t, state, Open_State.Not_Exposed)
	}
}

// Secret links: made by the owner in person, only for what is published, and ended at once.
@(test)
test_secret_links :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	LABEL :: "label-prod"
	w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return true}
	make_link :: proc(t: ^testing.T, w: ^World, hours := 0, loc := #caller_location) -> (domain.App_Link, string) {
		link, label, token, err := create_link(&w.svc, OWNER, "photos", "prod", hours)
		ok(t, err, loc)
		testing.expect(t, label == LABEL && domain.app_link_token_valid(token) && link.token_hash == domain.app_link_token_hash(token) && !strings.contains(link.token_hash, token[8:]), loc = loc)
		return link, token
	}
	refused :: proc(t: ^testing.T, w: ^World, label, token: string, loc := #caller_location) {
		_, err := visit(&w.svc, label, token)
		testing.expectf(t, err.code == .Forbidden && err.message == LINK_ENDED_MESSAGE, "%v %s", err.code, err.message, loc = loc)
	}

	// Agents, the Hub itself, machines and strangers cannot make or end one, or learn of one.
	link, token := make_link(t, &w)
	others := []struct {who: contracts.Auth_Context, want: domain.Error_Code} {
		{{kind = .Instance_Token, user_id = "alice", agent_instance_id = "inst"}, .Forbidden}, {{kind = .Internal_User, user_id = "alice"}, .Forbidden},
		{{kind = .Session, user_id = "bob"}, .Not_Found}, {{kind = .Bridge_Token, user_id = "alice"}, .Not_Found}, {{}, .Unauthenticated},
	}
	for o in others {
		_, _, secret, err := create_link(&w.svc, o.who, "photos", "prod", 0)
		testing.expectf(t, err.code == o.want && secret == "", "%v %v", o.who.kind, err.code)
		testing.expect_value(t, revoke_link(&w.svc, o.who, "photos", "prod", link.link_id).code, o.want)
		if o.want != .Not_Found || o.who.kind == .Bridge_Token {
			_, err = turn_off_links(&w.svc, o.who)
			testing.expect_value(t, err.code, o.want)
		}
		_, err = list_links(&w.svc, o.who, "photos", "prod")
		testing.expect(t, (err.code == .None) == (o.want == .Forbidden))
	}
	off, off_err := turn_off_links(&w.svc, {kind = .Session, user_id = "bob"})
	testing.expect(t, off == 0 && off_err.code == .None)
	_, _, _, dev_err := create_link(&w.svc, OWNER, "photos", "dev", 0)
	testing.expect_value(t, dev_err.code, domain.Error_Code.Validation_Failed)
	for hours in ([]int{-1, domain.APP_LINK_HOURS_MAX + 1}) {
		_, _, _, hours_err := create_link(&w.svc, OWNER, "photos", "prod", hours)
		testing.expect_value(t, hours_err.code, domain.Error_Code.Validation_Failed)
	}

	// It opens what runs, and starts nothing.
	v, err := visit(&w.svc, LABEL, token)
	ok(t, err)
	testing.expect(t, v.state == .Stopped && w.spawns == 0)
	running(t, &w)
	v, err = visit(&w.svc, LABEL, token, true, "203.0.113.7")
	ok(t, err)
	testing.expect(t, v.state == .Open && v.owner == "alice" && v.target.session_id != "" && visit_may_stay(&w.svc, LABEL, token, v.target))
	// Not the dev environment, another host, another token or a token's hash.
	running(t, &w, "dev")
	for label in ([]string{"label-dev", "unknown", ""}) do refused(t, &w, label, token)
	for bad in ([]string{"", "x", link.token_hash, strings.concatenate({"applink_", link.token_hash}), token[:len(token) - 1], strings.concatenate({token, " "})}) do refused(t, &w, LABEL, bad)
	testing.expect(t, !visit_may_stay(&w.svc, "label-dev", token, v.target))

	// An expiry ends it, and its streams.
	short, short_token := make_link(t, &w, 1)
	testing.expect(t, short.expires_at != "" && visit_may_stay(&w.svc, LABEL, short_token, v.target))
	w.seconds += 3600
	refused(t, &w, LABEL, short_token)
	testing.expect(t, !visit_may_stay(&w.svc, LABEL, short_token, v.target))
	_, _ = visit(&w.svc, LABEL, short_token, true, "203.0.113.8")

	// A stop gives visitors nothing; apps turned off neither.
	w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return false}
	refused(t, &w, LABEL, token)
	w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return true}
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	v, err = visit(&w.svc, LABEL, token)
	testing.expect(t, err.code == .None && v.state == .Stopped)

	// Revoking.
	ok(t, revoke_link(&w.svc, OWNER, "photos", "prod", link.link_id))
	ok(t, revoke_link(&w.svc, OWNER, "photos", "prod", link.link_id))
	refused(t, &w, LABEL, token)
	testing.expect_value(t, revoke_link(&w.svc, OWNER, "photos", "prod", "applnk_none").code, domain.Error_Code.Not_Found)
	_, second := make_link(t, &w)
	_, third := make_link(t, &w)
	count, all_err := turn_off_links(&w.svc, OWNER)
	ok(t, all_err)
	testing.expect_value(t, count, 3) // two, and the expired one
	refused(t, &w, LABEL, second)
	refused(t, &w, LABEL, third)

	views, list_err := list_links(&w.svc, OWNER, "photos", "prod")
	ok(t, list_err)
	testing.expect_value(t, len(views), 4)
	for view in views do testing.expect(t, view.link.token_hash == "" && view.state == .Revoked)
	events, audit_err := link_audit(&w.svc, OWNER, "photos", "prod")
	ok(t, audit_err)
	seen: [domain.App_Link_Action]int
	for e in events {
		seen[e.action] += 1
		if e.action == .Opened do testing.expect(t, e.actor_kind == "visitor" && e.actor_id == "" && e.client_ip == "203.0.113.7")
		else if e.action != .Refused do testing.expect(t, e.actor_kind == "user" && e.actor_id == "alice")
	}
	testing.expect_value(t, seen, [domain.App_Link_Action]int{.Created = 4, .Revoked = 4, .Opened = 1, .Refused = 1})

	for _ in 0 ..< domain.APP_LINKS_PER_ENV do make_link(t, &w)
	_, _, _, limit_err := create_link(&w.svc, OWNER, "photos", "prod", 0)
	testing.expect_value(t, limit_err.cause, "link_limit")
}

// Streams between machines are authorized on every open: within one run, along a declared need, to
// the current generation of a ready service, and never for another owner.
@(test)
test_stream_authorize :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	id := running(t, &w)
	// api moves to brg_b, as B3 will place it; web stays on brg_a and needs it.
	testing.expect(t, sqlite.exec(&w.conn, fmt.tprintf("UPDATE app_processes SET bridge_id='brg_b' WHERE run_id='%s' AND name='api';", id)))
	sim_exit(&w, "api", 1)
	steps(&w, 8)
	expect(t, &w, id, .Running)
	api := process(&w, id, "api")
	generation := i64(api.generation)
	testing.expect_value(t, last_push(&w, id).services, fmt.tprintf("api@brg_b:ready:%d web@brg_a:ready:1 ", generation))

	target, refusal := stream_authorize(&w.svc, "alice", "brg_a", id, "api", generation)
	testing.expectf(t, target == "brg_b" && refusal == "", "the declared need was refused: %q %q", target, refusal)

	Case :: struct {owner: domain.User_ID, bridge: domain.Bridge_ID, run: domain.App_Run_ID, service: string, generation: i64, want: string}
	dev := running(t, &w, "dev")
	cases := []Case{
		{"mallory", "brg_a", id, "api", generation, contracts.APP_STREAM_REASON_RUN_NOT_FOUND}, // another owner
		{"alice", "brg_b", dev, "api", 1, contracts.APP_STREAM_REASON_NOT_IN_RUN}, // another run: brg_b has no process of it
		{"alice", "brg_c", id, "api", generation, contracts.APP_STREAM_REASON_NOT_IN_RUN},
		{"alice", "brg_b", id, "web", 1, contracts.APP_STREAM_REASON_UNDECLARED_NEED}, // api does not need web
		{"alice", "brg_a", id, "db", 1, contracts.APP_STREAM_REASON_UNDECLARED_NEED},
		{"alice", "brg_a", id, "api", generation - 1, contracts.APP_STREAM_REASON_STALE_GENERATION},
		{"alice", "brg_a", id, "api", generation + 1, contracts.APP_STREAM_REASON_STALE_GENERATION},
		{"alice", "brg_a", "run_missing", "api", generation, contracts.APP_STREAM_REASON_RUN_NOT_FOUND},
	}
	for c in cases {
		got_target, got := stream_authorize(&w.svc, c.owner, c.bridge, c.run, c.service, c.generation)
		testing.expectf(t, got == c.want && got_target == "", "%v: got %q %q, wanted %q", c, got_target, got, c.want)
	}

	// An unhealthy api is not ready; a stopped run takes no streams.
	for &s in w.sessions do if s.live && s.process == "api" do s.healthy = false
	steps(&w)
	_, refusal = stream_authorize(&w.svc, "alice", "brg_a", id, "api", generation)
	testing.expect_value(t, refusal, contracts.APP_STREAM_REASON_SERVICE_NOT_READY)
	for &s in w.sessions do if s.live do s.healthy = true
	steps(&w)
	_, refusal = stream_authorize(&w.svc, "alice", "brg_a", id, "api", generation)
	testing.expect_value(t, refusal, "")
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)
	_, refusal = stream_authorize(&w.svc, "alice", "brg_a", id, "api", generation)
	testing.expect_value(t, refusal, contracts.APP_STREAM_REASON_RUN_NOT_RUNNING)
}

// ── Several machines ────────────────────────────────────────────────────────

OTHER_SHA :: "89abcdef0123456789abcdef0123456789abcdef"

bind_role :: proc(t: ^testing.T, w: ^World, role: string, bridge: domain.Bridge_ID, loc := #caller_location) {
	uow, _, _ := iface.unit_of_work_begin(&w.factory)
	r := &uow.repos.apps
	ok(t, r.binding_set(r.ctx, {env_id = "prod", owner_user_id = "alice", role = role, bridge_id = bridge, updated_at = "t"}), loc)
	ok(t, tx_commit(&uow), loc)
}

// web (role web) on brg_a, api (role gpu) on brg_b. The package is known, so a run's own bridge is web's.
two_machines :: proc(t: ^testing.T, w: ^World) {
	bind_role(t, w, "web", "brg_a")
	bind_role(t, w, "gpu", "brg_b")
	text, encoded := package_encode(w.pkg)
	testing.expect(t, encoded)
	uow, _, _ := iface.unit_of_work_begin(&w.factory)
	r := &uow.repos.apps
	ok(t, r.package_put(r.ctx, {"app", "alice", SHA, "hash", text, "t"}))
	ok(t, tx_commit(&uow))
}

status_of :: proc(w: ^World, id: domain.App_Run_ID) -> domain.App_Run {
	run, _, _ := get_run(&w.svc, OWNER, id)
	return run
}

// Each machine prepares the same commit before anything starts; then the processes start in needs
// order across the machines, each on its own, and a need on another machine is named in the start.
@(test)
test_two_machines_prepare_and_start_in_needs_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	two_machines(t, &w)
	id := start(t, &w)
	for _ in 0 ..< 12 {
		steps(&w)
		if status_of(&w, id).status != .Preparing do break
	}
	expect(t, &w, id, .Starting)
	testing.expectf(t, w.spawns == 0 && len(w.asked) == 2, "%v", w.asked)
	for bridge in ([]string{"brg_a", "brg_b"}) {
		found := false
		for asked in w.asked do found ||= asked == fmt.tprintf("%s %s", bridge, SHA)
		testing.expectf(t, found, "%s was not asked to prepare %s: %v", bridge, SHA, w.asked)
	}
	steps(&w, 6)
	expect(t, &w, id, .Running)
	testing.expectf(t, len(w.starts) == 2 && w.starts[0] == "api@brg_b" && w.starts[1] == "web@brg_a", "%v", w.starts)
	testing.expect(t, process(&w, id, "api").bridge_id == "brg_b" && process(&w, id, "web").bridge_id == "brg_a")
	testing.expect(t, w.last_start.process == "web" && len(w.last_start.remote_needs) == 1 && w.last_start.remote_needs[0] == {"api", "tcp"})
	for bridge in ([]string{"brg_a", "brg_b"}) {
		push := last_push(&w, id, bridge)
		testing.expectf(t, push.services == "api@brg_b:ready:1 web@brg_a:ready:1 ", "%s: %v", bridge, push)
	}
	target, refusal := stream_authorize(&w.svc, "alice", "brg_a", id, "api", 1)
	testing.expectf(t, target == "brg_b" && refusal == "", "%q %q", target, refusal)

	// Open reaches the exposed process on its own machine, whichever that is.
	w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return true}
	state, open, err := open_app(&w.svc, OWNER, "label-prod")
	ok(t, err)
	testing.expect(t, state == .Open && open.bridge_id == "brg_a" && open.port == sim_named(&w, "web").port)
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 4)
	expect(t, &w, id, .Stopped)
	testing.expect_value(t, sim_live(&w), 0)
	clear(&w.sessions)
	bind_role(t, &w, "web", "brg_b")
	bind_role(t, &w, "gpu", "brg_a")
	id = start(t, &w)
	steps(&w, 14)
	expect(t, &w, id, .Running)
	state, open, err = open_app(&w.svc, OWNER, "label-prod")
	ok(t, err)
	testing.expect(t, state == .Open && open.bridge_id == "brg_b" && process(&w, id, "web").bridge_id == "brg_b" && open.port == sim_named(&w, "web").port)
}

// What holds back one machine is the run's reason, naming that machine; nothing starts and nothing is spent.
@(test)
test_two_machines_wait_with_reasons :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	two_machines(t, &w)
	// The run's own bridge first, then the other.
	w.away["brg_a"] = "offline"
	id := start(t, &w)
	steps(&w, 3)
	expect(t, &w, id, .Preparing, REASON_BRIDGE_OFFLINE, "brg_a")
	w.away["brg_a"] = ""
	w.away["brg_b"] = "offline"
	steps(&w, 6)
	expect(t, &w, id, .Preparing, REASON_BRIDGE_OFFLINE, "brg_b")
	w.away["brg_b"] = ""
	for code in ([]string{"grant_missing", "vault_locked", "grant_mismatch"}) {
		w.grants["brg_b"] = code
		steps(&w, 3)
		expect(t, &w, id, .Preparing, code, "brg_b")
	}
	w.grants["brg_b"] = ""
	w.no_streams["brg_b"] = true
	steps(&w, 3)
	expect(t, &w, id, .Preparing, shells.APP_BRIDGE_NO_STREAMS, "brg_b")
	w.no_streams["brg_b"] = false
	// Its checkout lacks the commit, then it holds another one: the run waits, and asks again.
	w.elsewhere["brg_b"] = {missing = true}
	steps(&w, 3)
	expect(t, &w, id, .Preparing, REASON_COMMIT_DIFFERS, "brg_b")
	steps(&w, 3)
	expect(t, &w, id, .Preparing, REASON_COMMIT_DIFFERS, "brg_b")
	w.elsewhere["brg_b"] = {prepared = true, commit = OTHER_SHA}
	steps(&w, 3)
	expect(t, &w, id, .Preparing, REASON_COMMIT_DIFFERS, "brg_b")
	testing.expect_value(t, w.spawns, 0)
	w.elsewhere["brg_b"] = {}
	steps(&w, 14)
	expect(t, &w, id, .Running)
	testing.expect(t, w.spawns == 2 && process(&w, id, "api").restart_count == 0 && process(&w, id, "web").restart_count == 0)

	// Running: a start on that machine that its grant refuses waits, names it, and spends nothing.
	w.grants["brg_b"] = "grant_missing"
	steps(&w)
	expect(t, &w, id, .Running, "grant_missing", "brg_b")
	sim_exit(&w, "api", 1)
	steps(&w, 30)
	expect(t, &w, id, .Degraded, "grant_missing", "brg_b")
	testing.expect(t, process(&w, id, "api").restart_count <= 1 && sim_named(&w, "web").live)
	w.grants["brg_b"] = ""
	steps(&w, 6)
	expect(t, &w, id, .Running)

	// A build that fails on the other machine fails the run, and says where.
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 4)
	w.elsewhere["brg_b"] = {}
	w.prepare_error = "build_failed" // brg_a holds its build already; only brg_b builds anew
	id = start(t, &w)
	steps(&w, 6)
	expect(t, &w, id, .Failed, "build_failed", "brg_b: it failed")
}

// One machine away: the run is degraded, the other machine's processes go on untouched, and it
// recovers by itself. Volumes stay where they are.
@(test)
test_two_machines_partial_failure :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	w.pkg.processes[1].volumes = list("db") // api's
	two_machines(t, &w)
	id := start(t, &w)
	steps(&w, 14)
	expect(t, &w, id, .Running)
	volume := volume_of(t, &w, "db")
	testing.expect(t, volume.bridge_id == "brg_b" && volume.state == .Ready)
	spawns := w.spawns

	w.away["brg_b"] = "offline"
	steps(&w, 3)
	expect(t, &w, id, .Degraded, REASON_BRIDGE_OFFLINE, "brg_b")
	testing.expect(t, w.spawns == spawns && sim_named(&w, "web").live && process(&w, id, "api").status == .Running && process(&w, id, "web").status == .Running)
	// brg_a hears that api is gone; the page of web still opens.
	testing.expectf(t, last_push(&w, id, "brg_a").services == "api@brg_b:gone:1 web@brg_a:ready:1 ", "%v", last_push(&w, id, "brg_a"))
	w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return true}
	state, _, err := open_app(&w.svc, OWNER, "label-prod")
	ok(t, err)
	testing.expect_value(t, state, Open_State.Open)
	// web crashes meanwhile: it starts again on its own machine.
	sim_exit(&w, "web", 1)
	steps(&w, 6)
	expect(t, &w, id, .Degraded, REASON_BRIDGE_OFFLINE, "brg_b")
	testing.expect(t, w.spawns == spawns + 1 && process(&w, id, "web").generation == 2 && sim_named(&w, "web").live)

	// Back with its process: nothing is started there.
	w.away["brg_b"] = ""
	steps(&w, 3)
	expect(t, &w, id, .Running)
	testing.expect_value(t, w.spawns, spawns + 1)
	for bridge in ([]string{"brg_a", "brg_b"}) {
		push := last_push(&w, id, bridge)
		testing.expectf(t, push.services == "api@brg_b:ready:1 web@brg_a:ready:2 ", "%s: %v", bridge, push)
	}

	// It rebooted while away: only api starts again, on its machine, with its volume.
	w.away["brg_b"] = "offline"
	steps(&w, 2)
	for &s in w.sessions do if s.bridge == "brg_b" do s.live = false
	w.away["brg_b"] = ""
	steps(&w, 8)
	expect(t, &w, id, .Running)
	testing.expect(t, w.spawns == spawns + 2 && w.starts[len(w.starts) - 1] == "api@brg_b" && process(&w, id, "api").generation == 2 && process(&w, id, "web").generation == 2)
	testing.expect(t, len(w.last_start.volumes) == 1 && w.last_start.volumes[0] == {"db", false})

	// Stopping while one machine is away: the other stops now, the away one once it is back.
	w.away["brg_b"] = "offline"
	ok(t, stop_app(&w.svc, OWNER, "prod"))
	steps(&w, 3)
	expect(t, &w, id, .Stopping, REASON_BRIDGE_OFFLINE, "brg_b")
	testing.expect(t, !sim_named(&w, "web").live && sim_named(&w, "api").live)
	w.away["brg_b"] = ""
	steps(&w, 4)
	expect(t, &w, id, .Stopped)
	testing.expect_value(t, sim_live(&w), 0)

	// The volume never moves: api bound elsewhere is refused, and so is a volume used on two machines.
	bind_role(t, &w, "gpu", "brg_a")
	moved := start(t, &w)
	steps(&w, 6)
	expect(t, &w, moved, .Failed, REASON_VOLUME_ELSEWHERE, "db")
	bind_role(t, &w, "gpu", "brg_b")
	w.pkg.processes[0].volumes = list("db")
	shared := start(t, &w)
	steps(&w, 8)
	expect(t, &w, shared, .Failed, REASON_VOLUME_ELSEWHERE, "db")
	testing.expect(t, w.spawns == spawns + 2 && volume_of(t, &w, "db").bridge_id == "brg_b" && volume_of(t, &w, "db").volume_id == volume.volume_id)
}

// A script on a third machine reaches a process of the app on another one, through the app's run.
@(test)
test_script_needs_a_process_on_another_machine :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	two_machines(t, &w)
	bind_role(t, &w, "ops", "brg_c")
	w.pkg.scripts[2].role = "ops" // report needs api
	app := start(t, &w)
	steps(&w, 14)
	expect(t, &w, app, .Running)
	run, err := start_script(&w.svc, OWNER, {env_id = "prod", script = "report"})
	ok(t, err)
	steps(&w, 8)
	expect(t, &w, run.run_id, .Running)
	testing.expect(t, w.starts[len(w.starts) - 1] == "report@brg_c" && w.last_start.app_run_id == app)
	testing.expect(t, len(w.last_start.remote_needs) == 1 && w.last_start.remote_needs[0] == {"api", "tcp"})
	testing.expectf(t, last_push(&w, app, "brg_c").services == "api@brg_b:ready:1 web@brg_a:ready:1 ", "%v", last_push(&w, app, "brg_c"))
	target, refusal := stream_authorize(&w.svc, "alice", "brg_c", app, "api", 1)
	testing.expectf(t, target == "brg_b" && refusal == "", "%q %q", target, refusal)
	_, refusal = stream_authorize(&w.svc, "alice", "brg_c", app, "web", 1)
	testing.expect_value(t, refusal, contracts.APP_STREAM_REASON_UNDECLARED_NEED)

	// api restarts: the script's machine hears of its new generation.
	sim_exit(&w, "api", 1)
	steps(&w, 8)
	expect(t, &w, app, .Running)
	testing.expectf(t, last_push(&w, app, "brg_c").services == "api@brg_b:ready:2 web@brg_a:ready:1 ", "%v", last_push(&w, app, "brg_c"))
	// A lost snapshot is sent again: the script's bridge reports the app run's revision it holds.
	delete_key(&w.held, fmt.tprintf("brg_c/%s", app))
	n := len(w.pushes)
	steps(&w, 2)
	testing.expect(t, len(w.pushes) > n && last_push(&w, app, "brg_c").services == "api@brg_b:ready:2 web@brg_a:ready:1 ")

	// Once the script ended, its machine opens nothing more.
	sim_exit(&w, "report", 0)
	steps(&w, 3)
	expect(t, &w, run.run_id, .Stopped)
	_, refusal = stream_authorize(&w.svc, "alice", "brg_c", app, "api", 2)
	testing.expect_value(t, refusal, contracts.APP_STREAM_REASON_NOT_IN_RUN)
}

@(test)
test_app_delete_retries_machine_work_and_preserves_dependent_app :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	w.svc.machine.grant = proc(ctx: rawptr, target: shells.App_Target, kind, sealed: string) -> domain.Domain_Error {
		if kind != APP_GRANT_OP_REMOVE || sealed != SEALED_1 do return refusal_of("bad_order")
		return link_error((^World)(ctx), target.bridge_id)
	}
	w.svc.enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return true}
	link, _, token, link_err := create_link(&w.svc, OWNER, "photos", "prod", 0)
	ok(t, link_err)
	w.svc.machine.purge_log = proc(ctx: rawptr, target: shells.App_Target, session_id: string) -> domain.Domain_Error {
		return link_error((^World)(ctx), target.bridge_id)
	}
	consumer, create_err := create_app(&w.svc, OWNER, {project_id = "prj", name = "Reports", manifest_path = ".ninjy/apps/reports.json", release_kind = "branch", release_ref = "main"})
	ok(t, create_err)
	_, env, env_err := find_env(&w.svc, OWNER, string(consumer.app_id), "dev")
	ok(t, env_err)
	_, secret_err := put_secret(&w.svc, OWNER, "prod", "API_KEY", SEALED_1)
	ok(t, secret_err)
	_, secret_err = put_secret_reference(&w.svc, OWNER, env.env_id, "API_KEY", "prod", "API_KEY", SEALED_1)
	ok(t, secret_err)
	run := running(t, &w)
	uow, began, _ := iface.unit_of_work_begin(&w.factory)
	if !testing.expect(t, began) do return
	repo := &uow.repos.apps
	now := platform.clock_now(&w.clock)
	ok(t, repo.volume_create(repo.ctx, {volume_id = "vol_a", env_id = "prod", owner_user_id = "alice", name = "db", bridge_id = "brg_b", state = .Ready, created_at = now, updated_at = now}))
	ok(t, repo.binding_set(repo.ctx, {env_id = "prod", owner_user_id = "alice", role = "web", bridge_id = "brg_a", updated_at = now}))
	ok(t, repo.run_create(repo.ctx, {run_id = "run_consumer", env_id = env.env_id, app_id = consumer.app_id, owner_user_id = "alice", source = .Dev, commit_sha = SHA, status = .Stopped, started_by = {.User, "alice"}, created_at = now, finished_at = now}))
	source, source_err := repo.secret_get(repo.ctx, "alice", "prod", "API_KEY")
	ok(t, source_err)
	ref, ref_err := repo.secret_get(repo.ctx, "alice", env.env_id, "API_KEY")
	ok(t, ref_err)
	ok(t, repo.run_secret_add(repo.ctx, {"run_consumer", "alice", "API_KEY", source.secret_id, 1, now}))
	ok(t, repo.run_secret_add(repo.ctx, {"run_consumer", "alice", "REFERENCE_NAME", ref.secret_id, 1, now}))
	ok(t, tx_commit(&uow))

	plan, err := preview_delete(&w.svc, OWNER, "photos")
	ok(t, err)
	if !testing.expect(t, len(plan.references) == 1 && len(plan.grants) == 2 && len(plan.volumes) == 1) do return
	testing.expect_value(t, plan.references[0].slug, "reports")
	input := App_Delete_Input{confirm = "photos"}
	testing.expect_value(t, delete_app(&w.svc, OWNER, "photos", input).cause, "app_delete_references_changed")
	input.references = plan.references
	input.grants = {{plan.grants[0].id, SEALED_1}, {plan.grants[1].id, SEALED_1}}
	input.volumes = {{plan.volumes[0].id, SEALED_1}}
	err = delete_app(&w.svc, OWNER, "photos", input)
	testing.expect(t, err.cause == "app_delete_pending" && strings.contains(err.message, string(run)))
	_, err = start_app(&w.svc, OWNER, {env_id = "prod", version_id = "v1"})
	testing.expect_value(t, err.cause, "app_archived")
	steps(&w, 6)

	w.away["brg_b"] = "offline"
	err = delete_app(&w.svc, OWNER, "photos", input)
	testing.expect(t, err.cause == "app_delete_pending" && strings.contains(err.message, "db on brg_b") && strings.contains(err.message, "bridge_offline"), err.message)
	plan, err = preview_delete(&w.svc, OWNER, "photos")
	ok(t, err)
	testing.expect(t, len(plan.grants) == 0 && len(plan.volumes) == 1, "successful revocations are not repeated")
	testing.expect_value(t, volume_of(t, &w, "db").state, domain.App_Volume_State.Ready)
	_, err = visit(&w.svc, "label-prod", token)
	testing.expect_value(t, err.code, domain.Error_Code.Forbidden)
	links, links_err := list_links(&w.svc, OWNER, "photos", "prod")
	ok(t, links_err)
	testing.expect(t, len(links) == 1 && links[0].link.link_id == link.link_id && links[0].state == .Revoked)

	w.away["brg_b"] = ""
	w.away["brg_a"] = "offline"
	err = delete_app(&w.svc, OWNER, "photos", input)
	testing.expect(t, err.cause == "app_delete_pending" && strings.contains(err.message, "Logs still to remove") && strings.contains(err.message, "on brg_a"), err.message)
	plan, err = preview_delete(&w.svc, OWNER, "photos")
	ok(t, err)
	testing.expect_value(t, len(plan.volumes), 0)
	w.away["brg_a"] = ""
	ok(t, delete_app(&w.svc, OWNER, "photos", input))
	_, err = get_app(&w.svc, OWNER, "photos")
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	_, _, err = get_run(&w.svc, OWNER, run)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	info := secret_of(t, &w, "API_KEY", env.env_id)
	testing.expect(t, !info.set && info.version == 2)
	_, err = get_app(&w.svc, OWNER, "reports")
	ok(t, err)
	_, _, err = get_run(&w.svc, OWNER, "run_consumer")
	ok(t, err)
	audit, audit_err := list_run_secrets(&w.svc, OWNER, "run_consumer")
	ok(t, audit_err)
	testing.expect(t, len(audit) == 1 && audit[0].name == "REFERENCE_NAME" && audit[0].secret_id == ref.secret_id)
}

@(test)
test_app_delete_forgets_removed_machine_without_orders :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	w.svc.machine.enrollment = proc(ctx: rawptr, target: shells.App_Target) -> domain.Domain_Error {
		// Connectivity changes are not enrollment changes.
		if (^World)(ctx).away[string(target.bridge_id)] == shells.APP_BRIDGE_MISSING do return {code = .Not_Found, cause = shells.APP_BRIDGE_MISSING}
		return {}
	}
	// A call to the transport would fail the test: the removed machine cannot accept
	// an order or acknowledge a purge of the dispatched run's output.
	w.svc.machine.grant = proc(ctx: rawptr, target: shells.App_Target, kind, sealed: string) -> domain.Domain_Error {return refusal_of("unexpected_call")}
	w.svc.machine.delete_volume = proc(ctx: rawptr, target: shells.App_Target, sealed: string) -> domain.Domain_Error {return refusal_of("unexpected_call")}
	w.svc.machine.purge_log = proc(ctx: rawptr, target: shells.App_Target, session_id: string) -> domain.Domain_Error {return refusal_of("unexpected_call")}
	run := running(t, &w)
	testing.expect(t, process(&w, run, "api").generation > 0)
	uow, began, _ := iface.unit_of_work_begin(&w.factory)
	if !testing.expect(t, began) do return
	repo := &uow.repos.apps
	now := platform.clock_now(&w.clock)
	ok(t, repo.volume_create(repo.ctx, {volume_id = "vol_removed", env_id = "prod", owner_user_id = "alice", name = "db", bridge_id = "brg_a", state = .Ready, created_at = now, updated_at = now}))
	ok(t, tx_commit(&uow))

	w.away["brg_a"] = "offline"
	plan, err := preview_delete(&w.svc, OWNER, "photos")
	ok(t, err)
	if !testing.expect(t, len(plan.grants) == 2 && len(plan.volumes) == 1) do return
	testing.expect(t, !plan.grants[0].removed && !plan.grants[1].removed && !plan.volumes[0].removed)

	input := App_Delete_Input{confirm = "photos"}
	err = delete_app(&w.svc, OWNER, "photos", input)
	testing.expect(t, err.cause == "app_delete_pending")
	steps(&w, 3)
	err = delete_app(&w.svc, OWNER, "photos", input)
	testing.expect(t, err.cause == "app_delete_pending", "offline alone does not abandon the run or its records")

	testing.expect(t, sqlite.exec(&w.conn, "DELETE FROM bridges WHERE bridge_id='brg_a';"))
	w.away["brg_a"] = shells.APP_BRIDGE_MISSING
	plan, err = preview_delete(&w.svc, OWNER, "photos")
	ok(t, err)
	if !testing.expect(t, len(plan.grants) == 2 && len(plan.volumes) == 1) do return
	testing.expect(t, plan.grants[0].removed && plan.grants[1].removed && plan.volumes[0].removed)
	steps(&w, 4)
	ok(t, delete_app(&w.svc, OWNER, "photos", input))
	_, err = get_app(&w.svc, OWNER, "photos")
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	_, _, err = get_run(&w.svc, OWNER, run)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
}

resolve_for_test :: proc(t: ^testing.T, w: ^World, who: contracts.Auth_Context, app_id: domain.App_ID, env, service: string) -> (Endpoint_Target, domain.Domain_Error) {
	uow, began, err := iface.unit_of_work_begin(&w.factory)
	if !testing.expect(t, began) do return {}, err
	defer tx_end(&uow)
	return endpoint_resolve(&uow.repos.apps, who, app_id, env, service)
}

@(test)
test_endpoint_resolve_reads_current_ready_generation :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)

	_, err := resolve_for_test(t, &w, OWNER, "app", "prod", "web")
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	testing.expect_value(t, err.message, "app not running")
	first := running(t, &w)
	initial, ie := resolve_for_test(t, &w, OWNER, "app", "prod", "web")
	ok(t, ie)
	testing.expect(t, initial.run_id == first && initial.bridge_id == "brg_a" && initial.port > 0 && initial.state == .Ready && initial.protocol == .HTTP)

	dev := running(t, &w, "dev")
	other_env, oe := resolve_for_test(t, &w, OWNER, "app", "dev", "web")
	ok(t, oe)
	testing.expect(t, other_env.run_id == dev && other_env.run_id != initial.run_id && other_env.port != initial.port)

	sim_exit(&w, "web", 3)
	steps(&w)
	_, gone := resolve_for_test(t, &w, OWNER, "app", "prod", "web")
	testing.expect_value(t, gone.code, domain.Error_Code.Conflict)
	steps(&w, 6)
	next, ne := resolve_for_test(t, &w, OWNER, "app", "prod", "web")
	ok(t, ne)
	testing.expect(t, next.run_id == first && next.generation > initial.generation && next.port != initial.port)

	// A newer production run without a ready endpoint must not fall back to
	// the preceding run's still-ready row or to the other environment.
	uow, began, _ := iface.unit_of_work_begin(&w.factory)
	if !testing.expect(t, began) do return
	r := &uow.repos.apps
	ok(t, r.run_request_stop(r.ctx, "alice", first, {.User, "alice"}))
	ok(t, r.run_create(r.ctx, {
		run_id = "replacement", app_id = "app", env_id = "prod", owner_user_id = "alice",
		version_id = "v1", source = .Published, commit_sha = SHA, status = .Starting,
		desired = .Running, started_by = {.User, "alice"}, created_at = "2026-12-02T10:00:00Z",
	}))
	ok(t, tx_commit(&uow))
	_, no_fallback := resolve_for_test(t, &w, OWNER, "app", "prod", "web")
	testing.expect_value(t, no_fallback.code, domain.Error_Code.Conflict)
}

@(test)
test_endpoint_resolve_authorizes_and_hides_deleted_apps :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w: World
	if !open_world(t, &w) do return
	defer close_world(&w)
	uow, began, _ := iface.unit_of_work_begin(&w.factory)
	if !testing.expect(t, began) do return
	_, foreign_err := endpoint_resolve(&uow.repos.apps, {kind = .Session, user_id = "bob"}, "app", "prod", "web")
	_, machine := endpoint_resolve(&uow.repos.apps, {kind = .Bridge_Token, user_id = "alice"}, "app", "prod", "web")
	testing.expect_value(t, foreign_err.code, domain.Error_Code.Not_Found)
	testing.expect_value(t, machine.code, domain.Error_Code.Not_Found)
	repo := &uow.repos.apps
	for env_id in ([2]domain.App_Env_ID{"prod", "dev"}) {
		ok(t, repo.grant_set(repo.ctx, {env_id = env_id, owner_user_id = "alice", bridge_id = "brg_a"}, false))
	}
	ok(t, tx_commit(&uow))

	// An app with no runs has no active resources to stop before deletion.
	ok(t, delete_app(&w.svc, OWNER, "photos", {confirm = "photos"}))
	_, deleted := resolve_for_test(t, &w, OWNER, "app", "prod", "web")
	testing.expect_value(t, deleted.code, domain.Error_Code.Not_Found)
	testing.expect_value(t, deleted.message, foreign_err.message)
}
