package contracts

// Transcript usage formats (chain "Token usage accuracy review vs t3code",
// REQ-USE-3/4/5). A provider whose usage lives in a JSONL session transcript
// registers one Usage_Transcript_Format: the byte markers a usage line must
// contain and a single-line parser that turns such a line into Usage_Samples.
// The bridge's incremental Transcript_Cursor (src/bridge/
// usage_transcript_cursor.odin) and the hook's tail fallback
// (src/ctl/extension/transcript_usage.odin) both read through these parsers,
// so each provider's line format is parsed in exactly one place.
//
// Parsers are pure apart from Usage_Parse_State, which carries what a
// provider writes on earlier lines (Codex: the thread id and the model of the
// current turn). Sample strings (key, stream, model) are allocated with
// context.allocator; release them with usage_samples_clear.

import json "core:encoding/json"
import "core:strings"

// Per-transcript parser state. Owned strings (context.allocator at the time
// they were set); release with usage_parse_state_destroy.
Usage_Parse_State :: struct {
	// Codex: payload.id of the FIRST session_meta line. A forked subagent
	// rollout repeats its parent's session_meta on the second line, so only
	// the first one names the thread.
	stream:    string,
	has_meta:  bool,
	// Codex: payload.model of the newest turn_context line.
	model:     string,
}

usage_parse_state_destroy :: proc(st: ^Usage_Parse_State) {
	delete(st.stream); delete(st.model)
	st^ = {}
}

// Usage_Line_Parser parses one whole transcript line (no trailing newline)
// and appends its samples. ok=false only for a line that carries a usage
// marker but is not valid JSON (e.g. still being written); other lines
// return ok=true with no samples.
Usage_Line_Parser :: proc(st: ^Usage_Parse_State, line: string, out: ^[dynamic]Usage_Sample) -> (ok: bool)

Usage_Transcript_Format :: struct {
	provider: string,
	// usage.source of the context this format reports ("claude_transcript").
	source:   string,
	// A line is parsed only if it contains one of these byte strings; any
	// other line is skipped without JSON parsing.
	markers:  []string,
	// A line too long to parse is reported as lost usage only if it holds a
	// marker AND one of these (the entry kind that carries usage); empty =
	// the marker alone. Keeps Claude's huge Task tool results, whose
	// toolUseResult has its own "usage", from being reported.
	entry_markers: []string,
	parse:    Usage_Line_Parser,
}

@(private = "file")
USAGE_TRANSCRIPT_FORMATS := [?]Usage_Transcript_Format{
	{provider = "claude", source = USAGE_SOURCE_CLAUDE, markers = USAGE_CLAUDE_MARKERS[:], entry_markers = USAGE_CLAUDE_ENTRY_MARKERS[:], parse = usage_claude_parse_line},
	{provider = "codex", source = USAGE_SOURCE_CODEX, markers = USAGE_CODEX_MARKERS[:], parse = usage_codex_parse_line},
}

// usage_transcript_format_for returns the registered format for provider
// (case-insensitive); ok=false when the provider has no transcript usage.
usage_transcript_format_for :: proc(provider: string) -> (Usage_Transcript_Format, bool) {
	p := strings.trim_space(provider)
	for f in USAGE_TRANSCRIPT_FORMATS {
		if strings.equal_fold(f.provider, p) do return f, true
	}
	return {}, false
}

// usage_line_has_entry_marker reports whether line holds one of the format's
// entry markers (true when the format has none).
usage_line_has_entry_marker :: proc(f: Usage_Transcript_Format, line: string) -> bool {
	if len(f.entry_markers) == 0 do return true
	for m in f.entry_markers do if strings.contains(line, m) do return true
	return false
}

// usage_line_has_marker reports whether line contains one of the format's markers.
usage_line_has_marker :: proc(f: Usage_Transcript_Format, line: string) -> bool {
	for m in f.markers do if strings.contains(line, m) do return true
	return false
}

// usage_sample_destroy releases a sample's owned strings.
usage_sample_destroy :: proc(s: ^Usage_Sample) {
	delete(s.key); delete(s.stream); delete(s.model)
	s^ = {}
}

// usage_samples_clear destroys every sample and empties the array.
usage_samples_clear :: proc(out: ^[dynamic]Usage_Sample) {
	for &s in out do usage_sample_destroy(&s)
	clear(out)
}

// --- JSON helpers shared by the provider parsers ----------------------------

@(private)
usage_json_object :: proc(obj: json.Object, key: string) -> json.Object {
	if obj == nil do return nil
	if o, is := obj[key].(json.Object); is do return o
	return nil
}

@(private)
usage_json_string :: proc(obj: json.Object, key: string) -> string {
	if obj == nil do return ""
	if s, is := obj[key].(json.String); is do return string(s)
	return ""
}

@(private)
usage_json_bool :: proc(obj: json.Object, key: string) -> bool {
	if obj == nil do return false
	if b, is := obj[key].(json.Boolean); is do return bool(b)
	return false
}

// usage_json_int reads an integral number; negatives clamp to 0.
@(private)
usage_json_int :: proc(obj: json.Object, key: string) -> (n: i64, ok: bool) {
	if obj == nil do return 0, false
	#partial switch x in obj[key] {
	case json.Integer:
		return max(i64(x), 0), true
	case json.Float:
		return max(i64(x), 0), true
	}
	return 0, false
}
