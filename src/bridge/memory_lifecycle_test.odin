package main

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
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
	ids := bridge_memory_citation_ids(`{"summary":"Used mem_summary, not premem_false","handoff":{"decisions":["Reviewed (mem_decision)."],"next_steps":"See mem_next."},"unrelated":"mem_ignored"}`, {"summary"})
	if !testing.expect_value(t, len(ids), 3) do return
	testing.expect_value(t, ids[0], "mem_summary")
	testing.expect_value(t, ids[1], "mem_decision")
	testing.expect_value(t, ids[2], "mem_next")
}
