package http

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import providergroup "odin_test:hub/service/providergroup"

// REQ-PG-5 over HTTP: bot placement candidates and chain fleet rows accept a
// Provider Group next to the unchanged provider/model shape, and echo it back.

@(private = "file")
PGS_Groups :: struct {
	impl:    sqlite.Provider_Group_Repo_SQLite,
	repo:    iface.Provider_Group_Repository,
	service: providergroup.Service,
}

// pgs_group wires a Provider Group service (no placement: catalog checks are
// covered by the service tests) and creates one group for owner.
@(private = "file")
pgs_group :: proc(t: ^testing.T, g: ^PGS_Groups, f: ^wire_fixture) -> string {
	g.repo = sqlite.new_provider_group_repository(&g.impl, &f.conn)
	g.service = providergroup.new_service(&g.repo, nil, &f.clock, &f.ids)
	group, err := providergroup.create(&g.service, string(f.owner), providergroup.Group_Input{name = "Surfaces", entries = []contracts.Provider_Group_Entry{{position = 0, provider = "codex"}, {position = 1, provider = "pi"}}})
	if !testing.expect(t, err.code == .None, err.message) do return ""
	defer domain.provider_group_destroy(group)
	return strings.clone(group.provider_group_id, context.temp_allocator)
}

@(test)
test_bot_placement_http_accepts_provider_groups :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := bot_http_fixture(t); defer bot_http_destroy(f)
	g: PGS_Groups
	group_id := pgs_group(t, &g, f.wire)
	defer providergroup.service_destroy(&g.service)
	_ = bot_http_create(t, f)
	put := fmt.tprintf(`{{"expected_revision":1,"candidates":[{{"bridge_id":"*","provider_group_id":"%s","provider_group_strategy":"lru","tier":"preferred"}},{{"bridge_id":"*","provider":"*","model":"*","tier":"allowed"}}]}}`, group_id)
	// Without the group service wired the Hub refuses a group instead of ignoring it.
	unwired := bot_placement_handler(&f.handlers, bot_http_request(f, "PUT", "/api/v1/bots/me/placement", put))
	testing.expectf(t, unwired.status == 503 && strings.contains(unwired.body, "provider_group_unavailable"), "unwired: %d %s", unwired.status, unwired.body)
	f.service.groups = &g.service
	resp := bot_placement_handler(&f.handlers, bot_http_request(f, "PUT", "/api/v1/bots/me/placement", put))
	testing.expectf(t, resp.status == 200, "put: %d %s", resp.status, resp.body)
	testing.expect(t, strings.contains(resp.body, fmt.tprintf(`"provider_group_id":"%s"`, group_id)), resp.body)
	testing.expect(t, strings.contains(resp.body, `"provider_group_strategy":"lru"`), resp.body)
	get := bot_placement_handler(&f.handlers, bot_http_request(f, "GET", "/api/v1/bots/me/placement", ""))
	testing.expect(t, strings.contains(get.body, fmt.tprintf(`"provider_group_id":"%s"`, group_id)), get.body)
	// Plain candidates still round-trip with an empty group.
	testing.expect(t, strings.contains(get.body, `"provider":"*","model":"*","tier":"allowed","provider_group_id":""`), get.body)
	bad := fmt.tprintf(`{{"expected_revision":2,"candidates":[{{"bridge_id":"*","provider_group_id":"%s","provider_group_strategy":"random","tier":"preferred"}}]}}`, group_id)
	refused := bot_placement_handler(&f.handlers, bot_http_request(f, "PUT", "/api/v1/bots/me/placement", bad))
	testing.expectf(t, refused.status == 422 && strings.contains(refused.body, "provider_group_invalid_strategy"), "strategy: %d %s", refused.status, refused.body)
	unknown := bot_placement_handler(&f.handlers, bot_http_request(f, "PUT", "/api/v1/bots/me/placement", `{"expected_revision":2,"candidates":[{"bridge_id":"*","provider_group_id":"pg_unknown","tier":"preferred"}]}`))
	testing.expectf(t, unknown.status == 404, "unknown group: %d %s", unknown.status, unknown.body)
}

@(test)
test_chain_fleet_http_accepts_provider_groups :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "pgfleet"); defer wire_teardown(f)
	g: PGS_Groups
	group_id := pgs_group(t, &g, f)
	defer providergroup.service_destroy(&g.service)
	f.ag_svc.provider_groups = &g.service
	_, saved, serr := iface.agent_save(&f.ag_repo, {agent_id = "agt_pgfleet", owner_user_id = f.owner, slug = "pgfleet", state = .Active})
	testing.expect(t, saved, serr.message)
	path := fmt.tprintf("/api/v1/task-chains/%s/fleets/agt_pgfleet", f.chain_id)
	put :: proc(f: ^wire_fixture, path, body: string) -> Response {return upsert_chain_fleet_handler(&f.th, wire_cookie_request(f, "PUT", path, body))}
	resp := put(f, path, fmt.tprintf(`{{"capacity":1,"provider_group_id":"%s","provider_group_strategy":"mru"}}`, group_id))
	testing.expectf(t, resp.status == 200, "group row: %d %s", resp.status, resp.body)
	testing.expect(t, strings.contains(resp.body, fmt.tprintf(`"provider_group_id":"%s"`, group_id)), resp.body)
	testing.expect(t, strings.contains(resp.body, `"provider_group_strategy":"mru"`), resp.body)
	// A capacity-only update keeps the group (no runtime fields sent).
	kept := put(f, path, `{"capacity":2}`)
	testing.expectf(t, kept.status == 200 && strings.contains(kept.body, fmt.tprintf(`"provider_group_id":"%s"`, group_id)), "kept: %d %s", kept.status, kept.body)
	// "" clears the group.
	cleared := put(f, path, `{"capacity":2,"provider_group_id":""}`)
	testing.expectf(t, cleared.status == 200 && strings.contains(cleared.body, `"provider_group_id":""`), "cleared: %d %s", cleared.status, cleared.body)
	// Refusals: a strategy without a group, an unknown group.
	testing.expect_value(t, put(f, path, `{"capacity":1,"provider_group_strategy":"lru"}`).status, 400)
	missing := put(f, path, `{"capacity":1,"provider_group_id":"pg_missing"}`)
	testing.expectf(t, missing.status == 404, "missing: %d %s", missing.status, missing.body)
}
