package main

import "core:encoding/json"
import "core:strings"
import "core:sync"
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

bridge_topic_citations :: proc(text: string, ids: ^[dynamic]string) {
	for i := 0; i < len(text); i += 1 {
		if !strings.has_prefix(text[i:], "ktop_") || (i > 0 && contracts.memory_usage_id_byte(text[i-1])) do continue
		end := i
		for end < len(text) && (contracts.memory_usage_id_byte(text[end]) || text[end] == ':') do end += 1
		token := strings.trim_right(text[i:end], ":")
		if contracts.topic_id_valid(token) || recall_topic_citation_id(token) != "" do append(ids, strings.clone(token, context.temp_allocator))
		i = end - 1
	}
}

// A receipt can stop mid-token. Do not count that prefix as a different
// memory ID. Apply the byte extent to the input before decrypting vault text.
Bridge_Memory_Citation_Open :: #type proc(owned: string) -> string

bridge_memory_scan_citation_field :: proc(v: json.Value, ids: ^[dynamic]string, open: Bridge_Memory_Citation_Open, extent: int = -1, trim: bool = false, topics: ^[dynamic]string = nil, recall: ^[dynamic]string = nil) {
	if arr, array := v.(json.Array); array {
		if extent == -1 {
			for entry in arr {
				if _, ok := entry.(json.String); ok do bridge_memory_scan_citation_field(entry, ids, open, topics=topics, recall=recall)
			}
		}
		return
	}
	s, ok := v.(json.String)
	if !ok do return
	text := string(s)
	if trim do text = strings.trim_space(text)
	if extent >= 0 {
		if extent > len(text) do return
		cut := extent
		if cut < len(text) && contracts.memory_usage_id_byte(text[cut]) {
			for cut > 0 && contracts.memory_usage_id_byte(text[cut-1]) do cut -= 1
		}
		text = text[:cut]
	}
	plain := open(strings.clone(text))
	defer delete(plain)
	if ids != nil do bridge_memory_citations(plain, ids)
	if topics != nil do bridge_topic_citations(plain, topics)
	if recall != nil do recall_citation_tokens(plain, recall)
}

// The Hub confirms which input fields survived each committed lease variant.
// Do not infer persistence from a 2xx, or count a nested summary which the
// Hub overwrites in all full handoff facets.
//
// recall, when given, also receives every recall item id the same text names
// (REQ-CITE-3). Chat replies are scanned only for recall: they never count as
// memory or topic usage.
bridge_memory_write_citation_ids :: proc(method, params: string, relay: Bridge_Local_Relay_Result, open: Bridge_Memory_Citation_Open = bridge_bootstrap_decrypt_owned, topics: ^[dynamic]string = nil, recall: ^[dynamic]string = nil) -> []string {
	if !relay.ok || relay.status < 200 || relay.status >= 300 do return nil
	switch method {
	case "agent.task.comment", "agent.lease.submit", "agent.lease.handoff", "agent.lease.switch", "agent.lease.block":
	case "agent.chat.send": if recall == nil do return nil
	case: return nil
	}
	value, err := json.parse_string(params, allocator = context.temp_allocator)
	if err != nil do return nil
	obj, ok := value.(json.Object)
	if !ok do return nil
	if method == "agent.chat.send" {
		bridge_memory_scan_citation_field(obj["body"], nil, open, recall=recall)
		return nil
	}
	ids := make([dynamic]string, context.temp_allocator)
	if method == "agent.task.comment" {
		bridge_memory_scan_citation_field(obj["body"], &ids, open, topics=topics, recall=recall)
		return ids[:]
	}
	envelope: struct {data: struct {memory_citation_receipt: contracts.Memory_Citation_Receipt}}
	if json.unmarshal_string(relay.body, &envelope, allocator = context.temp_allocator) != nil do return nil
	receipt := envelope.data.memory_citation_receipt
	if receipt.summary_bytes > 0 {
		bridge_memory_scan_citation_field(obj["summary"], &ids, open, receipt.summary_bytes, receipt.summary_trimmed, topics, recall=recall)
	}
	if receipt.details_saved {
		if handoff, valid := obj["handoff"].(json.Object); valid {
			bridge_memory_scan_citation_field(handoff["decisions"], &ids, open, topics=topics, recall=recall)
			bridge_memory_scan_citation_field(handoff["dead_ends"], &ids, open, topics=topics, recall=recall)
			bridge_memory_scan_citation_field(handoff["next_steps"], &ids, open, receipt.next_steps_bytes, topics=topics, recall=recall)
		}
	}
	return ids[:]
}

bridge_report_memory_write_citations :: proc(method, params: string, relay: Bridge_Local_Relay_Result,
	state_arg: ^Task_Chain_Search_State = nil,
	open: Bridge_Memory_Citation_Open = bridge_bootstrap_decrypt_owned, instance_id: string = "") {
	state := state_arg if state_arg != nil else &bridge_task_chain_search_state
	topics := make([dynamic]string, context.temp_allocator)
	recall := make([dynamic]string, context.temp_allocator)
	ids := bridge_memory_write_citation_ids(method, params, relay, open, &topics, &recall if instance_id != "" else nil)
	if len(recall) > 0 do recall_citation_capture_cited(method, params, relay.body, instance_id, recall[:])
	if bridge_heartbeat_stats_enabled() do recall_telemetry_hints_cited(recall_telemetry_count_hint_citations(state, ids, topics[:]))
	if len(topics) > 0 {
		sync.rw_mutex_lock(&state.mutex)
		generation := state.vault_generation
		if !state.vault_locked && state.index.db != nil {
			seen := make(map[string]bool, context.temp_allocator)
			for token in topics {
				if seen[token] do continue
				seen[token] = true
				recall_topic_record_use(&state.index, token)
			}
		}
		sync.rw_mutex_unlock(&state.mutex)
		if state_arg == nil {
			for token in topics do bridge_topic_health_capture(.Topic_Cited,token,generation)
		}
	}
	if len(ids) == 0 do return
	credential := bridge_credential_snapshot()
	defer delete(credential)
	_ = bridge_report_memory_usage(.Cited, ids, "", credential)
}
