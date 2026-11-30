package card

import "core:encoding/json"
import "core:strings"

ATTENTION_TOOL_PREVIEW_RUNES :: 160

// A light permission row may show the first input line. Never pass it through
// the prose redactor: ordinary filenames and a Git revision can be operands.
// Only exact, source-known Hub references are masked.
@(private)
attention_tool_preview :: proc(input: json.Object, refs: []string) -> (line: string, incomplete: bool) {
	raw: string
	for key in ([]string{"command", "file_path", "notebook_path", "url", "pattern"}) {
		if value, ok := input[key].(json.String); ok && value != "" {
			raw = string(value)
			break
		}
	}
	if raw == "" do return "", true
	// A preview may omit extra arguments, even when its first line fits.
	incomplete = len(input) > 1
	for ch, i in raw {
		if ch == '\r' || ch == '\n' {
			raw = raw[:i]
			incomplete = true
			break
		}
	}
	if strings.trim_space(raw) == "" do return "", true
	for ref in refs {
		if len(ref) < 5 do continue
		replaced, changed := strings.replace_all(raw, ref, "[id]", context.temp_allocator)
		if changed {
			raw = replaced
			incomplete = true
		}
	}
	count := 0
	for _, i in raw {
		if count == ATTENTION_TOOL_PREVIEW_RUNES {
			return strings.concatenate({raw[:i], "…"}, context.temp_allocator), true
		}
		count += 1
	}
	return raw, incomplete
}
