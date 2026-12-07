package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import auth_service "odin_test:hub/service/auth"
import placement "odin_test:hub/service/placement"
import project_service "odin_test:hub/service/project"
import provider_service "odin_test:hub/service/provider"
import providergroup "odin_test:hub/service/providergroup"
import user_service "odin_test:hub/service/user"

// REQ-PG-1..4, REQ-DET-5: /api/v1/provider-groups CRUD, resolve-preview and
// the manual cooldown clear, over a real SQLite store and session auth.

@(private = "file")
PGH_Fixture :: struct {
	conn:         sqlite.Conn,
	br_impl:      sqlite.Bridge_Repo_SQLite,
	us_impl:      sqlite.User_Repo_SQLite,
	ag_impl:      sqlite.Agent_Repo_SQLite,
	pr_impl:      sqlite.Provider_Repo_SQLite,
	pg_impl:      sqlite.Provider_Group_Repo_SQLite,
	br_repo:      iface.Bridge_Repository,
	us_repo:      iface.User_Repository,
	ag_repo:      iface.Agent_Repository,
	pr_repo:      iface.Provider_Repository,
	pg_repo:      iface.Provider_Group_Repository,
	clock:        platform.Clock,
	ids:          platform.ID_Generator,
	us_svc:       user_service.User_Service,
	auth_svc:     auth_service.Auth_Service,
	registry:     project_service.Bridge_Runtime_Registry,
	providers:    provider_service.Provider_Service,
	placement:    placement.Service,
	groups:       providergroup.Service,
	h:            Provider_Group_Handlers,
	alice, bob:   []contracts.HTTP_Header,
	alice_id:     string,
	models:       map[string]string,
}

@(private = "file")
PGH_BRIDGE :: "brg_pgh"

@(private = "file")
pgh_setup :: proc(t: ^testing.T) -> ^PGH_Fixture {
	f := new(PGH_Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open ok")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations ok")
	f.br_repo = sqlite.new_bridge_repository(&f.br_impl, &f.conn)
	f.us_repo = sqlite.new_user_repository(&f.us_impl, &f.conn)
	f.ag_repo = sqlite.new_agent_repository(&f.ag_impl, &f.conn)
	f.pr_repo = sqlite.new_provider_repository(&f.pr_impl, &f.conn)
	f.pg_repo = sqlite.new_provider_group_repository(&f.pg_impl, &f.conn)
	f.clock = platform.real_clock()
	f.ids = http_test_id_generator()
	f.us_svc = user_service.new_user_service_basic(&f.us_repo, &f.clock, &f.ids)
	f.auth_svc = auth_service.new_auth_service(auth_service.Auth_Config{auto_provision_users = true}, &f.us_svc)
	f.auth_svc.clock = &f.clock
	f.auth_svc.ids = &f.ids
	f.providers = provider_service.Provider_Service{repo = &f.pr_repo, bridges = &f.br_repo}
	f.placement = placement.new_service(&f.br_repo, &f.ag_repo, &f.providers, &f.registry, {})
	f.groups = providergroup.new_service(&f.pg_repo, &f.placement, &f.clock, &f.ids)
	f.h = Provider_Group_Handlers{auth = &f.auth_svc, groups = &f.groups}
	f.alice = http_test_login(t, &f.auth_svc, "alice")
	f.bob = http_test_login(t, &f.auth_svc, "bob")
	owner, owner_ok, _ := auth_service.resolve_auth_any(&f.auth_svc, auth_service.Auth_Request{remote_addr = "127.0.0.1:4444", headers = f.alice})
	testing.expect(t, owner_ok, "alice resolved")
	f.alice_id = strings.clone(owner.user_id)
	// alice's bridge: online and live; claude and pi present (pinned to PTY in
	// the tests, so ACP readiness plays no part).
	b := domain.Bridge{bridge_id = PGH_BRIDGE, owner_user_id = domain.User_ID(f.alice_id), status = .Online, capabilities_json = `{"features":["acp_runtime_v1"]}`, created_at = "1"}
	_, saved, e := iface.bridge_save_bridge(&f.br_repo, b)
	testing.expect(t, saved, e.message)
	testing.expect(t, project_service.bridge_runtime_registry_mark_live(&f.registry, PGH_BRIDGE, false, ""))
	f.models = make(map[string]string)
	for p in ([]string{"claude", "pi"}) {
		status := domain.Bridge_Provider_Status{bridge_id = PGH_BRIDGE, provider = p, profile_id = p, state = "present", checked_at = "2026-12-07T00:00:00Z"}
		_, serr := iface.bridge_provider_status_upsert(&f.pr_repo, status)
		testing.expect(t, serr.code == .None, serr.message)
		entry, found, _ := iface.provider_catalog_get(&f.pr_repo, p)
		testing.expectf(t, found, "%s in catalog", p)
		for m in entry.models do if m.state == "active" {f.models[p] = strings.clone(m.model_id); break}
		domain.provider_catalog_entry_destroy(entry)
	}
	return f
}

