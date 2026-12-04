package main

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:time"
import jsonx "odin_test:lib/jsonx"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import transport "odin_test:hub/transport/http"
import vault "odin_test:lib/vault"
import platform "odin_test:hub/platform"

@(test)
bt_memory_archive_requires_ninety_days_without_retrieval_or_citation :: proc(t: ^testing.T) {
	created, _ := platform.parse_rfc3339_utc("2025-01-01T00:00:00Z")
	row := contracts.Memory_Archive_Metadata{memory_id="mem_test", status="active", created_at="2025-01-01T00:00:00Z"}
	threshold := time.time_add(created, 90 * 24 * time.Hour)
	testing.expect(t, !bridge_memory_archive_eligible(row, time.time_add(threshold, -time.Second), 90))
	testing.expect(t, bridge_memory_archive_eligible(row, threshold, 90))
	testing.expect(t, !bridge_memory_archive_eligible(row, threshold, 91))
	row.retrieved = 1
	testing.expect(t, !bridge_memory_archive_eligible(row, threshold, 90))
	row.retrieved = 0
	row.cited = 1
	testing.expect(t, !bridge_memory_archive_eligible(row, threshold, 90))
	row.status = "superseded"
	testing.expect(t, bridge_memory_archive_eligible(row, created, 90))
	row.status = "archived"
	testing.expect(t, !bridge_memory_archive_eligible(row, threshold, 90))
}

@(test)
bt_memory_report_has_only_ids_and_delivered_counts_for_full_entries :: proc(t: ^testing.T) {
	entries := [?]contracts.Bootstrap_Memory_Entry{
		{id="mem_included", title="Fits", body="private prose"},
		{id="mem_omitted", title="Omitted", body=strings.repeat("oversized", 200, context.temp_allocator)},
	}
	delivered: [dynamic]string
	defer {
		for id in delivered do delete(id)
		delete(delivered)
	}
	md := bridge_bootstrap_render_memory({entries=entries[:], agent_budget_bytes=80}, &delivered)
	defer delete(md)
	if !testing.expect_value(t, len(delivered), 1) do return
	testing.expect_value(t, delivered[0], "mem_included")
	probe :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
		body, typed := req.body.(httpc.Json_Body)
		if !typed || strings.contains(string(body.encoded), "private prose") do return {}, .Invalid_Body
		report: contracts.Memory_Usage_Report
		if json.unmarshal_string(string(body.encoded), &report, allocator=context.temp_allocator) != nil || len(report.deltas) != 1 do return {}, .Invalid_Body
		d := report.deltas[0]
		if d.memory_id != "mem_included" || d.delivered != 1 || d.cited != 0 || d.retrieved != 0 do return {}, .Invalid_Body
		return {status=200}, .None
	}
	testing.expect(t, bridge_report_memory_usage(.Delivered, {delivered[0], delivered[0], "not a memory"}, "http://example.invalid", "fixture", probe))
}

@(test)
bt_memory_similarity_does_not_cross_scope_owner_or_status :: proc(t: ^testing.T) {
	proposal_value, _ := json.parse_string(`{"owner_user_id":"owner","agent_ids":["agt_a","agt_b"],"title":"Rolling cache checkpoint","body":"Use WAL for checkpoint"}`, allocator=context.temp_allocator)
	row_value, _ := json.parse_string(`{"memory_id":"mem_hit","owner_user_id":"owner","status":"active","agent_ids":["agt_b","agt_a"],"title":"Rolling cache checkpoint","body_preview":"Use WAL for checkpoint"}`, allocator=context.temp_allocator)
	proposal := proposal_value.(json.Object)
	row := row_value.(json.Object)
	terms := bridge_memory_terms(proposal)
	testing.expect_value(t, bridge_memory_hint(proposal, row, terms).memory_id, "mem_hit")
	row["status"] = json.String("superseded")
	testing.expect_value(t, bridge_memory_hint(proposal, row, terms).memory_id, "")
	row["status"] = json.String("active")
	row["owner_user_id"] = json.String("other")
	testing.expect_value(t, bridge_memory_hint(proposal, row, terms).memory_id, "")
	row["owner_user_id"] = json.String("owner")
	row["agent_ids"] = json.Array{}
	testing.expect_value(t, bridge_memory_hint(proposal, row, terms).memory_id, "")
}

