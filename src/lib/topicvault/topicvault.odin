package topicvault

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

open :: proc(row: contracts.Topic_Sealed, kr: ^vault.Vault_Keyring) -> (contracts.Topic_View, bool) {
	out := contracts.Topic_View{topic_id=row.topic_id, project_id=row.project_id, template_id=row.template_id, revision=row.revision}
	header, ok := vault.open(row.header, kr, context.temp_allocator)
	if ok != .Ok || json.unmarshal_string(header, &out.header, allocator=context.temp_allocator) != nil ||
	   !contracts.topic_key_valid(out.header.key) || strings.trim_space(out.header.title) == "" {
		return {}, false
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
		if section.last_updated > out.header.last_updated do out.header.last_updated = section.last_updated
	}
	out.sections = sections[:]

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
			case "chat_message", "task", "decision", "commit":
			case: return false
			}
		}
	}
	return true
}