@(private = "file")
pgh_close :: proc(f: ^PGH_Fixture) {
	for _, v in f.models do delete(v)
	delete(f.models)
	delete(f.alice_id)
	providergroup.service_destroy(&f.groups)
	placement.service_destroy(&f.placement)
	project_service.bridge_runtime_registry_destroy(&f.registry)
	sqlite.close(&f.conn)
	free(f)
}

@(private = "file")
pgh_call :: proc(f: ^PGH_Fixture, handler: Handler_Proc, headers: []contracts.HTTP_Header, method, path: string, body := "", query := "") -> Response {
	// The server runs every request in its own arena; temp stands in for it.
	context.allocator = context.temp_allocator
	return handler(&f.h, Request{method = method, path = path, query = query, body = body, headers = headers, request_id = "req_pgh", remote_addr = "127.0.0.1:4444"})
}

// pgh_data decodes the success envelope's data object.
@(private = "file")
pgh_data :: proc(t: ^testing.T, resp: Response, $T: typeid) -> T {
	env: struct {data: T}
	testing.expectf(t, json.unmarshal_string(resp.body, &env, allocator = context.temp_allocator) == nil, "decode %s", resp.body)
	return env.data
}

@(test)
test_provider_group_http_crud_owner_isolation_and_revision :: proc(t: ^testing.T) {
	f := pgh_setup(t)
	defer pgh_close(f)
	// Entries without a position take their index; strategy defaults to round_robin.
	body := fmt.tprintf(`{{"name":"Coding","description":"main","entries":[{{"provider":"claude","model":"%s","transport":"pty"}},{{"provider":"pi","model":"%s"}}]}}`, f.models["claude"], f.models["pi"])
	created := pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", body)
	testing.expectf(t, created.status == 201, "create: %d %s", created.status, created.body)
	group := pgh_data(t, created, contracts.Provider_Group_Summary)
	testing.expect(t, strings.has_prefix(group.provider_group_id, "pg_"))
	testing.expect_value(t, group.strategy, "round_robin")
	testing.expect_value(t, group.revision, i64(1))
	testing.expect_value(t, len(group.entries), 2)
	if len(group.entries) == 2 {
		testing.expect_value(t, group.entries[0].position, 0)
		testing.expect_value(t, group.entries[1].position, 1)
		testing.expect_value(t, group.entries[0].provider_profile, "claude")
	}
	item := fmt.tprintf("/api/v1/provider-groups/%s", group.provider_group_id)

	listed := pgh_call(f, provider_groups_collection_handler, f.alice, "GET", "/api/v1/provider-groups")
	testing.expect_value(t, listed.status, 200)
	list := pgh_data(t, listed, struct {provider_groups: []contracts.Provider_Group_Summary})
	testing.expect_value(t, len(list.provider_groups), 1)

	// Owner isolation: bob sees nothing and cannot read, change or delete it.
	bob_list := pgh_data(t, pgh_call(f, provider_groups_collection_handler, f.bob, "GET", "/api/v1/provider-groups"), struct {provider_groups: []contracts.Provider_Group_Summary})
	testing.expect_value(t, len(bob_list.provider_groups), 0)
	testing.expect_value(t, pgh_call(f, provider_group_item_handler, f.bob, "GET", item).status, 404)
	testing.expect_value(t, pgh_call(f, provider_group_item_handler, f.bob, "PUT", item, `{"name":"x","expected_revision":1,"entries":[{"provider":"pi"}]}`).status, 404)
	testing.expect_value(t, pgh_call(f, provider_group_item_handler, f.bob, "DELETE", item).status, 404)

	// Optimistic revision: a stale update is a conflict, a current one bumps it.
	update := fmt.tprintf(`{{"name":"Coding","strategy":"ordered","expected_revision":%d,"entries":[{{"position":5,"provider":"pi","model":"%s"}}]}}`, 7, f.models["pi"])
	stale := pgh_call(f, provider_group_item_handler, f.alice, "PUT", item, update)
	testing.expectf(t, stale.status == 409 && strings.contains(stale.body, "provider_group_revision_conflict"), "stale update: %d %s", stale.status, stale.body)
	missing_rev := pgh_call(f, provider_group_item_handler, f.alice, "PUT", item, `{"name":"Coding","entries":[{"provider":"pi"}]}`)
	testing.expect_value(t, missing_rev.status, 400)
	update, _ = strings.replace_all(update, `"expected_revision":7`, `"expected_revision":1`, context.temp_allocator)
	updated := pgh_call(f, provider_group_item_handler, f.alice, "PUT", item, update)
	testing.expectf(t, updated.status == 200, "update: %d %s", updated.status, updated.body)
	after := pgh_data(t, updated, contracts.Provider_Group_Summary)
	testing.expect_value(t, after.revision, i64(2))
	testing.expect_value(t, after.strategy, "ordered")
	testing.expect_value(t, len(after.entries), 1)

	// Entry validation surfaces the stable cause; unknown fields and strategies are refused.
	dup := pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", `{"name":"Dup","entries":[{"position":0,"provider":"pi"},{"position":0,"provider":"claude"}]}`)
	testing.expectf(t, dup.status == 422 && strings.contains(dup.body, "provider_group_entry_duplicate_position"), "dup: %d %s", dup.status, dup.body)
	empty := pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", `{"name":"Empty","entries":[]}`)
	testing.expectf(t, empty.status == 422 && strings.contains(empty.body, "provider_group_no_entries"), "empty: %d %s", empty.status, empty.body)
	unknown_provider := pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", `{"name":"U","entries":[{"provider":"nope"}]}`)
	testing.expectf(t, unknown_provider.status == 422 && strings.contains(unknown_provider.body, "provider_group_entry_unknown_provider"), "unknown provider: %d %s", unknown_provider.status, unknown_provider.body)
	bad_transport := pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", `{"name":"T","entries":[{"provider":"pi","transport":"ssh"}]}`)
	testing.expectf(t, bad_transport.status == 422 && strings.contains(bad_transport.body, "provider_group_entry_invalid_transport"), "transport: %d %s", bad_transport.status, bad_transport.body)
	testing.expect_value(t, pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", `{"name":"S","strategy":"random","entries":[{"provider":"pi"}]}`).status, 422)
	testing.expect_value(t, pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", `{"name":"S","extra":1,"entries":[{"provider":"pi"}]}`).status, 400)
	testing.expect_value(t, pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", `{"name":"S","entries":[{"provider":"pi","weight":2}]}`).status, 400)
	testing.expect_value(t, pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", `{"name":"S","expected_revision":1,"entries":[{"provider":"pi"}]}`).status, 400)
	// Name uniqueness per owner.
	taken := pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", `{"name":"Coding","entries":[{"provider":"pi"}]}`)
	testing.expectf(t, taken.status == 409 && strings.contains(taken.body, "provider_group_name_taken"), "taken: %d %s", taken.status, taken.body)

	// Delete: a stale expected_revision conflicts, then it goes.
	testing.expect_value(t, pgh_call(f, provider_group_item_handler, f.alice, "DELETE", item, "", "expected_revision=1").status, 409)
	testing.expect_value(t, pgh_call(f, provider_group_item_handler, f.alice, "DELETE", item, "", "expected_revision=x").status, 400)
	testing.expect_value(t, pgh_call(f, provider_group_item_handler, f.alice, "DELETE", item, "", "expected_revision=2").status, 200)
	testing.expect_value(t, pgh_call(f, provider_group_item_handler, f.alice, "GET", item).status, 404)
	testing.expect_value(t, pgh_call(f, provider_group_item_handler, f.alice, "GET", "/api/v1/provider-groups/not-a-group").status, 404)
}

@(test)
test_provider_group_http_preview_and_cooldown_clear :: proc(t: ^testing.T) {
	f := pgh_setup(t)
	defer pgh_close(f)
	body := fmt.tprintf(`{{"name":"Failover","strategy":"ordered","entries":[{{"provider":"claude","model":"%s","transport":"pty"}},{{"provider":"pi","model":"%s","transport":"pty"}}]}}`, f.models["claude"], f.models["pi"])
	created := pgh_call(f, provider_groups_collection_handler, f.alice, "POST", "/api/v1/provider-groups", body)
	testing.expectf(t, created.status == 201, "create: %d %s", created.status, created.body)
	group := pgh_data(t, created, contracts.Provider_Group_Summary)
	preview_path := fmt.tprintf("/api/v1/provider-groups/%s/resolve-preview", group.provider_group_id)
	query := "bridge_id=" + PGH_BRIDGE

	testing.expect_value(t, pgh_call(f, provider_group_preview_handler, f.alice, "POST", preview_path).status, 400)
	testing.expect_value(t, pgh_call(f, provider_group_preview_handler, f.bob, "POST", preview_path, "", query).status, 404)

	first := pgh_call(f, provider_group_preview_handler, f.alice, "POST", preview_path, "", query)
	testing.expectf(t, first.status == 200, "preview: %d %s", first.status, first.body)
	p1 := pgh_data(t, first, Provider_Group_Preview_Wire)
	testing.expect_value(t, p1.selected.provider, "claude")
	testing.expect_value(t, p1.selected.transport, "pty")
	testing.expect_value(t, p1.selected.transport_source, "entry_transport")
	testing.expect_value(t, p1.strategy, "ordered")
	testing.expect_value(t, len(p1.skipped), 0)

	// A quota fault on claude cools it down: the preview fails over to pi and
	// says why claude was skipped (the live claude-secondary/codex shape).
	fault := contracts.Provider_Fault{kind = .Quota_Exhausted, scope = .Profile, reason_code = "claude_usage_limit", retry_after_ms = 3_600_000}
	testing.expect(t, providergroup.record_fault(&f.groups, PGH_BRIDGE, "claude", "claude", f.models["claude"], fault))
	second := pgh_data(t, pgh_call(f, provider_group_preview_handler, f.alice, "POST", preview_path, "", query), Provider_Group_Preview_Wire)
	testing.expect_value(t, second.selected.provider, "pi")
	testing.expect_value(t, len(second.skipped), 1)
	if len(second.skipped) == 1 {
		testing.expect_value(t, second.skipped[0].reason, "cooling_down")
		testing.expect_value(t, second.skipped[0].cause, "claude_usage_limit")
	}

	// Both cooling: the launch's own no-valid-entry error, with every skip.
	auth_fault := contracts.Provider_Fault{kind = .Auth_Required, scope = .Profile, reason_code = "pi_auth_required"}
	testing.expect(t, providergroup.record_fault(&f.groups, PGH_BRIDGE, "pi", "pi", f.models["pi"], auth_fault))
	none := pgh_call(f, provider_group_preview_handler, f.alice, "POST", preview_path, "", query)
	testing.expectf(t, none.status == 503 && strings.contains(none.body, "provider_group_no_valid_entry") && strings.contains(none.body, "pi_auth_required"), "exhausted: %d %s", none.status, none.body)

	// Manual retry: bob cannot clear alice's bridge; validation; then alice clears.
	testing.expect_value(t, pgh_call(f, provider_group_cooldowns_clear_handler, f.bob, "POST", "/api/v1/provider-groups/cooldowns/clear", `{"bridge_id":"brg_pgh"}`).status, 404)
	testing.expect_value(t, pgh_call(f, provider_group_cooldowns_clear_handler, f.alice, "POST", "/api/v1/provider-groups/cooldowns/clear", `{}`).status, 400)
	testing.expect_value(t, pgh_call(f, provider_group_cooldowns_clear_handler, f.alice, "POST", "/api/v1/provider-groups/cooldowns/clear", `{"bridge_id":"brg_pgh","model":"m"}`).status, 400)
	testing.expect_value(t, pgh_call(f, provider_group_cooldowns_clear_handler, f.alice, "POST", "/api/v1/provider-groups/cooldowns/clear", `{"bridge_id":"brg_pgh","other":"x"}`).status, 400)
	cleared_pi := pgh_call(f, provider_group_cooldowns_clear_handler, f.alice, "POST", "/api/v1/provider-groups/cooldowns/clear", `{"bridge_id":"brg_pgh","provider":"pi"}`)
	testing.expectf(t, cleared_pi.status == 200 && strings.contains(cleared_pi.body, `"cleared":1`), "clear pi: %d %s", cleared_pi.status, cleared_pi.body)
	third := pgh_data(t, pgh_call(f, provider_group_preview_handler, f.alice, "POST", preview_path, "", query), Provider_Group_Preview_Wire)
	testing.expect_value(t, third.selected.provider, "pi")
	cleared_all := pgh_call(f, provider_group_cooldowns_clear_handler, f.alice, "POST", "/api/v1/provider-groups/cooldowns/clear", `{"bridge_id":"brg_pgh"}`)
	testing.expectf(t, cleared_all.status == 200 && strings.contains(cleared_all.body, `"cleared":1`), "clear all: %d %s", cleared_all.status, cleared_all.body)
	fourth := pgh_data(t, pgh_call(f, provider_group_preview_handler, f.alice, "POST", preview_path, "", query), Provider_Group_Preview_Wire)
	testing.expect_value(t, fourth.selected.provider, "claude")

	// A strategy override in the query applies to the preview only.
	testing.expect_value(t, pgh_call(f, provider_group_preview_handler, f.alice, "POST", preview_path, "", "bridge_id=brg_pgh&strategy=bogus").status, 422)
	mru := pgh_data(t, pgh_call(f, provider_group_preview_handler, f.alice, "POST", preview_path, "", "bridge_id=brg_pgh&strategy=mru"), Provider_Group_Preview_Wire)
	testing.expect_value(t, mru.strategy, "mru")
}
