package contracts

// Codex rollout usage (moved from the hook's codex_token_count,
// src/ctl/extension/transcript_usage.odin, so the hook and the bridge share it).
//
//   session_meta {payload:{id}}            the thread; the FIRST one only (a
//                                          forked child repeats its parent's
//                                          meta on line 2)
//   turn_context {payload:{model}}         the model of the turns that follow
//   event_msg {payload:{type:"token_count", info:{total_token_usage,
//              last_token_usage, model_context_window}}}
//
// Each token_count with non-null info becomes a Cumulative sample:
// stream = the thread id, channels = total_token_usage, last =
// last_token_usage (OpenAI style: input includes cached reads), context =
// last.total_tokens minus reasoning (Codex's "tokens in context window"),
// context_window = model_context_window, model = the current turn_context
// model.
//
// Resume (verified against real rollouts, 2026-12-08): `codex resume` appends
// to the same rollout file and total_token_usage CONTINUES from the earlier
// totals (first count after the resume = previous total + last); a resume may
// also re-emit the unchanged total. The ledger's per-stream baseline therefore
// counts a resumed thread correctly as long as its earlier counts were seen
// (or primed, see usage_transcript_cursor.odin).

import json "core:encoding/json"
import "core:strings"

USAGE_SOURCE_CODEX :: "codex_rollout"
USAGE_CODEX_MARKERS := [?]string{`"token_count"`, `"turn_context"`, `"session_meta"`}

usage_codex_parse_line :: proc(st: ^Usage_Parse_State, line: string, out: ^[dynamic]Usage_Sample) -> (ok: bool) {
	is_count := strings.contains(line, `"token_count"`)
	is_turn := !is_count && strings.contains(line, `"turn_context"`)
	is_meta := !is_count && !is_turn && !st.has_meta && strings.contains(line, `"session_meta"`)
	if !is_count && !is_turn && !is_meta do return true
	value, perr := json.parse_string(line, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != .None do return false
	defer json.destroy_value(value, context.temp_allocator)
	root, is_obj := value.(json.Object)
	if !is_obj do return true
	payload := usage_json_object(root, "payload")
	switch usage_json_string(root, "type") {
	case "session_meta":
		if st.has_meta do return true
		st.has_meta = true
		if id := strings.trim_space(usage_json_string(payload, "id")); id != "" {
			delete(st.stream)
			st.stream = strings.clone(id)
		}
	case "turn_context":
		if model := strings.trim_space(usage_json_string(payload, "model")); model != "" && model != st.model {
			delete(st.model)
			st.model = strings.clone(model)
		}
	case:
		if s, is := usage_codex_sample(payload); is {
			s.stream = strings.clone(st.stream)
			if st.model != "" do s.model = strings.clone(st.model)
			append(out, s)
		}
	}
	return true
}

@(private = "file")
usage_codex_channels :: proc(u: json.Object) -> Usage_Channels {
	input, _ := usage_json_int(u, "input_tokens")
	cached, _ := usage_json_int(u, "cached_input_tokens")
	output, _ := usage_json_int(u, "output_tokens")
	reasoning, _ := usage_json_int(u, "reasoning_output_tokens")
	return usage_channels_from_openai(input, cached, output, min(reasoning, output))
}

// usage_codex_sample reads a token_count payload. ok=false for another
// payload or one without info.last_token_usage (info is null before the first
// model reply). stream and model are left for the caller.
usage_codex_sample :: proc(payload: json.Object) -> (s: Usage_Sample, ok: bool) {
	if usage_json_string(payload, "type") != "token_count" do return {}, false
	info := usage_json_object(payload, "info")
	last := usage_json_object(info, "last_token_usage")
	if last == nil do return {}, false
	ctx, has_total := usage_json_int(last, "total_tokens")
	if !has_total {
		in_t, has_in := usage_json_int(last, "input_tokens")
		if !has_in do return {}, false
		out_t, _ := usage_json_int(last, "output_tokens")
		ctx = in_t + out_t
	}
	reasoning, _ := usage_json_int(last, "reasoning_output_tokens")

	s.kind = .Cumulative
	s.last = usage_codex_channels(last)
	s.has_last = true
	if total := usage_json_object(info, "total_token_usage"); total != nil {
		s.channels = usage_codex_channels(total)
	} else {
		// No running total: an Occupancy-only report.
		s.kind = .Occupancy
	}
	s.context_tokens = codex_context_tokens(ctx, reasoning)
	s.has_context = true
	if win, has := usage_json_int(info, "model_context_window"); has && win > 0 do s.context_window = win
	return s, true
}
