package apps

import "core:time"
import "core:mem/virtual"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import shells "odin_test:hub/service/shell_session"

// Versions. A version is a commit that a bridge found under the app's publish rule. The Hub looks when
// the owner starts something, on request, and on a timer. A running app is never changed by a look.

CHECK_EVERY_SECONDS :: 10 * 60
CHECK_TICK :: time.Minute
CHECK_LIST_MAX :: 2000

// Look is one look at origin: what was found, or why not. A failed look is not an error of its caller.
Look :: struct {
	version_id: domain.App_Version_ID, // prod only
	commit_sha: string,
	reason:     string, // "" when it succeeded
	message:    string,
	offline:    bool, // the machine could not be asked
}

// look asks the machine the environment runs on. No unit of work is open while it waits.
@(private)
look :: proc(svc: ^Service, s: ^Scope, commit: string) -> (found: Look, err: domain.Domain_Error) {
	app, env := s.app, s.env
	role := ""
	if app.newest_version_id != "" {
		if newest, version_err := s.repo.version_get(s.repo.ctx, s.owner, app.newest_version_id); version_err.code == .None {
			if p, known := stored_package(s.repo, s.owner, app.app_id, newest.commit_sha); known && len(p.processes) > 0 do role = p.processes[0].role
		}
	}
	bridge_id, bridge_err := choose_bridge(s, role)
	scope_close(s)
	if bridge_err.code != .None do return failed_look(svc, app, env, bridge_err)
	wanted := shells.App_Release_Wanted{manifest_path = app.manifest_path, commit = commit}
	// The dev environment has its own grant, with a rule of its own.
	if env.name == .Prod do wanted.ref_kind, wanted.ref = domain.APP_RELEASE_KIND_NAMES[app.release_kind], app.release_ref
	target := run_target(app, {owner_user_id = app.owner_user_id, bridge_id = bridge_id, app_id = app.app_id, env_id = env.env_id})
	release, look_err := svc.machine.release(svc.machine.ctx, target, wanted)
	if look_err.code != .None do return failed_look(svc, app, env, look_err)
	if !domain.app_commit_valid(release.commit) || release.manifest_hash == "" || (commit != "" && release.commit != commit) do return failed_look(svc, app, env, {code = .Internal_Error, cause = "invalid_reply", message = "the bridge's answer could not be read"})
	text, encoded := package_encode(release.reported)
	if !encoded do return failed_look(svc, app, env, {code = .Internal_Error, cause = "invalid_reply", message = "the package is too large"})

	uow, began, begin_err := iface.unit_of_work_begin(svc.factory)
	if !began do return {}, begin_err
	defer tx_end(&uow)
	repo, owner := &uow.repos.apps, app.owner_user_id
	current: domain.App
	current, err = repo.get(repo.ctx, owner, app.app_id)
	if err.code != .None do return
	if env.name == .Prod && (current.release_kind != app.release_kind || current.release_ref != app.release_ref) {
		return {reason = "rule_changed", message = "the publish rule changed; try again"}, {}
	}
	now := platform.clock_now(svc.clock)
	found.commit_sha = release.commit
	if err = repo.package_put(repo.ctx, {app.app_id, owner, release.commit, release.manifest_hash, text, now}); err.code != .None do return
	if env.name == .Prod {
		found.version_id, err = record_version(svc, repo, current, release, now)
		if err.code != .None do return
		if commit == "" {
			current.newest_version_id, current.checked_at, current.check_error = found.version_id, now, ""
			if err = repo.update(repo.ctx, current); err.code != .None do return
		}
	}
	if err = tx_commit(&uow); err.code == .None do announce(svc, owner, app.app_id)
	return
}

// record_version returns the version of a commit, recording it the first time.
@(private)
record_version :: proc(svc: ^Service, repo: ^iface.App_Repository, app: domain.App, release: Release, now: string) -> (id: domain.App_Version_ID, err: domain.Domain_Error) {
	versions: []domain.App_Version
	versions, err = repo.version_list(repo.ctx, app.owner_user_id, app.app_id)
	if err.code != .None do return
	for v in versions do if v.commit_sha == release.commit do return v.version_id, {}
	id = domain.App_Version_ID(platform.generate_id(svc.ids, "appver_"))
	_, err = repo.version_create(repo.ctx, {
		version_id = id, app_id = app.app_id, owner_user_id = app.owner_user_id, source_ref = release.ref,
		commit_sha = release.commit, manifest_hash = release.manifest_hash, created_at = now,
	})
	return
}

