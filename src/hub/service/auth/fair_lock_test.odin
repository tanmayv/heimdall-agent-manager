package auth

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import user_service "odin_test:hub/service/user"
import budget "odin_test:lib/budget"

@(test)
test_session_resolver_labels_owner_before_followup_db_work :: proc(t: ^testing.T) {
	Observations :: struct {lookup_owner, user_owner, touch_owner: string}
	observed: Observations
	user_repo := iface.User_Repository{
		ctx = &observed,
		get_by_id = proc(ctx: rawptr, id: domain.User_ID) -> (domain.User, bool, domain.Domain_Error) {
			(^Observations)(ctx).user_owner = budget.db_owner()
			return auth_test_get_user(nil, id)
		},
	}
	sessions := iface.Session_Repository{
		ctx = &observed,
		get_session = proc(ctx: rawptr, hash: string) -> (iface.User_Session, bool, domain.Domain_Error) {
			(^Observations)(ctx).lookup_owner = budget.db_owner()
			return {user_id = "alice", expires_at_ms = max(i64), idle_expires_at_ms = max(i64)}, true, {}
		},
		touch_session = proc(ctx: rawptr, hash: string, now_ms, idle_expires_at_ms: i64) -> domain.Domain_Error {
			(^Observations)(ctx).touch_owner = budget.db_owner()
			return {}
		},
	}
	user_svc := user_service.new_user_service_basic(&user_repo, nil, nil)
	service := new_auth_service({}, &user_svc)
	service.sessions = &sessions
	service.web.enabled = true
	budget.scope_begin(nil, "")
	defer budget.scope_end()
	_, ok, _ := resolve_session_auth(&service, "session-fixture-not-a-real-token-0000")
	testing.expect(t, ok)
	testing.expect_value(t, observed.lookup_owner, "")
	testing.expect_value(t, observed.user_owner, "alice")
	testing.expect_value(t, observed.touch_owner, "alice")
	testing.expect_value(t, budget.db_owner(), "")
	testing.expect_value(t, budget.scope_owner(), "")
}
