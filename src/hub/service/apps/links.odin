package apps

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"

// Secret links (docs/app-links.md): the owner makes and ends them, the gateway opens an app with one.

LINK_AUDIT_MAX :: 200

// create_link makes a link for the published environment. The token is returned here and never again.
// hours 0 is until revoked. ref is the app's id or slug, env_name must be "prod".
create_link :: proc(svc: ^Service, auth: contracts.Auth_Context, ref, env_name: string, hours: int) -> (link: domain.App_Link, label, token: string, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = app_scope(svc, auth, .Share, ref)
	if err.code != .None do return
	defer scope_close(&s)
	if s.env, err = named_env(&s, env_name); err.code != .None do return
	if s.env.name != .Prod do return {}, "", "", domain.domain_error(.Validation_Failed, "only the published environment (prod) can have a link")
	if hours < 0 || hours > domain.APP_LINK_HOURS_MAX do return {}, "", "", domain.domain_error(.Validation_Failed, "expires_in_hours must be 1 to 8784, or left out for a link that lasts until revoked")
	if s.app.state != .Active do return {}, "", "", refuse("app_archived", "the app is archived")
	if s.app.newest_version_id != "" {
		version: domain.App_Version
		if version, err = s.repo.version_get(s.repo.ctx, s.owner, s.app.newest_version_id); err.code != .None do return
		if p, known := stored_package(s.repo, s.owner, s.app.app_id, version.commit_sha); known && exposed_process(&p) == nil {
			return {}, "", "", refuse("not_exposed", "a link needs an app that exposes exactly one process; scripts have none")
		}
	}
	now := platform.clock_now(svc.clock)
	links: []domain.App_Link
	if links, err = s.repo.link_list(s.repo.ctx, s.owner, s.env.env_id); err.code != .None do return
	active := 0
	for l in links do if domain.app_link_state(l, now) == .Active do active += 1
	if active >= domain.APP_LINKS_PER_ENV do return {}, "", "", refuse("link_limit", "this app has 20 active links; revoke one first")

	raw: [domain.APP_LINK_TOKEN_BYTES]byte
	filled := svc.random(raw[:]) if svc.random != nil else platform.random_bytes(raw[:])
	if !filled do return {}, "", "", fail_internal("no randomness for the link")
	secret := strings.concatenate({domain.APP_LINK_TOKEN_PREFIX, platform.hex_encode(raw[:], context.temp_allocator)})
	link = {
		link_id = domain.App_Link_ID(platform.generate_id(svc.ids, "applnk_")), app_id = s.app.app_id, env_id = s.env.env_id, owner_user_id = s.owner,
		token_hash = domain.app_link_token_hash(secret), created_by = s.actor, created_at = now,
	}
	if hours > 0 {
		known: bool
		if link.expires_at, known = platform.expires_at_after_seconds_from(now, hours * 3600); !known do return {}, "", "", fail_internal("the clock could not be read")
	}
	if err = s.repo.link_create(s.repo.ctx, link); err.code != .None do return {}, "", "", err
	if err = link_note(&s, link.link_id, .Created, now); err.code != .None do return {}, "", "", err
	if err = scope_commit(svc, &s); err.code != .None do return {}, "", "", err
	return link, s.env.url_label, secret, {}
}

// may_share says whether a principal could make a link for an app, without making one.
may_share :: proc(svc: ^Service, auth: contracts.Auth_Context, ref: string) -> domain.Domain_Error {
	context.allocator = context.temp_allocator
	s, err := app_scope(svc, auth, .Share, ref)
	if err.code == .None do scope_close(&s)
	return err
}

// Link_View is a link as its owner sees it; the token's hash is left out of it.
Link_View :: struct {
	link:  domain.App_Link,
	state: domain.App_Link_State,
}

list_links :: proc(svc: ^Service, auth: contracts.Auth_Context, ref, env_name: string) -> (views: []Link_View, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = app_scope(svc, auth, .View, ref)
	if err.code != .None do return
	defer scope_close(&s)
	if s.env, err = named_env(&s, env_name); err.code != .None do return
	links: []domain.App_Link
	if links, err = s.repo.link_list(s.repo.ctx, s.owner, s.env.env_id); err.code != .None do return
	now := platform.clock_now(svc.clock)
	views = make([]Link_View, len(links))
	for l, i in links {
		views[i] = {l, domain.app_link_state(l, now)}
		views[i].link.token_hash = ""
	}
	return
}

// link_audit lists what happened to the links of an environment, newest first.
link_audit :: proc(svc: ^Service, auth: contracts.Auth_Context, ref, env_name: string) -> (events: []domain.App_Link_Event, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = app_scope(svc, auth, .View, ref)
	if err.code != .None do return
	defer scope_close(&s)
	if s.env, err = named_env(&s, env_name); err.code != .None do return
	return s.repo.link_event_list(s.repo.ctx, s.owner, s.env.env_id, LINK_AUDIT_MAX)
}

// revoke_link ends a link for good. Its open streams end at their next check. Revoking again does nothing.
revoke_link :: proc(svc: ^Service, auth: contracts.Auth_Context, ref, env_name: string, link_id: domain.App_Link_ID) -> (err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = app_scope(svc, auth, .Share, ref)
	if err.code != .None do return
	defer scope_close(&s)
	if s.env, err = named_env(&s, env_name); err.code != .None do return
	links: []domain.App_Link
	if links, err = s.repo.link_list(s.repo.ctx, s.owner, s.env.env_id); err.code != .None do return
	found := false
	for l in links do found |= l.link_id == link_id
	if !found do return domain.domain_error(.Not_Found, "link not found")
	if _, err = link_end(&s, link_id, platform.clock_now(svc.clock)); err.code != .None do return
	return scope_commit(svc, &s)
}

