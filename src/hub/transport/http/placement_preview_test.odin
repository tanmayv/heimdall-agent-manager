package http

// C4.1: GET /api/v1/placement/preview runs choose_bridge and admission with no side
// effects (no start, no hold change), and reports a user_stop hold with its hint.

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import platform "odin_test:hub/platform"
import placement "odin_test:hub/service/placement"
import project_service "odin_test:hub/service/project"
import provider_service "odin_test:hub/service/provider"
import rb "odin_test:hub/service/remote_bridge"

@(private = "file")
preview_refuse_user_stop :: proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {return {ok = false, reason = rb.ADMISSION_USER_STOP}}

@(test)
test_c41_placement_preview_has_no_side_effects :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "placement_preview"); defer wire_teardown(f)
	pi: sqlite.Provider_Repo_SQLite
	pr := sqlite.new_provider_repository(&pi, &f.conn)
	providers := provider_service.new_provider_service(&pr)
	registry: project_service.Bridge_Runtime_Registry
	defer project_service.bridge_runtime_registry_destroy(&registry)
	ri: sqlite.Remote_Bridge_Repo_SQLite
	rrepo := sqlite.new_remote_bridge_repository(&ri, &f.conn)
	clock := platform.real_clock()
	rsvc := rb.new_service(&rrepo, &clock)
	defer rb.start_state_destroy(&rsvc)
	_ = sqlite.exec(&f.conn, "DROP TRIGGER IF EXISTS remote_bridges_transition_guard;")
	// The owner's bridges are all offline; bridge_pin is the remote bridge, asleep,
	// with its seeded catalogue.
	for id in ([]string{f.bridge_pin, f.bridge_alt}) {
		bridge, found, e := iface.bridge_get_bridge(&f.br_repo, id)
		testing.expect(t, found, e.message)
		bridge.status = .Offline; bridge.revoked_at = ""; bridge.enrollment_pending_until = ""; bridge.plan_disabled_at = ""; bridge.capabilities_json = "{}"
		_, saved, save_err := iface.bridge_save_bridge(&f.br_repo, bridge)
		testing.expect(t, saved, save_err.message)
	}
	_, e := iface.bridge_provider_status_upsert(&pr, {bridge_id = f.bridge_pin, provider = "codex", state = "present"})
	testing.expect_value(t, e.code, domain.Error_Code.None)
	_ = sqlite.exec(&f.conn, fmt.tprintf("INSERT INTO remote_bridges (owner_user_id, bridge_id, state, last_reason, created_at, updated_at) VALUES ('%s', '%s', 'sleeping', 't', 't', 't');", string(f.owner), f.bridge_pin))
	_ = sqlite.exec(&f.conn, fmt.tprintf("UPDATE bridges SET kind = 'remote' WHERE bridge_id = '%s';", f.bridge_pin))
	ps := placement.Service{bridges = &f.br_repo, agents = &f.ag_repo, providers = &providers, registry = &registry, remote_bridges = &rrepo,
		admission = proc(ctx: rawptr, owner: string) -> (bool, string) {a, _ := rb.admission((^rb.Service)(ctx), domain.User_ID(owner)); return a.ok, a.reason}, admission_ctx = &rsvc}
	h := Placement_Handlers{auth = &f.auth_svc, placement = &ps}
	before, _, _ := iface.remote_bridge_get(&rrepo, f.owner)
	for _ in 0 ..< 3 {
		resp := placement_preview_handler(&h, {method = "GET", path = "/api/v1/placement/preview", headers = f.user_headers})
		testing.expect_value(t, resp.status, 200)
		testing.expect(t, strings.contains(resp.body, `"ok":true`) && strings.contains(resp.body, fmt.tprintf(`"bridge_id":"%s"`, f.bridge_pin)) && strings.contains(resp.body, `"kind":"remote"`) && strings.contains(resp.body, `"remote_state":"sleeping"`) && strings.contains(resp.body, `"waits_for_start":true`), resp.body)
	}
	after, _, _ := iface.remote_bridge_get(&rrepo, f.owner)
	testing.expect(t, after.state == .Sleeping && after.state_version == before.state_version && after.updated_at == before.updated_at, "the record is untouched")
	testing.expect(t, !rb.start_in_flight(&rsvc, f.owner), "nothing kicked")
	// A user_stop hold: reported with its hint, never cleared by the preview.
	rb.with_admission_check(&rsvc, preview_refuse_user_stop, nil)
	resp := placement_preview_handler(&h, {method = "GET", path = "/api/v1/placement/preview", headers = f.user_headers})
	testing.expect(t, strings.contains(resp.body, `"ok":false`) && strings.contains(resp.body, `"reason":"remote_user_stop"`) && strings.contains(resp.body, "Launching from here will start it"), resp.body)
	final, _, _ := iface.remote_bridge_get(&rrepo, f.owner)
	testing.expect_value(t, final.state_version, before.state_version)
	// Bearer-less or non-user callers are refused.
	anon := placement_preview_handler(&h, {method = "GET", path = "/api/v1/placement/preview"})
	testing.expect(t, anon.status == 401 || anon.status == 403, fmt.tprintf("%d", anon.status))
}

// GET /api/v1/bridges carries kind and, for a remote bridge, its lifecycle state.
@(test)
test_c41_bridge_json_has_kind_and_remote_state :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	b := strings.builder_make()
	write_bridge_json(&b, domain.Bridge{bridge_id = "brg_r", kind = "remote"}, nil, nil, false, "sleeping")
	testing.expect(t, strings.contains(strings.to_string(b), `"kind":"remote","remote_state":"sleeping"`), strings.to_string(b))
	l := strings.builder_make()
	write_bridge_json(&l, domain.Bridge{bridge_id = "brg_l", kind = "local"}, nil)
	testing.expect(t, strings.contains(strings.to_string(l), `"kind":"local","remote_state":""`), strings.to_string(l))
	// A row read before the column existed (kind "") reads as local.
	o := strings.builder_make()
	write_bridge_json(&o, domain.Bridge{bridge_id = "brg_o"}, nil)
	testing.expect(t, strings.contains(strings.to_string(o), `"kind":"local"`), strings.to_string(o))
}
