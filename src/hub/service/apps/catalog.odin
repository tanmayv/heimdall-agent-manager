package apps

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"

// The owner's apps: create, list, settings, machines and grants. Every entry calls app_authorize first.

URL_LABEL_ATTEMPTS :: 8
APP_GRANT_OP_PUT :: "app_grant"
APP_GRANT_OP_REMOVE :: "app_grant_remove"
SEALED_GRANT_MAX_BYTES :: 16 * 1024 // as the bridge allows

// own_scope begins a unit of work for a principal's own apps.
@(private)
own_scope :: proc(svc: ^Service, auth: contracts.Auth_Context, action: Action) -> (s: Scope, err: domain.Domain_Error) {
	// Not an app yet: who may act on an own app may list and create one.
	if _, err = app_authorize(auth, action, {app_id = "own", owner_user_id = domain.User_ID(auth.user_id)}); err.code != .None do return
	began: bool
	s.uow, began, err = iface.unit_of_work_begin(svc.factory)
	if !began do return {}, err
	s.repo, s.owner = &s.uow.repos.apps, domain.User_ID(auth.user_id)
	s.actor, _ = app_actor(auth)
	return s, {}
}

// app_scope is own_scope for one app, by its id or slug. A slug never holds an underscore, an id always does.
@(private)
app_scope :: proc(svc: ^Service, auth: contracts.Auth_Context, action: Action, ref: string) -> (s: Scope, err: domain.Domain_Error) {
	began: bool
	s.uow, began, err = iface.unit_of_work_begin(svc.factory)
	if !began do return {}, err
	defer if err.code != .None do tx_end(&s.uow)
	s.repo, s.owner = &s.uow.repos.apps, domain.User_ID(auth.user_id)
	if strings.contains(ref, "_") do s.app, err = s.repo.get(s.repo.ctx, s.owner, domain.App_ID(ref))
	else do s.app, err = s.repo.get_by_slug(s.repo.ctx, s.owner, ref)
	if err.code != .None && err.code != .Not_Found do return
	// A missing row leaves an empty app, which authorize answers like a foreign one.
	_, err = app_authorize(auth, action, s.app)
	if err.code == .None && action == .Configure && s.app.deleting do err = app_delete_locked()
	s.actor, _ = app_actor(auth)
	return
}

Create_App :: struct {
	project_id:                domain.Project_ID,
	name, description:         string, // may be vault-sealed
	manifest_path:             string, // .ninjy/apps/<slug>.json; it gives the slug
	release_kind, release_ref: string,
}

// create_app records an app and its two environments. The manifest itself stays in git: the Hub
// learns its names from a bridge, under a grant.
create_app :: proc(svc: ^Service, auth: contracts.Auth_Context, input: Create_App) -> (app: domain.App, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = own_scope(svc, auth, .Configure)
	if err.code != .None do return
	defer scope_close(&s)
	slug, path_ok := domain.app_manifest_slug(input.manifest_path)
	if !path_ok do return {}, domain.domain_error(.Validation_Failed, "manifest_path must be .ninjy/apps/<slug>.json, with a slug of a-z, 0-9 and inner dashes")
	now := platform.clock_now(svc.clock)
	app = {
		app_id = domain.App_ID(platform.generate_id(svc.ids, "app_")), owner_user_id = s.owner, project_id = input.project_id,
		slug = slug, name = input.name, description = input.description, manifest_path = input.manifest_path, created_at = now, updated_at = now,
	}
	if err = set_release(&app, input.release_kind, input.release_ref); err.code != .None do return {}, err
	if _, lookup := s.repo.get_by_slug(s.repo.ctx, s.owner, slug); lookup.code == .None do return {}, refuse("app_exists", "you already have an app with this name")
	if err = s.repo.create(s.repo.ctx, app); err.code != .None {
		if err.code == .Not_Found do err.message = "project not found"
		return {}, err
	}
	for name in domain.App_Env_Name {
		if err = create_env(svc, &s, app.app_id, name, now); err.code != .None do return {}, err
	}
	s.app = app
	return app, scope_commit(svc, &s)
}

@(private)
create_env :: proc(svc: ^Service, s: ^Scope, app_id: domain.App_ID, name: domain.App_Env_Name, now: string) -> (err: domain.Domain_Error) {
	env := domain.App_Env {
		env_id = domain.App_Env_ID(platform.generate_id(svc.ids, "appenv_")), app_id = app_id, owner_user_id = s.owner, name = name,
		desired_changed_by = s.actor, desired_changed_at = now, created_at = now,
	}
	for _ in 0 ..< URL_LABEL_ATTEMPTS {
		random: bool
		env.url_label, random = url_label(svc)
		if !random do return fail_internal("no randomness for the app's address")
		// The label is unique across the Hub; the app is new, so nothing else can clash.
		if err = s.repo.env_create(s.repo.ctx, env); err.code != .Conflict do return err
	}
	return fail_internal("no free address for the app")
}

