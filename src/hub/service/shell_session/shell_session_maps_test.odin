package shell_session

// The in-memory session_owners / session_bridges maps own heap-cloned keys and
// values. These tests run under the test runner's tracking allocator, so a leaked
// clone or a mismatched free fails them.

import "core:sync"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
maps_session :: proc(id, owner, bridge: string) -> domain.Shell_Session {
	return domain.Shell_Session{session_id = id, owner_user_id = owner, bridge_id = bridge, kind = domain.Shell_Session_Kind_App}
}

// Tracking the same session_id twice (an app restart under one id) must replace the
// stored value in place, not insert a second clone over the first.
@(test)
test_shell_session_track_started_twice_replaces_in_place :: proc(t: ^testing.T) {
	svc := new_shell_session_service()
	defer shell_session_service_free(&svc)

	_shell_session_track_started(&svc, maps_session("sh_app_1", "owner_a", "brg_1"))
	_shell_session_track_started(&svc, maps_session("sh_app_1", "owner_a", "brg_2"))

	sync.mutex_lock(&svc.mu)
	defer sync.mutex_unlock(&svc.mu)
	testing.expect_value(t, len(svc.session_owners), 1)
	testing.expect_value(t, len(svc.session_bridges), 1)
	testing.expect_value(t, svc.session_owners["sh_app_1"], "owner_a")
	testing.expect_value(t, svc.session_bridges["sh_app_1"], "brg_2")
}

// handle_exited unlinks exactly the exiting session's entries by key and frees them,
// leaving every other tracked session in place.
@(test)
test_shell_session_handle_exited_unlinks_only_its_own_entries :: proc(t: ^testing.T) {
	svc := new_shell_session_service()
	defer shell_session_service_free(&svc)

	_shell_session_track_started(&svc, maps_session("sh_a", "owner_a", "brg_1"))
	_shell_session_track_started(&svc, maps_session("sh_b", "owner_a", "brg_1"))

	// A repository that finds no row: the exit is not applied, but the map entries
	// are unlinked before the row is read.
	repo := iface.Shell_Session_Repository{get = maps_get_none, get_by_id = maps_get_by_id_none}
	svc.repo = &repo
	_ = shell_session_handle_exited(&svc, "sh_a", "brg_1", domain.Shell_Session_Status_Exited, 0, true)

	sync.mutex_lock(&svc.mu)
	defer sync.mutex_unlock(&svc.mu)
	_, a_owner := svc.session_owners["sh_a"]
	_, a_bridge := svc.session_bridges["sh_a"]
	testing.expect(t, !a_owner && !a_bridge, "the exiting session's entries are gone")
	testing.expect_value(t, svc.session_owners["sh_b"], "owner_a")
	testing.expect_value(t, svc.session_bridges["sh_b"], "brg_1")
}

@(private = "file")
maps_get_none :: proc(ctx: rawptr, owner_user_id, session_id: string) -> (domain.Shell_Session, bool, domain.Domain_Error) {
	return {}, false, {}
}

@(private = "file")
maps_get_by_id_none :: proc(ctx: rawptr, bridge_id, session_id: string) -> (domain.Shell_Session, bool, domain.Domain_Error) {
	return {}, false, {}
}