@(test)
bt_memory_citations_include_nested_handoff_decisions :: proc(t: ^testing.T) {
	params :: `{"summary":"Used mem_summary, not premem_false","handoff":{"summary":"mem_overwritten","decisions":["Reviewed (mem_decision)."],"next_steps":"See mem_next."},"unrelated":"mem_ignored"}`
	relay := memory_citation_test_relay({summary_bytes=len("Used mem_summary, not premem_false"), details_saved=true, next_steps_bytes=len("See mem_next.")})
	ids := bridge_memory_write_citation_ids("agent.lease.switch", params, relay)
	if !testing.expect_value(t, len(ids), 3) do return
	testing.expect_value(t, ids[0], "mem_summary")
	testing.expect_value(t, ids[1], "mem_decision")
	testing.expect_value(t, ids[2], "mem_next")
}

memory_citation_test_relay :: proc(receipt: contracts.Memory_Citation_Receipt) -> Bridge_Local_Relay_Result {
	encoded, _ := json.marshal(struct {data: struct {memory_citation_receipt: contracts.Memory_Citation_Receipt}}{{receipt}}, allocator = context.temp_allocator)
	return {ok=true, status=200, body=string(encoded)}
}

@(test)
bt_memory_write_citations_require_committed_switch_or_block_handoff :: proc(t: ^testing.T) {
	params :: `{"summary":"Used mem_summary","handoff":{"decisions":["Chose mem_decision"]},"waiting_on":{"reason":"Ignore mem_reason"}}`
	full := memory_citation_test_relay({summary_bytes=len("Used mem_summary"), details_saved=true, next_steps_bytes=-1})
	bad := Bridge_Local_Relay_Result{ok=true, status=409, body=full.body}
	ambiguous := Bridge_Local_Relay_Result{ok=false, status=0}
	for method in ([]string{"agent.lease.switch", "agent.lease.block", "agent.lease.handoff"}) {
		testing.expect_value(t, len(bridge_memory_write_citation_ids(method, params, bad)), 0)
		testing.expect_value(t, len(bridge_memory_write_citation_ids(method, params, ambiguous)), 0)
	}
	switched := bridge_memory_write_citation_ids("agent.lease.switch", params, full)
	if !testing.expect_value(t, len(switched), 2) do return
	testing.expect_value(t, switched[0], "mem_summary")
	testing.expect_value(t, switched[1], "mem_decision")
	only_summary := memory_citation_test_relay({summary_bytes=len("Used mem_summary")})
	blocked := bridge_memory_write_citation_ids("agent.lease.block", params, only_summary)
	if !testing.expect_value(t, len(blocked), 1) do return
	testing.expect_value(t, blocked[0], "mem_summary")
	testing.expect_value(t, len(bridge_memory_write_citation_ids("agent.lease.block", params, memory_citation_test_relay({}))), 0)
}

@(test)
bt_memory_summary_only_handoff_never_reports_discarded_or_partial_ids :: proc(t: ^testing.T) {
	params :: `{"summary":"  Saved mem_visible, half mem_prefix_full and mem_after","handoff":{"decisions":["mem_discarded"]}}`
	relay := memory_citation_test_relay({summary_bytes=len("Saved mem_visible, half mem_prefix"), summary_trimmed=true})
	ids := bridge_memory_write_citation_ids("agent.lease.handoff", params, relay)
	if !testing.expect_value(t, len(ids), 1) do return
	testing.expect_value(t, ids[0], "mem_visible")
	probe :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
		body, ok := req.body.(httpc.Json_Body)
		if !ok do return {}, .Invalid_Body
		got: contracts.Memory_Usage_Report
		if json.unmarshal_string(string(body.encoded), &got, allocator=context.temp_allocator) != nil || len(got.deltas) != 1 do return {}, .Invalid_Body
		if got.deltas[0].memory_id != "mem_visible" || got.deltas[0].cited != 1 do return {}, .Invalid_Body
		return {status=200}, .None
	}
	testing.expect(t, bridge_report_memory_usage(.Cited, ids, "http://example.invalid", "fixture", probe))
}

