package main

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

// Provider hook for downstream recall/prior-work. Pass one ID per memory
// actually returned or inserted, not candidate IDs. Duplicate IDs in one
// operation are counted once. A failed report is best-effort and never retried
// after an ambiguous write (so it cannot inflate counters).
bridge_report_memory_usage :: proc(kind: contracts.Memory_Usage_Kind, ids: []string, hub_url, credential: string, fetch: Bridge_Hub_Fetch = bridge_hub_http_send) -> bool {
	if len(ids) == 0 do return true
	if credential == "" do return false
	deltas := make([dynamic]contracts.Memory_Usage_Delta, 0, min(len(ids), contracts.MEMORY_USAGE_BATCH_MAX), context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	ok := true
	flush :: proc(rows: []contracts.Memory_Usage_Delta, hub_url, credential: string, fetch: Bridge_Hub_Fetch) -> bool {
		resp, http_err := fetch({
			method = .POST, url = bridge_hub_url(hub_url), path = {"api", "v1", "bridge", "memory-usage"},
			headers = {httpc.bearer(credential)}, body = httpc.json_body(contracts.Memory_Usage_Report{deltas = rows}),
			timeout_ms = 2_000, connect_timeout_ms = 2_000, stall_timeout_ms = 2_000,
		})
		defer httpc.response_destroy(&resp)
		return http_err == .None && resp.status >= 200 && resp.status < 300
	}
	for id in ids {
		if !contracts.memory_usage_id_valid(id) || seen[id] do continue
		seen[id] = true
		d := contracts.Memory_Usage_Delta{memory_id = id}
		switch kind {
		case .Delivered: d.delivered = 1
		case .Retrieved: d.retrieved = 1
		case .Cited: d.cited = 1
		}
		append(&deltas, d)
		if len(deltas) == contracts.MEMORY_USAGE_BATCH_MAX {
			if !flush(deltas[:], hub_url, credential, fetch) do ok = false
			clear(&deltas)
		}
	}
	if len(deltas) > 0 && !flush(deltas[:], hub_url, credential, fetch) do ok = false
	return ok
}

bridge_memory_citations :: proc(text: string, ids: ^[dynamic]string) {
	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && contracts.memory_usage_id_byte(text[i]) do continue
		token := text[start:i]
		if contracts.memory_usage_id_valid(token) do append(ids, strings.clone(token, context.temp_allocator))
		start = i + 1
	}
}

bridge_memory_citation_ids :: proc(params: string, fields: []string, include_handoff: bool = false) -> []string {
	value, err := json.parse_string(params, allocator = context.temp_allocator)
	if err != nil do return nil
	obj, ok := value.(json.Object)
	if !ok do return nil
	ids := make([dynamic]string, context.temp_allocator)
	scan :: proc(v: json.Value, ids: ^[dynamic]string) {
		s, ok := v.(json.String)
		if !ok do return
		plain := bridge_bootstrap_decrypt_owned(strings.clone(string(s)))
		defer delete(plain)
		bridge_memory_citations(plain, ids)
	}
	scan_field :: proc(v: json.Value, ids: ^[dynamic]string) {
		if arr, array := v.(json.Array); array {
			for entry in arr do scan(entry, ids)
		} else {
			scan(v, ids)
		}
	}
	for key in fields do scan_field(obj[key], &ids)
	if handoff, valid := obj["handoff"].(json.Object); valid && include_handoff {
		for key in ([]string{"summary", "decisions", "dead_ends", "next_steps"}) do scan_field(handoff[key], &ids)
	}
	return ids[:]
}

// Classify the committed write, not the client's attempted parameters. Block
// may park a lease without a handoff; the Hub acknowledges it separately.
bridge_memory_write_citation_ids :: proc(method, params: string, relay: Bridge_Local_Relay_Result) -> []string {
	if !relay.ok || relay.status < 200 || relay.status >= 300 do return nil
	switch method {
	case "agent.task.comment":
		return bridge_memory_citation_ids(params, {"body"})
	case "agent.lease.submit", "agent.lease.handoff", "agent.lease.switch":
		return bridge_memory_citation_ids(params, {"summary"}, include_handoff = true)
	case "agent.lease.block":
		reply: struct { data: struct { handoff_saved: bool } }
		if json.unmarshal_string(relay.body, &reply, allocator = context.temp_allocator) == nil && reply.data.handoff_saved {
			return bridge_memory_citation_ids(params, {"summary"})
		}
	}
	return nil
}

bridge_report_memory_write_citations :: proc(method, params: string, relay: Bridge_Local_Relay_Result) {
	ids := bridge_memory_write_citation_ids(method, params, relay)
	if len(ids) == 0 do return
	credential := bridge_credential_snapshot()
	defer delete(credential)
	_ = bridge_report_memory_usage(.Cited, ids, "", credential)
}
