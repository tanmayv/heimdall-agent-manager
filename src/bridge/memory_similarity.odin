package main

import "core:encoding/json"
import "core:slice"
import "core:strings"
import vault "odin_test:lib/vault"

// Scope membership is set equality for every persisted targeting dimension.
bridge_memory_same_scope :: proc(a, b: json.Object) -> bool {
	for key in ([]string{"agent_ids", "project_ids", "bridge_ids", "template_ids"}) {
		x, _ := a[key].(json.Array)
		y, _ := b[key].(json.Array)
		has :: proc(rows: json.Array, s: json.String) -> bool {
			for v in rows do if t, valid := v.(json.String); valid && t == s do return true
			return false
		}
		for v in x do if t, valid := v.(json.String); !valid || !has(y, t) do return false
		for v in y do if t, valid := v.(json.String); !valid || !has(x, t) do return false
	}
	return true
}

bridge_memory_terms :: proc(row: json.Object) -> map[string]bool {
	terms := make(map[string]bool, context.temp_allocator)
	for key in ([]string{"title", "description", "body", "body_preview"}) {
		raw, ok := row[key].(json.String)
		if !ok || raw == "" do continue
		// No ciphertext is tokenized. Keep the hints best-effort for old
		// entries and absent/locked epochs.
		open := bridge_bootstrap_decrypt_owned(strings.clone(string(raw)))
		defer delete(open)
		if open == VAULT_LOCKED_MARKER || open == vault.FAILED_MARKER || bridge_has_vault_token(open) do continue
		text := strings.to_lower(open[:min(len(open), 16_384)], context.temp_allocator)
		start := 0
		for i := 0; i <= len(text); i += 1 {
			if i < len(text) && (text[i] >= 'a' && text[i] <= 'z' || text[i] >= '0' && text[i] <= '9' || text[i] >= 128) do continue
			if i - start >= 3 do terms[text[start:i]] = true
			start = i + 1
		}
	}
	return terms
}

Bridge_Memory_Hint :: struct { memory_id: string, score: f64 }
bridge_memory_hint :: proc(proposal, candidate: json.Object, terms: map[string]bool) -> Bridge_Memory_Hint {
	id, _ := candidate["memory_id"].(json.String)
	owner, _ := candidate["owner_user_id"].(json.String)
	status, _ := candidate["status"].(json.String)
	proposal_owner, _ := proposal["owner_user_id"].(json.String)
	if owner == "" || owner != proposal_owner || status != "active" || !bridge_memory_same_scope(proposal, candidate) do return {}
	other := bridge_memory_terms(candidate)
	shared := 0
	for term in other do if terms[term] do shared += 1
	if shared == 0 do return {}
	score := f64(shared) / f64(len(terms) + len(other) - shared)
	return {string(id), score} if score >= 0.25 else {}
}

// The proposal and candidate content are decrypted only here. Only IDs and
// scores are appended, to the local RPC response (never to a Hub request).
bridge_memory_proposal_hints :: proc(body: string, rec: Bridge_Local_Agent_Token_Record,
	fetch: Bridge_Hub_Fetch = bridge_hub_http_send) -> string {
	root_value, err := json.parse_string(body, allocator = context.temp_allocator)
	if err != nil do return body
	root, ok := root_value.(json.Object)
	if !ok do return body
	proposal, typed := root["data"].(json.Object)
	if !typed do return body
	terms := bridge_memory_terms(proposal)
	if len(terms) == 0 do return body
	best := make([dynamic]Bridge_Memory_Hint, 0, 4, context.temp_allocator)
	cursor := ""
	for {
		cursor_json, cursor_err := json.marshal(cursor, allocator = context.temp_allocator)
		if cursor_err != nil do break
		page := bridge_local_relay_agent_envelope_via(route_path("api", "v1", "agent-actions", "memory", "list"),
			"agent.memory.list", bridge_taskv2_params_inject(`{"status":"active","limit":100,"include_body":true}`, "cursor",
				string(cursor_json)), rec, 3_000, fetch)
		if !page.ok || page.status != 200 {
			delete(page.body)
			break
		}
		defer delete(page.body)
		value, parse_err := json.parse_string(page.body, allocator = context.temp_allocator)
		if parse_err != nil do break
		obj := value.(json.Object) or_else nil
		rows := obj["data"].(json.Array) or_else nil
		for row in rows {
			if candidate, valid := row.(json.Object); valid {
				if hint := bridge_memory_hint(proposal, candidate, terms); hint.memory_id != "" {
					append(&best, hint)
					slice.sort_by(best[:], proc(a, b: Bridge_Memory_Hint) -> bool {
						if a.score != b.score do return a.score > b.score
						return a.memory_id < b.memory_id
					})
					if len(best) > 3 do pop(&best)
				}
			}
		}
		paging := obj["page"].(json.Object) or_else nil
		next := string(paging["next_cursor"].(json.String) or_else "")
		if next == "" || next == cursor do break
		cursor = next
	}
	hints := make(json.Array, 0, len(best), context.temp_allocator)
	for hint in best {
		row := make(json.Object, context.temp_allocator)
		row["memory_id"] = json.String(hint.memory_id)
		row["score"] = json.Float(hint.score)
		append(&hints, json.Value(row))
	}
	proposal["similar_memories"] = hints
	raw, enc_err := json.marshal(root, allocator = context.temp_allocator)
	return string(raw) if enc_err == nil else body
}


// CLI already seals these fields. Direct local RPC receives the same protection
// without asking the caller to know the vault wire format.
bridge_seal_memory_proposal :: proc(params: string) -> (string, bool) {
	value, err := json.parse_string(params, allocator = context.temp_allocator)
	if err != nil do return "", false
	obj, ok := value.(json.Object)
	if !ok do return "", false
	kr: vault.Vault_Keyring
	defer vault.keyring_wipe(&kr)
	loaded := false
	for key in ([]string{"title", "description", "body", "evidence"}) {
		field, present := obj[key]
		if !present do continue
		s, typed := field.(json.String)
		if !typed do return "", false
		if s == "" || vault.is_armored(string(s)) do continue
		if !loaded {
			kr, loaded = bridge_read_vault_keyring()
			if !loaded do return "", false
		}
		sealed, sealed_ok := vault.seal_string(string(s), &kr, context.temp_allocator)
		if !sealed_ok do return "", false
		obj[key] = json.String(sealed)
	}
	raw, enc_err := json.marshal(obj, allocator = context.temp_allocator)
	return string(raw), enc_err == nil
}