// url_label is the app's address: random, never chosen or edited.
@(private)
url_label :: proc(svc: ^Service) -> (label: string, ok: bool) {
	// Bytes past the last whole multiple are dropped, so every character is equally likely.
	LIMIT :: 256 - 256 % len(domain.APP_URL_LABEL_ALPHABET)
	out := make([dynamic]byte, 0, domain.APP_URL_LABEL_LENGTH, context.temp_allocator)
	for _ in 0 ..< 16 {
		bytes: [2 * domain.APP_URL_LABEL_LENGTH]byte
		filled := svc.random(bytes[:]) if svc.random != nil else platform.random_bytes(bytes[:])
		if !filled do return "", false
		for b in bytes {
			if int(b) >= LIMIT do continue
			alphabet := domain.APP_URL_LABEL_ALPHABET
			append(&out, alphabet[int(b) % len(domain.APP_URL_LABEL_ALPHABET)])
			if len(out) == domain.APP_URL_LABEL_LENGTH do return string(out[:]), true
		}
	}
	return "", false
}

@(private)
set_release :: proc(app: ^domain.App, kind, ref: string) -> domain.Domain_Error {
	parsed, known := domain.app_enum_parse(domain.APP_RELEASE_KIND_NAMES, kind)
	if !known do return domain.domain_error(.Validation_Failed, "the publish rule must be a branch or a tag")
	if app.release_kind != parsed || app.release_ref != ref do app.newest_version_id, app.checked_at, app.check_error = "", "", ""
	app.release_kind, app.release_ref = parsed, ref
	return {}
}

Update_App :: struct {
	name, description:         Maybe(string),
	release_kind, release_ref: string, // both or neither
}

// update_app changes settings. A new publish rule takes effect with the next look; the owner must grant
// the app again, because a grant names the rule.
update_app :: proc(svc: ^Service, auth: contracts.Auth_Context, ref: string, input: Update_App) -> (app: domain.App, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = app_scope(svc, auth, .Configure, ref)
	if err.code != .None do return
	defer scope_close(&s)
	app = s.app
	if name, given := input.name.?; given do app.name = name
	if description, given := input.description.?; given do app.description = description
	if input.release_kind != "" || input.release_ref != "" {
		if err = set_release(&app, input.release_kind, input.release_ref); err.code != .None do return {}, err
	}
	app.updated_at = platform.clock_now(svc.clock)
	if err = s.repo.update(s.repo.ctx, app); err.code != .None do return {}, err
	return app, scope_commit(svc, &s)
}

// App_View is an app as its owner sees it.
App_View :: struct {
	app:    domain.App,
	newest: Maybe(domain.App_Version),
	envs:   []Env_View,
}

Env_View :: struct {
	env:              domain.App_Env,
	run:              Maybe(domain.App_Run), // the newest run of the app itself
	update_available: bool, // it runs, and the publish rule names another version; used on the next start
	bindings:         []domain.App_Binding,
	granted_on:       []domain.App_Grant_Flag,
}

@(private)
view_of :: proc(s: ^Scope, app: domain.App) -> (view: App_View, err: domain.Domain_Error) {
	view.app = app
	if app.newest_version_id != "" {
		version: domain.App_Version
		version, err = s.repo.version_get(s.repo.ctx, s.owner, app.newest_version_id)
		if err.code != .None do return
		view.newest = version
	}
	envs: []domain.App_Env
	envs, err = s.repo.env_list(s.repo.ctx, s.owner, app.app_id)
	if err.code != .None do return
	view.envs = make([]Env_View, len(envs))
	for env, i in envs {
		e := &view.envs[i]
		e.env = env
		run, run_err := s.repo.run_latest_app(s.repo.ctx, s.owner, env.env_id)
		if run_err.code == .None {
			e.run = run
			e.update_available = env.name == .Prod && app.newest_version_id != "" && run.version_id != app.newest_version_id &&
				domain.app_run_is_open(run) && run.desired == .Running && run.status != .Failed
		} else if run_err.code != .Not_Found do return {}, run_err
		e.bindings, err = s.repo.binding_list(s.repo.ctx, s.owner, env.env_id)
		if err.code != .None do return
		e.granted_on, err = s.repo.grant_list(s.repo.ctx, s.owner, env.env_id)
		if err.code != .None do return
	}
	return
}

// list_apps lists the principal's own apps, all or those of one project.
list_apps :: proc(svc: ^Service, auth: contracts.Auth_Context, project_id: domain.Project_ID) -> (views: []App_View, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = own_scope(svc, auth, .View)
	if err.code != .None do return
	defer scope_close(&s)
	apps: []domain.App
	apps, err = s.repo.list(s.repo.ctx, s.owner, project_id)
	if err.code != .None do return
	list := make([dynamic]App_View, 0, len(apps))
	for app in apps {
		if allowed, _ := app_authorize(auth, .View, app); !allowed do continue
		view: App_View
		view, err = view_of(&s, app)
		if err.code != .None do return nil, err
		append(&list, view)
	}
	return list[:], {}
}

