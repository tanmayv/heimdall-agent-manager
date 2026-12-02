package apps

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

// REQ-AZ-1/2/5: every principal against every action.
@(test)
test_app_authorize_table :: proc(t: ^testing.T) {
	Want :: enum {Owner, Not_Found, Unauthenticated}
	Case :: struct {
		name: string,
		who:  contracts.Auth_Context,
		want: Want,
	}
	cases := []Case {
		{"owner session", {kind = .Session, user_id = "owner"}, .Owner},
		{"owner bearer", {kind = .OIDC, user_id = "owner"}, .Owner},
		{"hub acting for owner", {kind = .Internal_User, user_id = "owner"}, .Owner},
		{"agent of owner", {kind = .Instance_Token, user_id = "owner", agent_instance_id = "inst_a", bridge_id = "brg_a"}, .Owner},
		{"other session", {kind = .Session, user_id = "other"}, .Not_Found},
		{"other bearer", {kind = .OIDC, user_id = "other"}, .Not_Found},
		{"hub acting for other", {kind = .Internal_User, user_id = "other"}, .Not_Found},
		{"agent of other owner", {kind = .Instance_Token, user_id = "other", agent_instance_id = "inst_b"}, .Not_Found},
		{"owner id differing in case", {kind = .Session, user_id = "Owner"}, .Not_Found},
		{"agent token without an instance", {kind = .Instance_Token, user_id = "owner"}, .Not_Found},
		{"owner's bridge", {kind = .Bridge_Token, user_id = "owner", bridge_id = "brg_a"}, .Not_Found},
		{"owner's enrollment", {kind = .Enrollment_Token, user_id = "owner"}, .Not_Found},
		{"unverified principal", {kind = .None, user_id = "owner"}, .Not_Found},
		{"nobody", {}, .Unauthenticated},
		{"session without a user", {kind = .Session}, .Unauthenticated},
	}
	app := domain.App{app_id = "app_1", owner_user_id = "owner"}
	for c in cases {
		for action in Action {
			ok, err := app_authorize(c.who, action, app)
			want := domain.Error_Code.None
			switch c.want {
			case .Owner: if (action == .Share || action == .Delete) && c.who.kind != .Session && c.who.kind != .OIDC do want = .Forbidden
			case .Not_Found: want = .Not_Found
			case .Unauthenticated: want = .Unauthenticated
			}
			testing.expectf(t, err.code == want, "%s / %v: want %v, got %v", c.name, action, want, err.code)
			testing.expectf(t, ok == (want == .None), "%s / %v: allowed must match the error", c.name, action)
			if want == .Not_Found do testing.expect_value(t, err.message, domain.APP_NOT_FOUND_MESSAGE)
		}
	}
}

@(test)
test_app_authorize_fails_closed :: proc(t: ^testing.T) {
	who := contracts.Auth_Context{kind = .Session, user_id = "owner"}
	ok, err := app_authorize(who, Action(99), domain.App{app_id = "app_1", owner_user_id = "owner"})
	testing.expect(t, !ok && err.code == .Not_Found, "an unknown action is refused")
	ok, err = app_authorize(who, .View, {})
	testing.expect(t, !ok && err.code == .Not_Found, "an app that was not loaded is refused")
	ok, err = app_authorize(who, .View, {app_id = "app_1"})
	testing.expect(t, !ok && err.code == .Not_Found, "an app without an owner belongs to nobody")
}

// REQ-AZ-3: the recorded actor is the principal, not the owner.
@(test)
test_app_actor :: proc(t: ^testing.T) {
	actor, ok := app_actor({kind = .Instance_Token, user_id = "owner", agent_instance_id = "inst_a"})
	testing.expect(t, ok)
	testing.expect_value(t, actor, domain.App_Actor{.Agent, "inst_a"})
	actor, ok = app_actor({kind = .Session, user_id = "owner"})
	testing.expect(t, ok)
	testing.expect_value(t, actor, domain.App_Actor{.User, "owner"})
	actor, ok = app_actor({kind = .Internal_User, user_id = "owner"})
	testing.expect(t, ok)
	testing.expect_value(t, actor, domain.App_Actor{.Internal, "owner"})
	_, ok = app_actor({kind = .Bridge_Token, user_id = "owner", bridge_id = "brg"})
	testing.expect(t, !ok)
}

// A visitor may open the published environment of an active link, and nothing else.
@(test)
test_app_authorize_link :: proc(t: ^testing.T) {
	NOW :: "2026-12-01T10:00:00Z"
	app := domain.App{app_id = "app_1", owner_user_id = "owner"}
	env := domain.App_Env{env_id = "env_1", app_id = "app_1", owner_user_id = "owner", name = .Prod}
	link := domain.App_Link{link_id = "l", app_id = "app_1", env_id = "env_1", owner_user_id = "owner"}
	for action in Action {
		allowed, err := app_authorize_link(link, action, app, env, NOW)
		testing.expectf(t, allowed == (action == .Open) && (err.code == .None) == allowed, "%v", action)
	}
	refused :: proc(t: ^testing.T, link: domain.App_Link, app: domain.App, env: domain.App_Env, loc := #caller_location) {
		allowed, err := app_authorize_link(link, .Open, app, env, NOW)
		testing.expect(t, !allowed && err.code == .Forbidden && err.message == LINK_ENDED_MESSAGE, loc = loc)
	}
	l, a, e := link, app, env
	l.expires_at = "2026-12-01T10:00:01Z"
	allowed, _ := app_authorize_link(l, .Open, app, env, NOW)
	testing.expect(t, allowed)
	l.expires_at = NOW
	refused(t, l, app, env)
	l = link
	l.revoked_at = NOW
	refused(t, l, app, env)
	l = link
	l.env_id = "env_2"
	refused(t, l, app, env)
	l = link
	l.owner_user_id = "other"
	refused(t, l, app, env)
	e.name = .Dev
	refused(t, link, app, e)
	a.state = .Archived
	refused(t, link, a, env)
	refused(t, {}, app, env)
	refused(t, link, {}, env)
	refused(t, link, app, {})
}
