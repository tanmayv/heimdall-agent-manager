package topicvault

import "core:encoding/json"
import "core:strings"
import "core:crypto"
import "core:crypto/hkdf"
import "core:crypto/hmac"
import "core:encoding/hex"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

open :: proc(row: contracts.Topic_Sealed, kr: ^vault.Vault_Keyring) -> (contracts.Topic_View, bool) {
	out := contracts.Topic_View{topic_id=row.topic_id, project_id=row.project_id, template_id=row.template_id, revision=row.revision, archived=row.archived}
	header, ok := vault.open(row.header, kr, context.temp_allocator)
	key, key_result := vault.open(row.sealed_key, kr, context.temp_allocator)
	if ok != .Ok || key_result != .Ok || !contracts.topic_key_valid(key) ||
	   json.unmarshal_string(header, &out.header, allocator=context.temp_allocator) != nil ||
	   strings.trim_space(out.header.title) == "" {
		out.locked = true
		return out, false
	}
	out.header.key = key
	if row.freshness != "" {
		raw, result := vault.open(row.freshness, kr, context.temp_allocator)
		stamp: string
		if result == .Ok && json.unmarshal_string(raw, &stamp, allocator=context.temp_allocator) == nil && stamp > out.header.last_updated {
			out.header.last_updated = stamp
		}
	}

	sections := make([dynamic]contracts.Topic_Section, 0, len(row.sections), context.temp_allocator)
	for raw in row.sections {
		clear, opened := vault.open(raw, kr, context.temp_allocator)
		section: contracts.Topic_Section
		if opened != .Ok || json.unmarshal_string(clear, &section, allocator=context.temp_allocator) != nil || !section_valid(section) {
			// An invalid append may not hide previously readable claims.
			out.unreadable_sections += 1
			continue
		}
		append(&sections, section)
	}
	out.sections = sections[:]
	if row.sealed_health != "" {
		raw, opened := vault.open(row.sealed_health, kr, context.temp_allocator)
		if opened == .Ok {
			health: contracts.Topic_Health
			if json.unmarshal_string(raw, &health, allocator=context.temp_allocator) == nil do out.health = health
		}
	}

	return out, true
}

seal :: proc(v: $T, kr: ^vault.Vault_Keyring) -> (string, bool) {
	bytes, err := json.marshal(v, allocator=context.temp_allocator)
	if err != nil do return "", false
	return vault.seal_string(string(bytes), kr, context.temp_allocator)
}

section_valid :: proc(section: contracts.Topic_Section) -> bool {
	if strings.trim_space(section.title) == "" || len(section.claims) == 0 do return false
	for claim in section.claims {
		if strings.trim_space(claim.text) == "" do return false
		for source in claim.sources {
			if strings.trim_space(source.id) == "" do return false
			switch source.kind {
			case "chat_message", "task", "decision", "commit", "file", "memory", "chain", "conversation", "agent_instance":
			case: return false
			}
		}
	}
	return true
}

// Claim text compared for duplicates: lower case, whitespace runs collapsed
// and a trailing ellipsis ("..." or U+2026, as clipping leaves) removed.
claim_normal :: proc(text: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	space := false
	for r in strings.to_lower(strings.trim_space(text), context.temp_allocator) {
		if strings.is_space(r) {
			space = true
			continue
		}
		if space && strings.builder_len(b) > 0 do strings.write_byte(&b, ' ')
		space = false
		strings.write_rune(&b, r)
	}
	out := strings.to_string(b)
	for {
		trimmed := strings.trim_right_space(strings.trim_suffix(strings.trim_suffix(out, "\u2026"), "..."))
		if trimmed == out do return out
		out = trimmed
	}
}

// True when two claims in sections share normalized text, or a claim in
// sections repeats one in existing (an append onto a topic). Shared by the
// write path, which refuses such writes, and the Bridge health sweep, which
// marks a topic malformed.
claims_duplicate :: proc(sections: []contracts.Topic_Section, existing: []contracts.Topic_Section = nil) -> bool {
	seen := make(map[string]bool, context.temp_allocator)
	for section in existing do for claim in section.claims do seen[claim_normal(claim.text)] = true
	for section in sections do for claim in section.claims {
		text := claim_normal(claim.text)
		if text == "" do continue
		if seen[text] do return true
		seen[text] = true
	}
	return false
}

// Domain-separated opaque identifier. Epoch 1 is retained across rotation;
// a reset starts a distinct vault and cannot read the former vault's slugs.
key_tag :: proc(key, project, role: string, kr: ^vault.Vault_Keyring) -> (string, bool) {
	epoch, ok := vault.keyring_key_for_epoch(kr, 1)
	if !ok || !contracts.topic_key_valid(key) do return "", false
	salt: [32]byte
	mac_key, tag: [32]byte
	defer crypto.zero_explicit(raw_data(mac_key[:]), len(mac_key))
	info :: "heimdall-knowledge-key/v1"
	hkdf.extract_and_expand(.SHA256, salt[:], epoch, transmute([]byte)string(info), mac_key[:])
	msg := strings.join({vault.keyring_user_id(kr), project, role, key}, "\x00", context.temp_allocator)
	hmac.sum(.SHA256, tag[:], transmute([]byte)msg, mac_key[:])
	out := hex.encode(tag[:], context.temp_allocator)
	return string(out), true
}

seal_header :: proc(header: contracts.Topic_Header, kr: ^vault.Vault_Keyring) -> (string, bool) {
	// The key has a separate, immutable sealed field on the wire.
	value := header
	value.key = ""
	return seal(value, kr)
}

archive_write :: proc(action: string, input: contracts.Topic_Input, kr: ^vault.Vault_Keyring) -> (contracts.Topic_Wire_Write, string) {
	if !contracts.topic_archive_action(action) || !contracts.topic_archive_ids_valid(input.topic_ids, action == "archive") ||
	   input.topic_id != "" || input.content != "" || len(input.sections) != 0 || input.clear_sections {
		return {}, "Invalid knowledge topic archive request"
	}
	w := contracts.Topic_Wire_Write{write={action=action, topic_ids=input.topic_ids}}
	if input.reason != "" {
		if len(input.reason) > contracts.TOPIC_REASON_LIMIT do return {}, "Knowledge topic archive reason is too long"
		sealed, ok := vault.seal_string(input.reason, kr, context.temp_allocator)
		if !ok do return {}, "Could not seal knowledge topic archive reason"
		if len(sealed) > contracts.TOPIC_REASON_LIMIT do return {}, "Knowledge topic archive reason is too long"
		w.write.sealed_reason = sealed
	}
	return w, ""
}
