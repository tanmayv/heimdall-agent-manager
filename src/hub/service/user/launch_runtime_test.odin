package user

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
Prefs_Store :: struct { payload: string }

// The last provider and model are kept per machine, newest first, and only for
// the owner's own machines.
@(test)
test_last_launch_runtime_is_remembered_per_machine :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	store := Prefs_Store{payload = "{}"}
	users := iface.User_Repository{
		ctx = &store,
		launch_preferences_get = proc(ctx: rawptr, owner: string) -> (string, domain.Domain_Error) { return strings.clone((^Prefs_Store)(ctx).payload), {} },
		launch_preferences_save = proc(ctx: rawptr, owner, payload: string) -> (bool, domain.Domain_Error) { (^Prefs_Store)(ctx).payload = strings.clone(payload); return true, {} },
	}
	agents_store: Prov_Agent_Store
	agents := iface.Agent_Repository{ctx = &agents_store, list_by_owner = fake_prov_agent_list_by_owner}
	bridges := iface.Bridge_Repository{get_bridge = proc(ctx: rawptr, id: string) -> (domain.Bridge, bool, domain.Domain_Error) {
		owner := "someone_else" if id == "brg_other" else "alice"
		return {bridge_id = strings.clone(id), owner_user_id = domain.User_ID(strings.clone(owner))}, true, {}
	}}
	service := User_Service{users = &users, agents = &agents, bridges = &bridges}
	alice := contracts.Auth_Context{kind = .Internal_User, user_id = "alice"}

	_, found := iface.last_launch_runtime(&users, "alice", "brg_mac")
	testing.expect(t, !found)
	for r in ([]domain.Launch_Runtime{
		{bridge_id = "brg_mac", provider = "claude", model = "sonnet"},
		{bridge_id = "brg_linux", provider = "codex", model = "gpt"},
		{bridge_id = "brg_mac", provider = "pi", model = "opencode-go/glm"},
	}) {
		_, saved, err := set_launch_runtime(&service, alice, r)
		testing.expect(t, saved, err.message)
	}
	prefs, _ := get_launch_preferences(&service, alice)
	if testing.expect_value(t, len(prefs.runtimes), 2) do testing.expect_value(t, prefs.runtimes[0].bridge_id, "brg_mac")
	mac, mac_found := iface.last_launch_runtime(&users, "alice", "brg_mac")
	testing.expect(t, mac_found && mac.provider == "pi" && mac.model == "opencode-go/glm")
	linux, _ := iface.last_launch_runtime(&users, "alice", "brg_linux")
	testing.expect_value(t, linux.provider, "codex")

	// Another selection keeps them.
	_, cleared, _ := set_launch_selection(&service, alice, "bridge_id", "brg_linux")
	testing.expect(t, cleared)
	kept, _ := iface.last_launch_runtime(&users, "alice", "brg_mac")
	testing.expect_value(t, kept.provider, "pi")

	_, ok, err := set_launch_runtime(&service, alice, {bridge_id = "brg_other", provider = "pi", model = "m"})
	testing.expect(t, !ok && err.code == .Not_Found)
	_, ok, err = set_launch_runtime(&service, alice, {bridge_id = "brg_mac", provider = "pi"})
	testing.expect(t, !ok && err.code == .Validation_Failed)
}
