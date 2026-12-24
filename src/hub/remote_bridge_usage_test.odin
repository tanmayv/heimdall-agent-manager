package main

// C5.1 (plan docs/plans/c5-idle-limits-increments.md §3.1, §4 row 5.1): GET
// /api/v1/remote-bridge/usage through the production route answers the signed-in
// owner's current UTC month only.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:testing"
import app "odin_test:hub/app"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import rb "odin_test:hub/service/remote_bridge"
import api_http "odin_test:hub/transport/http"
import contracts "odin_test:contracts"

@(private = "file")
Usage_Wire :: struct {
	month:           string,
	hours:           f64,
	limit_hours:     int,
	percent:         int,
	active_leases:   int,
	concurrency_cap: int,
	alerted:         bool,
}

@(private = "file")
usage_get :: proc(t: ^testing.T, graph: ^app.App_Graph, headers: []contracts.HTTP_Header, id: string) -> Usage_Wire {
	resp := api_http.router_dispatch(&graph.router, api_http.Request{method = "GET", path = "/api/v1/remote-bridge/usage", headers = headers, request_id = id, remote_addr = "127.0.0.1"})
	testing.expectf(t, resp.status == 200, "usage: %d %s", resp.status, resp.body)
	env: struct {data: Usage_Wire}
	err := json.unmarshal_string(resp.body, &env, allocator = context.temp_allocator)
	testing.expectf(t, err == nil, "usage decodes: %v", err)
	return env.data
}

@(private = "file")
usage_run :: proc(t: ^testing.T, graph: ^app.App_Graph, owner: string, start, end: string) {
	s, _ := platform.rfc3339_to_unix_ms(start)
	e, _ := platform.rfc3339_to_unix_ms(end)
	opened, oerr := iface.remote_bridge_run_open(&graph.remote_bridge_repo, domain.User_ID(owner), start, s / 1000, .Starting)
	closed, cerr := iface.remote_bridge_run_close(&graph.remote_bridge_repo, domain.User_ID(owner), end, e / 1000, .Stopped)
	testing.expectf(t, opened && closed && oerr.code == .None && cerr.code == .None, "run %s %s..%s", owner, start, end)
}

@(private = "file")
usage_clock_now :: proc(ctx: rawptr) -> string {return (^string)(ctx)^}

@(test)
test_usage_route_returns_the_owners_month_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rb-usage")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	alice := hub_test_user_headers(&graph, "alice")
	alice_id := vt_user_id(&graph, alice[:])
	bob := hub_test_user_headers(&graph, "bob")
	bob_id := vt_user_id(&graph, bob[:])

	// Metering reads a fixed clock (the route reads the service's clock).
	now := "2026-12-22T12:00:00Z"
	clock := platform.Clock{ctx = rawptr(&now), now = usage_clock_now}
	saved_clock := graph.remote_bridges.clock
	graph.remote_bridges.clock = &clock
	defer graph.remote_bridges.clock = saved_clock

	// Alice: 1 h in November (not this month), 2 h this month, and a run open since
	// 11:30 (30 min so far). Bob: 5 h this month.
	usage_run(t, &graph, alice_id, "2026-11-20T10:00:00Z", "2026-11-20T11:00:00Z")
	usage_run(t, &graph, alice_id, "2026-12-03T08:00:00Z", "2026-12-03T10:00:00Z")
	opened, _ := iface.remote_bridge_run_open(&graph.remote_bridge_repo, domain.User_ID(alice_id), "2026-12-22T11:30:00Z", 1797939000, .Status_Running)
	testing.expect(t, opened, "alice's open run")
	usage_run(t, &graph, bob_id, "2026-12-10T00:00:00Z", "2026-12-10T05:00:00Z")
	_, serr := rb.settings_put(&graph.remote_bridges, domain.User_ID(bob_id), domain.Remote_Bridge_Settings{idle_stop_minutes = 5, monthly_hour_limit = 20, concurrency_cap = 3, alert_percent = 80})
	testing.expect_value(t, serr.code, domain.Error_Code.None)

	// Alice's cloud bridge holds one active and one waiting lease: only the active counts.
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	if !testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits") do return
	rec, _, _ := iface.remote_bridge_get(&graph.remote_bridge_repo, domain.User_ID(alice_id))
	testing.expect_value(t, rec.bridge_id, box.bridge_id)
	for phase, i in ([]string{"active", "waiting"}) {
		q := fmt.tprintf("INSERT INTO task_leases (lease_id, task_id, chain_id, owner_user_id, attempt_no, holder_instance_id, kind, bridge_id, granted_at, expires_at, hard_deadline_at, delivery, phase) VALUES ('lease_u%d', 'task_u%d', 'chain_u', '%s', 1, 'inst_u%d', 'work', '%s', '%s', '', '', 'wake', '%s');", i, i, alice_id, i, box.bridge_id, now, phase)
		testing.expect(t, sqlite.exec(&graph.db, q), q)
	}

	a := usage_get(t, &graph, alice[:], "req_usage_alice")
	testing.expect_value(t, a.month, "2026-12")
	testing.expect_value(t, a.hours, 2.5)
	testing.expect_value(t, a.limit_hours, 10)
	testing.expect_value(t, a.percent, 25)
	testing.expect_value(t, a.concurrency_cap, 2)
	testing.expect_value(t, a.active_leases, 1)
	testing.expect(t, !a.alerted, "no alert raised")

	b := usage_get(t, &graph, bob[:], "req_usage_bob")
	testing.expect(t, b.month == "2026-12" && b.hours == 5 && b.limit_hours == 20 && b.percent == 25 && b.concurrency_cap == 3 && b.active_leases == 0, "bob sees his own month")

	// A new month starts from zero (Alice's open run counts from the 1st only).
	now = "2027-01-01T00:30:00Z"
	jan := usage_get(t, &graph, alice[:], "req_usage_jan")
	testing.expect(t, jan.month == "2027-01" && jan.hours == 0.5, "january")

	// No session, no usage.
	anon := api_http.router_dispatch(&graph.router, api_http.Request{method = "GET", path = "/api/v1/remote-bridge/usage", request_id = "req_usage_anon", remote_addr = "127.0.0.1"})
	testing.expectf(t, anon.status == 401 || anon.status == 403, "anonymous: %d", anon.status)
}