// failed_look remembers why, for the owner to see, and keeps what was known.
@(private)
failed_look :: proc(svc: ^Service, app: domain.App, env: domain.App_Env, cause: domain.Domain_Error) -> (found: Look, err: domain.Domain_Error) {
	found = {reason = error_reason(cause), message = cause.message, offline = cause.code == .Bridge_Offline || cause.code == .Bridge_Timeout}
	if env.name != .Prod do return
	uow, began, begin_err := iface.unit_of_work_begin(svc.factory)
	if !began do return found, begin_err
	defer tx_end(&uow)
	current, get_err := uow.repos.apps.get(uow.repos.apps.ctx, app.owner_user_id, app.app_id)
	if get_err.code != .None do return found, get_err
	current.checked_at, current.check_error = platform.clock_now(svc.clock), found.reason
	if err = uow.repos.apps.update(uow.repos.apps.ctx, current); err.code != .None do return
	if err = tx_commit(&uow); err.code == .None do announce(svc, app.owner_user_id, app.app_id)
	return
}

// check_now looks for a new version.
check_now :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID) -> (found: Look, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .Run, env_id)
	if err.code != .None do return
	defer scope_close(&s)
	return look(svc, &s, "")
}

// Choice says what to run. With nothing set it is the newest published version in prod, and the newest
// commit of the granted rule in dev.
Choice :: struct {
	env_id:     domain.App_Env_ID,
	version:    int, // number; prod
	commit_sha: string, // dev
}

// Chosen is a Choice made exact. note is set when the machine could not be asked and the newest known
// version is used instead.
@(private)
Chosen :: struct {
	version_id: domain.App_Version_ID,
	commit_sha: string,
	note:       string,
}

@(private)
choose :: proc(svc: ^Service, s: ^Scope, choice: Choice) -> (chosen: Chosen, err: domain.Domain_Error) {
	if s.env.name == .Prod && choice.commit_sha != "" do return {}, domain.domain_error(.Validation_Failed, "prod runs published versions; run a commit in dev")
	if s.env.name == .Dev && choice.version != 0 do return {}, domain.domain_error(.Validation_Failed, "versions run in prod; name a commit to run in dev")
	if choice.commit_sha != "" && !domain.app_commit_valid(choice.commit_sha) do return {}, domain.domain_error(.Validation_Failed, "the commit must be a full commit id")
	if choice.version != 0 {
		version: domain.App_Version
		version, err = version_numbered(s, choice.version)
		return {version_id = version.version_id}, err
	}
	known := s.app.newest_version_id
	found: Look
	found, err = look(svc, s, choice.commit_sha)
	if err.code != .None do return
	if found.reason == "" do return {found.version_id, found.commit_sha if found.version_id == "" else "", ""}, {}
	if s.env.name == .Dev do return {"", choice.commit_sha, found.reason}, {} // resolved when it is prepared
	if known == "" || !look_may_pass(found.reason) do return {}, refuse(found.reason, found.message if found.message != "" else "no version is published yet")
	return {known, "", found.reason}, {}
}

// look_may_pass: the machine could not look now, which says nothing about the newest version. Any other
// answer is about the newest version itself, and an older one never takes its place unasked.
@(private)
look_may_pass :: proc(reason: string) -> bool {
	if refusal(reason) != .Wait do return false
	switch reason {
	case "manifest_invalid", "manifest_missing", "ref_not_found", "invalid_ref", "grant_mismatch", "rule_changed", "commit_not_published": return false
	}
	return true
}

@(private)
version_numbered :: proc(s: ^Scope, number: int) -> (version: domain.App_Version, err: domain.Domain_Error) {
	versions: []domain.App_Version
	versions, err = s.repo.version_list(s.repo.ctx, s.owner, s.app.app_id)
	if err.code != .None do return
	for v in versions do if v.number == number do return v, {}
	return {}, domain.domain_error(.Not_Found, "the app has no such version")
}

// run_app starts an app. One that already runs is left as it is, unless `replace` asks to run it anew.
// note says why the newest version could not be looked up, if so.
run_app :: proc(svc: ^Service, auth: contracts.Auth_Context, choice: Choice, replace := false) -> (run: domain.App_Run, note: string, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .Run, choice.env_id)
	if err.code != .None do return
	defer scope_close(&s)
	if s.app.state != .Active do return {}, "", refuse("app_archived", "the app is archived")
	if current := live_app_run(s.open); current != nil && !replace && choice.version == 0 && choice.commit_sha == "" do return current^, "", {}
	chosen: Chosen
	chosen, err = choose(svc, &s, choice)
	scope_close(&s)
	if err.code != .None do return
	run, err = start_app(svc, auth, {choice.env_id, chosen.version_id, chosen.commit_sha, replace})
	return run, chosen.note, err
}

