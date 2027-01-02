package agent

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import fleet_settings "odin_test:hub/service/fleet_settings"

// An agent nobody configured starts on what the owner last picked on that
// machine; an explicit choice, or a pick that cannot launch there, is not replaced.
@(test)
test_unconfigured_agent_uses_the_last_picked_runtime :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		payload: string
		users := iface.User_Repository{ctx = &payload, launch_preferences_get = proc(ctx: rawptr, owner: string) -> (string, domain.Domain_Error) {
			text := make([]u8, len((^string)(ctx)^)); copy(text, (^string)(ctx)^)
			return string(text), {}
		}}
		h.service.users = &users
		check :: proc(t: ^testing.T, h: ^Start_Test, legacy: domain.Fleet_Runtime, want_source: string) -> domain.Fleet_Runtime {
			s := fleet_service(&h.service)
			got, err := fleet_settings.resolve(&s, "owner", "brg", "agt", legacy)
			testing.expect(t, err.code == .None, err.message)
			testing.expect_value(t, got.source, want_source)
			return got.runtime
		}
		payload = `{}`
		first := check(t, h, {}, "catalog_default")
		payload = `{"runtimes":[{"bridge_id":"brg","provider":"codex","model":"gpt-6.1-sol"}]}`
		last := check(t, h, {}, "last_used")
		testing.expect(t, last.provider == "codex" && last.model == "gpt-6.1-sol")
		payload = `{"runtimes":[{"bridge_id":"brg","provider":"gone","model":"m"}]}`
		fallback := check(t, h, {}, "catalog_default")
		testing.expect(t, fallback.provider == first.provider && fallback.model == first.model)
		payload = `{"runtimes":[{"bridge_id":"brg","provider":"gone","model":"m"}]}`
		named := check(t, h, {provider = first.provider, model = first.model}, "legacy")
		testing.expect_value(t, named.provider, first.provider)
	})
}
