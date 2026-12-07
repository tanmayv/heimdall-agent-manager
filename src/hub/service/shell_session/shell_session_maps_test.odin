package shell_session

// session_owners / session_bridges own their keys and values through
// svc.session_map_allocator (the heap in production). The heap is not wrapped by the
// test runner's tracking allocator, so these tests inject their own
// mem.Tracking_Allocator and require zero live allocations and zero bad frees once
// the service is freed: a leaked clone or a mismatched free fails them.

import "core:mem"
import "core:sync"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
maps_session :: proc(id, owner, bridge: string) -> domain.Shell_Session {
	return domain.Shell_Session{session_id = id, owner_user_id = owner, bridge_id = bridge, kind = domain.Shell_Session_Kind_App}
}

// maps_expect_no_leaks reports every allocation the service still holds after
// shell_session_service_free, and every free of memory the tracker never handed out.
@(private = "file")
maps_expect_no_leaks :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator) {
	testing.expectf(t, len(track.allocation_map) == 0, "session maps leaked %d allocation(s)", len(track.allocation_map))
	testing.expectf(t, len(track.bad_free_array) == 0, "session maps made %d bad free(s)", len(track.bad_free_array))
}

// Tracking the same session_id twice (an app restart under one id) must replace the
// stored value in place, not insert a second clone over the first. Inserting
// m[clone(key)] = clone(value) over an existing key keeps the first key and leaks the
// new key clone plus the old value: 2 live allocations after free.
@(test)
test_shell_session_track_started_twice_replaces_in_place :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	{
		svc := new_shell_session_service(session_map_allocator = mem.tracking_allocator(&track))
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
	maps_expect_no_leaks(t, &track)
}

// handle_exited unlinks exactly the exiting session's entries by key and frees them
// with the map allocator, leaving every other tracked session in place.
@(test)
test_shell_session_handle_exited_unlinks_only_its_own_entries :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	{
		svc := new_shell_session_service(session_map_allocator = mem.tracking_allocator(&track))
		defer shell_session_service_free(&svc)

		_shell_session_track_started(&svc, maps_session("sh_a", "owner_a", "brg_1"))
		_shell_session_track_started(&svc, maps_session("sh_a", "owner_a", "brg_2"))
		_shell_session_track_started(&svc, maps_session("sh_b", "owner_a", "brg_1"))

		// A repository that finds no row: the exit is not applied, but the map entries
		// are unlinked before the row is read.
		repo := iface.Shell_Session_Repository{get = maps_get_none, get_by_id = maps_get_by_id_none}
		svc.repo = &repo
		_ = shell_session_handle_exited(&svc, "sh_a", "brg_2", domain.Shell_Session_Status_Exited, 0, true)

		sync.mutex_lock(&svc.mu)
		defer sync.mutex_unlock(&svc.mu)
		_, a_owner := svc.session_owners["sh_a"]
		_, a_bridge := svc.session_bridges["sh_a"]
		testing.expect(t, !a_owner && !a_bridge, "the exiting session's entries are gone")
		testing.expect_value(t, len(svc.session_owners), 1)
		testing.expect_value(t, svc.session_owners["sh_b"], "owner_a")
		testing.expect_value(t, svc.session_bridges["sh_b"], "brg_1")
	}
	maps_expect_no_leaks(t, &track)
}

@(private = "file")
maps_get_none :: proc(ctx: rawptr, owner_user_id, session_id: string) -> (domain.Shell_Session, bool, domain.Domain_Error) {
	return {}, false, {}
}

@(private = "file")
maps_get_by_id_none :: proc(ctx: rawptr, bridge_id, session_id: string) -> (domain.Shell_Session, bool, domain.Domain_Error) {
	return {}, false, {}
}
