package contracts

// Claude Code transcript usage (moved from the hook's claude_assistant_usage,
// src/ctl/extension/transcript_usage.odin, so the hook and the bridge share it).
//
// An assistant entry carries message.usage {input_tokens,
// cache_read_input_tokens, cache_creation_input_tokens
// (+ cache_creation.ephemeral_1h_input_tokens), output_tokens
// (+ output_tokens_details.thinking_tokens)}. Claude writes one entry per
// content block and repeats the message's usage on each, so every entry
// becomes a Request sample keyed "message.id:requestId": the ledger keeps the
// per-channel max per key and counts the message once.
//
//   context_tokens = input + cache_read + cache_creation (F6 not applied: the
//   reply's output is not added). Sidechain entries (isSidechain, subagents)
//   are marked sidechain and never carry context. "<synthetic>" entries
//   (Claude's own placeholder replies, no model call) are skipped.

import json "core:encoding/json"
import "core:strings"

USAGE_SOURCE_CLAUDE :: "claude_transcript"
USAGE_CLAUDE_MARKERS := [?]string{`"usage"`}
// Usage lives only on assistant entries (root "type":"assistant").
USAGE_CLAUDE_ENTRY_MARKERS := [?]string{`"type":"assistant"`}

usage_claude_parse_line :: proc(st: ^Usage_Parse_State, line: string, out: ^[dynamic]Usage_Sample) -> (ok: bool) {
	if !strings.contains(line, `"usage"`) do return true
	value, perr := json.parse_string(line, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != .None do return false
	defer json.destroy_value(value, context.temp_allocator)
	if s, is := usage_claude_sample(value); is do append(out, s)
	return true
}

// usage_claude_sample turns one parsed transcript entry into a Request sample
// (strings owned by context.allocator). ok=false for anything that is not a
// real assistant usage entry.
usage_claude_sample :: proc(value: json.Value) -> (s: Usage_Sample, ok: bool) {
	root, is_obj := value.(json.Object)
	if !is_obj || usage_json_string(root, "type") != "assistant" do return {}, false
	msg := usage_json_object(root, "message")
	model := strings.trim_space(usage_json_string(msg, "model"))
	if model == "<synthetic>" do return {}, false
	usage := usage_json_object(msg, "usage")
	input, has_input := usage_json_int(usage, "input_tokens")
	if !has_input do return {}, false

	cache_read, _ := usage_json_int(usage, "cache_read_input_tokens")
	cache_write, _ := usage_json_int(usage, "cache_creation_input_tokens")
	cache_1h, _ := usage_json_int(usage_json_object(usage, "cache_creation"), "ephemeral_1h_input_tokens")
	output, _ := usage_json_int(usage, "output_tokens")
	thinking, _ := usage_json_int(usage_json_object(usage, "output_tokens_details"), "thinking_tokens")

	s.kind = .Request
	s.channels = Usage_Channels{
		input_uncached = input,
		cache_read     = cache_read,
		cache_write    = cache_write,
		cache_write_1h = min(cache_1h, cache_write), // a subset of cache_write
		output         = output,
		reasoning      = min(thinking, output), // a subset of output
	}
	s.sidechain = usage_json_bool(root, "isSidechain")
	if !s.sidechain {
		s.context_tokens = input + cache_read + cache_write
		s.has_context = true
	}
	if id := usage_json_string(msg, "id"); id != "" {
		s.key = strings.concatenate({id, ":", usage_json_string(root, "requestId")})
	}
	if model != "" do s.model = strings.clone(model)
	return s, true
}