@(test)
bt_memory_similarity_keeps_opaque_tied_page_cursor :: proc(t: ^testing.T) {
	probe :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
		body, ok := req.body.(httpc.Json_Body)
		if !ok do return {}, .Invalid_Body
		params, found := jsonx.extract_raw_object(string(body.encoded), "params", true, context.temp_allocator)
		if !found do return {}, .Invalid_Body
		cursor := jsonx.extract_string(params, "cursor", "", true, context.temp_allocator)
		response := ""
		switch cursor {
		case "":
			response = `{"data":[{"memory_id":"mem_a","owner_user_id":"owner","status":"active","title":"Unrelated meeting","updated_at":"2026-01-01T00:00:00Z"}],"page":{"next_cursor":"2026-01-01T00:00:00Z|mem_a"}}`
		case "2026-01-01T00:00:00Z|mem_a":
			response = `{"data":[{"memory_id":"mem_z","owner_user_id":"owner","status":"active","title":"Rolling cache checkpoint","updated_at":"2026-01-01T00:00:00Z"}],"page":{"next_cursor":""}}`
		case:
			return {}, .Invalid_Body
		}
		return {status=200, body=transmute([]byte)strings.clone(response)}, .None
	}
	result := bridge_memory_proposal_hints(`{"data":{"owner_user_id":"owner","title":"Rolling cache checkpoint"}}`,
		{instance_token="fixture", agent_instance_id="inst_fixture"}, probe)
	testing.expect(t, strings.contains(result, `"memory_id":"mem_z"`), "only the next tied page has a match")
	testing.expect(t, !strings.contains(result, `"memory_id":"mem_a"`))
}

// Exercise the exact receipts produced by real Hub HTTP handlers and their
// committed SQLite writes all the way through the Bridge's ids-only POST.
@(test)
bt_memory_citations_follow_committed_handoff_wire_end_to_end :: proc(t: ^testing.T) {
	probe :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
		body, ok := req.body.(httpc.Json_Body)
		if !ok do return {}, .Invalid_Body
		report: contracts.Memory_Usage_Report
		if json.unmarshal_string(string(body.encoded), &report, allocator=context.temp_allocator) != nil do return {}, .Invalid_Body
		want := []string{"mem_summary"} if len(report.deltas) == 1 else []string{"mem_visible", "mem_decision", "mem_next"}
		if len(report.deltas) != len(want) do return {}, .Invalid_Body
		for row, i in report.deltas {
			if row.memory_id != want[i] || row.cited != 1 || row.delivered != 0 || row.retrieved != 0 do return {}, .Invalid_Body
		}
		return {status=200}, .None
	}
	for scenario in ([]struct {method: string, fixture: proc(^testing.T) -> (string, transport.Response, bool), count: int}{
		{"agent.lease.handoff", transport.memory_waiting_citation_fixture, 1},
		{"agent.lease.switch", transport.memory_switch_citation_fixture, 3},
	}) {
		params, response, ok := scenario.fixture(t)
		if !testing.expect(t, ok) do return
		open_fixture :: proc(owned: string) -> string {
			defer delete(owned)
			key := transport.wire_task_prose_key()
			defer vault.keyring_wipe(&key)
			text, opened := vault.open(owned, &key)
			return text if opened == .Ok else ""
		}
		ids := bridge_memory_write_citation_ids(scenario.method, params, {ok=true, status=response.status, body=response.body}, open_fixture)
		if !testing.expect_value(t, len(ids), scenario.count) do return
		testing.expect(t, bridge_report_memory_usage(.Cited, ids, "http://example.invalid", "fixture", probe))
	}
}
