package card

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"

// Old submissions used the artifact facet or named uploaded images in their
// handoff. Extract only opaque references, never the handoff or filesystem path.
@(private)
attention_legacy_shots :: proc(artifacts, handoff: string) -> []string {
	context.allocator = context.temp_allocator
	shots := make([dynamic]string, 0, contracts.USER_ASK_SHOTS_MAX)
	add :: proc(shots: ^[dynamic]string, source: string, uri_only := false) {
		raw := source
		if len(shots^) >= contracts.USER_ASK_SHOTS_MAX || strings.has_prefix(raw, "vault:") do return
		if strings.has_prefix(raw, "artifact://") {
			raw = raw[len("artifact://"):]
		} else if uri_only do return
		if !strings.has_prefix(raw, "art_") || len(raw) <= 4 || len(raw) > 256 do return
		for c in raw {
			if !(c == '_' || c == '-' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') do return
		}
		for prior in shots^ do if prior == raw do return
		append(shots, raw)
	}
	if artifacts != "" {
		if value, err := json.parse_string(artifacts, allocator = context.temp_allocator); err == .None {
			if object, ok := value.(json.Object); ok {
				if entries, entries_ok := object["items"].(json.Array); entries_ok {
					for entry in entries {
						row, row_ok := entry.(json.Object)
						if !row_ok do continue
						for field in ([]string{"ref", "uri", "url", "path"}) {
							if ref, ref_ok := row[field].(json.String); ref_ok do add(&shots, string(ref))
						}
						if len(shots) == contracts.USER_ASK_SHOTS_MAX do break
					}
				}
			}
		}
	}
	// The handoff may be sealed. Never decode it or scan beyond a small prefix.
	if !strings.has_prefix(handoff, "vault:") {
		prefix := handoff[:min(8192, len(handoff))]
		for field in strings.fields(prefix) {
			add(&shots, strings.trim(field, ".,)]\x60>"), true)
			if len(shots) == contracts.USER_ASK_SHOTS_MAX do break
		}
	}
	return shots[:]
}