// turn_off_links revokes every link of the owner, of every app.
turn_off_links :: proc(svc: ^Service, auth: contracts.Auth_Context) -> (count: int, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = own_scope(svc, auth, .Share)
	if err.code != .None do return
	defer scope_close(&s)
	links: []domain.App_Link
	if links, err = s.repo.link_list(s.repo.ctx, s.owner, ""); err.code != .None do return
	now := platform.clock_now(svc.clock)
	for l in links {
		ended: bool
		if ended, err = link_end(&s, l.link_id, now); err.code != .None do return 0, err
		if ended do count += 1
	}
	return count, scope_commit(svc, &s)
}

@(private = "file")
link_end :: proc(s: ^Scope, link_id: domain.App_Link_ID, now: string) -> (ended: bool, err: domain.Domain_Error) {
	ended, err = s.repo.link_revoke(s.repo.ctx, s.owner, link_id, now)
	if err.code == .None && ended do err = link_note(s, link_id, .Revoked, now)
	return
}

@(private = "file")
link_note :: proc(s: ^Scope, link_id: domain.App_Link_ID, action: domain.App_Link_Action, now: string) -> domain.Domain_Error {
	return s.repo.link_event_add(s.repo.ctx, {link_id = link_id, owner_user_id = s.owner, action = action, actor_kind = domain.APP_ACTOR_KIND_NAMES[s.actor.kind], actor_id = s.actor.id, at = now})
}

@(private = "file")
named_env :: proc(s: ^Scope, name: string) -> (env: domain.App_Env, err: domain.Domain_Error) {
	envs: []domain.App_Env
	if envs, err = s.repo.env_list(s.repo.ctx, s.owner, s.app.app_id); err.code != .None do return
	for candidate in envs do if domain.APP_ENV_NAMES[candidate.name] == name do return candidate, {}
	return {}, domain.domain_error(.Not_Found, "the environment is prod or dev")
}

// Link_Visit is what a token leads to at one host.
Link_Visit :: struct {
	link_id: domain.App_Link_ID, // set for a token that exists, also when it is refused
	owner:   domain.User_ID,
	state:   Open_State,
	target:  Open_Target,
}

// visit answers one request with a token at the host of `label`. Every refusal is the same Forbidden.
// enter is the first visit, when the token is exchanged for the cookie: only that one is recorded.
visit :: proc(svc: ^Service, label, token: string, enter := false, client_ip := "") -> (v: Link_Visit, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	if v, err = visit_stored(svc, label, token, enter, client_ip); err.code != .None do return
	if !gateway_enabled(svc, v.owner) do err = domain.domain_error(.Forbidden, LINK_ENDED_MESSAGE)
	return
}

@(private = "file")
visit_stored :: proc(svc: ^Service, label, token: string, enter: bool, client_ip: string) -> (v: Link_Visit, err: domain.Domain_Error) {
	if !domain.app_link_token_valid(token) do return {}, domain.domain_error(.Forbidden, LINK_ENDED_MESSAGE)
	hash := domain.app_link_token_hash(token)
	uow, began, begin_err := iface.unit_of_work_begin(svc.factory)
	if !began do return {}, begin_err
	defer tx_end(&uow)
	repo := &uow.repos.apps
	link, link_err := repo.link_by_hash_unchecked(repo.ctx, hash)
	if link_err.code == .Not_Found do return {}, domain.domain_error(.Forbidden, LINK_ENDED_MESSAGE)
	if link_err.code != .None do return {}, link_err
	v.link_id, v.owner = link.link_id, link.owner_user_id
	env, env_err := repo.env_by_label_unchecked(repo.ctx, label)
	app: domain.App
	if env_err.code == .None do app, env_err = repo.get(repo.ctx, env.owner_user_id, env.app_id)
	if env_err.code != .None && env_err.code != .Not_Found do return v, env_err
	now := platform.clock_now(svc.clock)
	_, err = app_authorize_link(link, .Open, app, env, now)
	if enter {
		action: domain.App_Link_Action = .Opened if err.code == .None else .Refused
		note := repo.link_event_add(repo.ctx, {link_id = link.link_id, owner_user_id = link.owner_user_id, action = action, actor_kind = domain.APP_LINK_VISITOR, client_ip = client_ip, at = now})
		if note.code == .None && err.code == .None do note = repo.link_opened(repo.ctx, link.owner_user_id, link.link_id, now)
		// A visit that cannot be recorded does not happen.
		if note.code != .None do return v, note
	}
	if err.code == .None {
		state_err: domain.Domain_Error
		if v.state, v.target, state_err = open_state(repo, app, env); state_err.code != .None do return v, state_err
	}
	if enter do if commit := tx_commit(&uow); commit.code != .None do return v, commit
	return v, err
}

// visit_may_stay is stream_may_stay for a visitor: the link must still work too.
visit_may_stay :: proc(svc: ^Service, label, token: string, opened: Open_Target) -> bool {
	v, err := visit(svc, label, token)
	return err.code == .None && target_stays(v.state, v.target, opened)
}