// rollback runs an older version: the one asked for, or the one before the version that ran last.
rollback :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, number: int) -> (run: domain.App_Run, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .Run, env_id)
	if err.code != .None do return
	defer scope_close(&s)
	if s.env.name != .Prod do return {}, domain.domain_error(.Validation_Failed, "only prod has versions to roll back to")
	target: domain.App_Version
	if number != 0 {
		target, err = version_numbered(&s, number)
		if err.code != .None do return
	} else {
		last, last_err := s.repo.run_latest_app(s.repo.ctx, s.owner, env_id)
		if last_err.code != .None do return {}, refuse("no_previous_version", "the app never ran; name a version")
		versions: []domain.App_Version
		versions, err = s.repo.version_list(s.repo.ctx, s.owner, s.app.app_id)
		if err.code != .None do return
		reached := false
		for v in versions { // highest number first
			if reached && target.version_id == "" do target = v
			reached ||= v.version_id == last.version_id
		}
		if target.version_id == "" do return {}, refuse("no_previous_version", "there is no version before the one that ran last")
	}
	scope_close(&s)
	return start_app(svc, auth, {env_id = env_id, version_id = target.version_id, replace = true})
}

// run_script starts a script with the running app's version, else as run_app chooses.
// plain_only refuses a script with a file or secret input (REASON_INPUTS_NEED_UI).
run_script :: proc(svc: ^Service, auth: contracts.Auth_Context, choice: Choice, script, inputs_json: string, plain_only := false) -> (run: domain.App_Run, note: string, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .Run, choice.env_id)
	if err.code != .None do return
	defer scope_close(&s)
	chosen: Chosen
	if live_app_run(s.open) == nil || choice.version != 0 || choice.commit_sha != "" {
		chosen, err = choose(svc, &s, choice)
		if err.code != .None do return
	}
	scope_close(&s)
	run, err = start_script(svc, auth, {env_id = choice.env_id, script = script, inputs_json = inputs_json, version_id = chosen.version_id, commit_sha = chosen.commit_sha, plain_only = plain_only})
	return run, chosen.note, err
}

// list_versions is newest number first.
list_versions :: proc(svc: ^Service, auth: contracts.Auth_Context, ref: string) -> (versions: []domain.App_Version, newest: domain.App_Version_ID, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = app_scope(svc, auth, .View, ref)
	if err.code != .None do return
	defer scope_close(&s)
	versions, err = s.repo.version_list(s.repo.ctx, s.owner, s.app.app_id)
	return versions, s.app.newest_version_id, err
}

// get_package is the package of a commit, or of what would run now: the running app's, else the newest
// known one's, else (in dev) the last run's. known is false when no bridge reported it yet.
get_package :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, wanted := "") -> (p: Package, commit: string, known: bool, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .View, env_id)
	if err.code != .None do return
	defer scope_close(&s)
	if wanted != "" do commit = wanted
	else if run := live_app_run(s.open); run != nil do commit = run.commit_sha
	else if s.env.name == .Prod && s.app.newest_version_id != "" {
		version: domain.App_Version
		version, err = s.repo.version_get(s.repo.ctx, s.owner, s.app.newest_version_id)
		if err.code != .None do return
		commit = version.commit_sha
	} else {
		runs: []domain.App_Run
		runs, err = s.repo.run_list(s.repo.ctx, s.owner, env_id, 1)
		if err.code != .None do return
		if len(runs) > 0 do commit = runs[0].commit_sha
	}
	p, known = stored_package(s.repo, s.owner, s.app.app_id, commit)
	return
}

// check_due looks for new versions of every app that is due. A machine that could not be asked is not
// asked again for other apps in the same round.
check_due :: proc(svc: ^Service) {
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return
	defer tx_end(&uow)
	now, parsed := platform.parse_rfc3339_utc(platform.clock_now(svc.clock))
	if !parsed do return
	before := platform.format_rfc3339_utc(time.time_add(now, -CHECK_EVERY_SECONDS * time.Second))
	apps, err := uow.repos.apps.list_unchecked(uow.repos.apps.ctx, before, CHECK_LIST_MAX)
	tx_end(&uow)
	if err.code != .None do return
	away := make(map[domain.Bridge_ID]bool, context.temp_allocator)
	for app in apps {
		if svc.enabled == nil || !svc.enabled(svc.enabled_ctx, app.owner_user_id) do continue
		s: Scope
		if s.uow, began, _ = iface.unit_of_work_begin(svc.factory); !began do return
		s.repo, s.owner, s.app = &s.uow.repos.apps, app.owner_user_id, app
		envs, env_err := s.repo.env_list(s.repo.ctx, s.owner, app.app_id)
		for env in envs do if env.name == .Prod do s.env = env
		bridge, bridge_err := choose_bridge(&s, "")
		if env_err.code == .None && !(bridge_err.code == .None && away[bridge]) {
			found, _ := look(svc, &s, "")
			if found.offline do away[bridge] = true
		}
		scope_close(&s)
	}
}

// update_loop runs for the life of the process.
update_loop :: proc(svc: ^Service) {
	for {
		time.sleep(CHECK_TICK)
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil do continue
		allocator, temp := context.allocator, context.temp_allocator
		context.allocator, context.temp_allocator = virtual.arena_allocator(&scratch), virtual.arena_allocator(&scratch)
		check_due(svc)
		context.allocator, context.temp_allocator = allocator, temp
		virtual.arena_destroy(&scratch)
	}
}