get_app :: proc(svc: ^Service, auth: contracts.Auth_Context, ref: string) -> (view: App_View, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = app_scope(svc, auth, .View, ref)
	if err.code != .None do return
	defer scope_close(&s)
	return view_of(&s, s.app)
}

// find_env is the environment of an app a caller names by its id or slug and "prod" or "dev".
find_env :: proc(svc: ^Service, auth: contracts.Auth_Context, ref, name: string) -> (app: domain.App, env: domain.App_Env, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = app_scope(svc, auth, .View, ref)
	if err.code != .None do return
	defer scope_close(&s)
	envs: []domain.App_Env
	envs, err = s.repo.env_list(s.repo.ctx, s.owner, s.app.app_id)
	for candidate in envs do if domain.APP_ENV_NAMES[candidate.name] == name do return s.app, candidate, {}
	if err.code == .None do err = domain.domain_error(.Not_Found, "the environment is prod or dev")
	return
}

// bind places a role on a bridge; an empty bridge removes the binding. It counts from the next start.
bind :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, role: string, bridge_id: domain.Bridge_ID) -> domain.Domain_Error {
	context.allocator = context.temp_allocator
	s, err := scope_open(svc, auth, .Configure, env_id)
	if err.code != .None do return err
	defer scope_close(&s)
	if bridge_id == "" do err = s.repo.binding_remove(s.repo.ctx, s.owner, env_id, role)
	else do err = s.repo.binding_set(s.repo.ctx, {env_id = env_id, owner_user_id = s.owner, role = role, bridge_id = bridge_id, updated_at = platform.clock_now(svc.clock)})
	if err.code != .None do return err
	return scope_commit(svc, &s)
}

// put_grant passes a sealed grant, or its removal, to a bridge and keeps the flag that shows it. Only
// the bridge opens it, checks it and decides (docs/app-grants.md).
put_grant :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, bridge_id: domain.Bridge_ID, remove: bool, sealed: string) -> domain.Domain_Error {
	context.allocator = context.temp_allocator
	mutation := owner_mutation_lock(svc, auth.user_id)
	defer owner_mutation_unlock(svc, mutation)
	if bridge_id == "" do return domain.domain_error(.Validation_Failed, "bridge_id is required")
	if len(sealed) > SEALED_GRANT_MAX_BYTES || !strings.has_prefix(sealed, "vault:") do return domain.domain_error(.Validation_Failed, "a grant must be sealed and at most 16 KiB")
	s, err := scope_open(svc, auth, .Configure, env_id)
	if err.code != .None do return err
	app := s.app
	scope_close(&s)
	target := run_target(app, {owner_user_id = app.owner_user_id, bridge_id = bridge_id, app_id = app.app_id, env_id = env_id})
	if err = svc.machine.grant(svc.machine.ctx, target, APP_GRANT_OP_REMOVE if remove else APP_GRANT_OP_PUT, sealed); err.code != .None do return err

	s, err = scope_open(svc, auth, .Configure, env_id)
	if err.code != .None do return err
	defer scope_close(&s)
	if err = s.repo.grant_set(s.repo.ctx, {env_id = env_id, owner_user_id = s.owner, bridge_id = bridge_id, updated_at = platform.clock_now(svc.clock)}, !remove); err.code != .None do return err
	if err = scope_commit(svc, &s); err.code != .None do return err
	for run in s.open do nudge(svc, run.run_id) // what waited for the grant goes on
	return {}
}

// Grant_View is one bridge an environment is granted on or bound to. state is "granted", or the code
// why the bridge would refuse now (grant_missing, vault_locked, bridge_offline, ...).
Grant_View :: struct {
	bridge_id:         domain.Bridge_ID,
	flagged:           bool,
	granted_at, state: string,
}

// grant_status asks each bridge.
grant_status :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID) -> (views: []Grant_View, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .View, env_id)
	if err.code != .None do return
	defer scope_close(&s)
	flags: []domain.App_Grant_Flag
	bindings: []domain.App_Binding
	flags, err = s.repo.grant_list(s.repo.ctx, s.owner, env_id)
	if err.code == .None do bindings, err = s.repo.binding_list(s.repo.ctx, s.owner, env_id)
	if err.code != .None do return
	app := s.app
	scope_close(&s)

	list := make([dynamic]Grant_View)
	for flag in flags do append(&list, Grant_View{bridge_id = flag.bridge_id, flagged = true, granted_at = flag.updated_at})
	next: for binding in bindings {
		for view in list do if view.bridge_id == binding.bridge_id do continue next
		append(&list, Grant_View{bridge_id = binding.bridge_id})
	}
	for &view in list {
		// Reports under the grant in force, and changes nothing.
		_, refused := svc.machine.prepare_status(svc.machine.ctx, run_target(app, {owner_user_id = app.owner_user_id, bridge_id = view.bridge_id, app_id = app.app_id, env_id = env_id}), "")
		view.state = "granted" if refused.code == .None else error_reason(refused)
	}
	return list[:], {}
}
